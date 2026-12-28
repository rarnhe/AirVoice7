#import <Foundation/Foundation.h>
#import <JavaScriptCore/JavaScriptCore.h>
#include <notify.h>
#include <ifaddrs.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <sys/select.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <signal.h>
#include <string.h>
#include <stdlib.h>
#include <pthread.h>
#import "AppGeneratedConfig.h"
#import "AppIPC.h"
#import "AppRuntime.h"
#import "AirVoiceTlsClient.h"
#import "AirVoiceAudioRecorder.h"

// AirVoice7 Headless LaunchDaemon (Zero-UIKit):
// 1. All JSContext evaluations, timers, and JS route callbacks execute on ONE serial GCD queue (APP_QUEUE_LABEL).
// 2. Control HTTP server binds strictly to 127.0.0.1:APP_DEFAULT_PORT (18080):
//    - Small payloads (< 64KB) pass in-memory as bodyText; large payloads (>= 64KB) stream to APP_TMP_DIR (bodyFilePath).
//    - POST /cancel fast-paths on the I/O queue to stop AudioQueue and unblock any pending TLS call in < 1ms.
// 3. Companion TLS upgrade proxy binds strictly to 127.0.0.1:APP_PROXY_PORT (8080) on a concurrent queue,
//    degrading gracefully if port 8080 is already occupied without affecting port 18080.

static const long long kSmallBodyThresholdBytes = 65536;
static const long long kMaxHttpBodyBytes = 64 * 1024 * 1024;
static const long long kMaxProxyBodyBytes = 16 * 1024 * 1024;

static NSString *SafeJSString(JSValue *val) {
    if (!val || [val isUndefined] || [val isNull]) return @"";
    return [val toString] ?: @"";
}

static NSString *GetLanIPv4Address(void) {
    struct ifaddrs *interfaces = NULL;
    NSString *best = @"127.0.0.1";
    if (getifaddrs(&interfaces) == 0) {
        for (struct ifaddrs *addr = interfaces; addr != NULL; addr = addr->ifa_next) {
            if (!addr->ifa_addr || addr->ifa_addr->sa_family != AF_INET) continue;
            NSString *name = [NSString stringWithUTF8String:addr->ifa_name];
            if (![name hasPrefix:@"en"]) continue;
            char buf[INET_ADDRSTRLEN];
            struct sockaddr_in *sin = (struct sockaddr_in *)addr->ifa_addr;
            if (inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf))) {
                NSString *ip = [NSString stringWithUTF8String:buf];
                if (![ip hasPrefix:@"169.254."] && ![ip isEqualToString:@"127.0.0.1"]) {
                    best = ip;
                    break;
                }
            }
        }
        freeifaddrs(interfaces);
    }
    return best;
}

static BOOL OpenUrlViaSpringBoardServices(NSString *urlString) {
    if (!urlString.length) return NO;
    typedef int (*SBSOpenSensitiveFn)(CFURLRef, Boolean);
    SBSOpenSensitiveFn sensitive = (SBSOpenSensitiveFn)AppResolveSymbol(
        "/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices",
        "SBSOpenSensitiveURLAndUnlock"
    );
    if (!sensitive) return NO;
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return NO;
    return sensitive((__bridge CFURLRef)url, true) == 0;
}

static NSString *HttpReasonPhrase(int status) {
    switch (status) {
        case 200: return @"OK";
        case 201: return @"Created";
        case 204: return @"No Content";
        case 400: return @"Bad Request";
        case 403: return @"Forbidden";
        case 404: return @"Not Found";
        case 405: return @"Method Not Allowed";
        case 408: return @"Request Timeout";
        case 413: return @"Payload Too Large";
        case 502: return @"Bad Gateway";
        case 503: return @"Service Unavailable";
        default: return @"Internal Server Error";
    }
}

static void WriteAllBytes(int fd, const uint8_t *buf, size_t len) {
    if (fd < 0 || !buf || len == 0) return;
    size_t sent = 0;
    int stallRetries = 0;
    while (sent < len) {
        ssize_t n = send(fd, buf + sent, len - sent, 0);
        if (n > 0) {
            sent += (size_t)n;
            stallRetries = 0;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            fd_set wfds;
            FD_ZERO(&wfds);
            FD_SET(fd, &wfds);
            struct timeval tv;
            tv.tv_sec = 0;
            tv.tv_usec = 100000;
            int sel = select(fd + 1, NULL, &wfds, NULL, &tv);
            if (sel < 0 && errno != EINTR) break;
            if (sel == 0 && ++stallRetries > 50) break;
        } else {
            break;
        }
    }
}

static void WriteHttpJsonAndClose(int fd, int status, NSString *jsonBody) {
    if (fd < 0) return;
    NSData *body = [jsonBody dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    NSString *head = [NSString stringWithFormat:
        @"HTTP/1.1 %d %@\r\nContent-Type: application/json; charset=utf-8\r\nCache-Control: no-store\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n",
        status, HttpReasonPhrase(status), (unsigned long)body.length];
    NSData *headBytes = [head dataUsingEncoding:NSUTF8StringEncoding];
    WriteAllBytes(fd, (const uint8_t *)headBytes.bytes, headBytes.length);
    if (body.length > 0) {
        WriteAllBytes(fd, (const uint8_t *)body.bytes, body.length);
    }
    close(fd);
}

static NSData *DecodeChunkedBodyData(NSData *raw, BOOL *outComplete) {
    if (outComplete) *outComplete = NO;
    const uint8_t *bytes = (const uint8_t *)raw.bytes;
    NSUInteger len = raw.length;
    NSUInteger pos = 0;
    NSMutableData *decoded = [NSMutableData data];

    while (pos < len) {
        NSUInteger lineEnd = NSNotFound;
        for (NSUInteger i = pos; i + 1 < len; i++) {
            if (bytes[i] == '\r' && bytes[i + 1] == '\n') {
                lineEnd = i;
                break;
            }
        }
        if (lineEnd == NSNotFound) return nil;

        NSString *sizeLine = [[NSString alloc] initWithBytes:bytes + pos
                                                      length:(lineEnd - pos)
                                                    encoding:NSASCIIStringEncoding];
        if (!sizeLine) return nil;
        NSRange semi = [sizeLine rangeOfString:@";"];
        if (semi.location != NSNotFound) {
            sizeLine = [sizeLine substringToIndex:semi.location];
        }
        sizeLine = [sizeLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (!sizeLine.length) return nil;

        char *endPtr = NULL;
        unsigned long chunkSize = strtoul([sizeLine UTF8String], &endPtr, 16);
        if (endPtr == [sizeLine UTF8String]) return nil;

        pos = lineEnd + 2;
        if (chunkSize == 0) {
            if (pos + 2 <= len) {
                if (outComplete) *outComplete = YES;
                return decoded;
            }
            return nil;
        }
        if (pos + chunkSize + 2 > len) return nil;
        [decoded appendBytes:bytes + pos length:chunkSize];
        pos += chunkSize + 2;
    }
    return nil;
}

@interface AppPendingTlsCall : NSObject
@property (nonatomic, strong) dispatch_semaphore_t semaphore;
@property (nonatomic, strong) NSLock *lock;
@property (nonatomic, strong) AirVoiceTlsResponse *response;
@property (nonatomic, assign) BOOL completed;
@end

@implementation AppPendingTlsCall
- (instancetype)init {
    self = [super init];
    if (self) {
        _semaphore = dispatch_semaphore_create(0);
        _lock = [[NSLock alloc] init];
    }
    return self;
}
@end

@interface AppHttpConnection : NSObject
@property (nonatomic, assign) int fd;
@property (nonatomic, strong) dispatch_source_t readSource;
@property (nonatomic, strong) NSMutableData *headerBuf;
@property (nonatomic, strong) NSMutableData *smallBodyBuf;
@property (nonatomic, assign) BOOL headersParsed;
@property (nonatomic, assign) BOOL isChunked;
@property (nonatomic, assign) BOOL handedOff;
@property (nonatomic, copy) NSString *method;
@property (nonatomic, copy) NSString *url;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSString *query;
@property (nonatomic, copy) NSString *remoteAddress;
@property (nonatomic, strong) NSMutableDictionary *headers;
@property (nonatomic, assign) long long contentLength;
@property (nonatomic, assign) long long bodyReceived;
@property (nonatomic, copy) NSString *uploadTempPath;
@property (nonatomic, assign) int uploadFd;
@end

@implementation AppHttpConnection
- (instancetype)init {
    self = [super init];
    if (self) {
        _fd = -1;
        _uploadFd = -1;
        _headerBuf = [NSMutableData data];
        _headers = [NSMutableDictionary dictionary];
    }
    return self;
}
- (void)cleanupTempFile {
    if (_uploadFd >= 0) {
        close(_uploadFd);
        _uploadFd = -1;
    }
    if (_uploadTempPath.length > 0) {
        unlink([_uploadTempPath UTF8String]);
        _uploadTempPath = nil;
    }
}
@end

@interface AppDaemon : NSObject
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) dispatch_queue_t ioQueue;
@property (nonatomic, strong) NSOperationQueue *tlsWorkQueue;
@property (nonatomic, strong) JSContext *context;
@property (nonatomic, strong) JSManagedValue *httpHandler;
@property (nonatomic, strong) NSMutableDictionary *timers;
@property (nonatomic, assign) NSUInteger timerSeq;
@property (nonatomic, strong) NSMutableDictionary *wavBuffers;
@property (nonatomic, assign) uint64_t wavSeq;
@property (nonatomic, assign) int listenFd;
@property (nonatomic, strong) dispatch_source_t acceptSource;
@property (nonatomic, strong) NSMutableSet *activeConnections;
@property (nonatomic, assign) int proxyListenFd;
@property (nonatomic, strong) dispatch_source_t proxyAcceptSource;
@property (nonatomic, strong) dispatch_semaphore_t proxyConcurrencySem;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, assign) BOOL dictationEnabled;
@property (nonatomic, assign) BOOL lastWasUserToggle;
@property (nonatomic, assign) uint64_t uploadSeq;
@property (nonatomic, assign) uint64_t cancelEpoch;
@property (nonatomic, strong) NSLock *stateLock;
@property (nonatomic, strong) AppPendingTlsCall *inflightTlsCall;
@end

@implementation AppDaemon

- (instancetype)initWithQueue:(dispatch_queue_t)queue {
    self = [super init];
    if (self) {
        _queue = queue;
        _ioQueue = dispatch_queue_create("com.local.airvoice7.io", DISPATCH_QUEUE_SERIAL);
        _tlsWorkQueue = [[NSOperationQueue alloc] init];
        _tlsWorkQueue.maxConcurrentOperationCount = 4;
        _timers = [NSMutableDictionary dictionary];
        _wavBuffers = [NSMutableDictionary dictionary];
        _activeConnections = [NSMutableSet set];
        _listenFd = -1;
        _proxyListenFd = -1;
        _proxyConcurrencySem = dispatch_semaphore_create(8);
        _stateLock = [[NSLock alloc] init];
    }
    return self;
}

- (void)logMessage:(NSString *)msg {
    AppAppendLog(@APP_LOG_FILE, @APP_DAEMON_NAME, msg);
}

- (void)syncPublicState:(BOOL)isEnabled {
    AppNotifyWriteAndPost(APP_NOTIFY_STATE, isEnabled ? 1 : 0);
}

- (BOOL)isDictationEnabledThreadSafe {
    [self.stateLock lock];
    BOOL enabled = self.dictationEnabled;
    [self.stateLock unlock];
    return enabled;
}

- (uint64_t)currentCancelEpoch {
    [self.stateLock lock];
    uint64_t ep = self.cancelEpoch;
    [self.stateLock unlock];
    return ep;
}

- (NSString *)resolveCaCertPath {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *candidates = @[
        @APP_CACERT_FILE,
        @"/Applications/" APP_DISPLAY_NAME ".app/daemon/cacert.pem",
        [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"cacert.pem"]
    ];
    for (NSString *path in candidates) {
        if (path.length > 0 && [fm isReadableFileAtPath:path]) {
            return path;
        }
    }
    return @APP_CACERT_FILE;
}

- (NSString *)resolveBundleJsPath {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *exeDir = [[[[NSProcessInfo processInfo] arguments] firstObject] stringByDeletingLastPathComponent];
    NSMutableArray *candidates = [NSMutableArray arrayWithObjects:
        @APP_MAIN_JS_FILE,
        @APP_LEGACY_MAIN_JS_FILE,
        @"/Applications/" APP_DISPLAY_NAME ".app/daemon/bundle.js",
        @"/Applications/" APP_DISPLAY_NAME ".app/daemon/main.js",
        nil];
    if (exeDir.length > 0) {
        [candidates addObject:[exeDir stringByAppendingPathComponent:@"bundle.js"]];
        [candidates addObject:[exeDir stringByAppendingPathComponent:@"main.js"]];
    }
    for (NSString *path in candidates) {
        if (path.length > 0 && [fm isReadableFileAtPath:path]) {
            return path;
        }
    }
    return nil;
}

#pragma mark - Fast Cancellation

- (void)cancelRecordingAndInflightTls {
    [self.stateLock lock];
    self.cancelEpoch += 1;
    AppPendingTlsCall *inflight = self.inflightTlsCall;
    [self.stateLock unlock];

    [[AirVoiceAudioRecorder sharedRecorder] cancelRecording];
    if (inflight) {
        dispatch_semaphore_signal(inflight.semaphore);
    }
}

#define AIRVOICE_IPC_CMD_PLIST   APP_TMP_DIR "/ipc_cmd.plist"
#define AIRVOICE_IPC_REPLY_PLIST APP_TMP_DIR "/ipc_reply.plist"
#define AIRVOICE_NOTIFY_IPC_CMD  "com.local.airvoice7.ipc"

- (void)triggerImmediateCancel {
    [self cancelRecordingAndInflightTls];

    __weak typeof(self) weakSelf = self;
    dispatch_async(self.queue, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf.wavBuffers removeAllObjects];
        JSValue *fn = strongSelf.httpHandler ? strongSelf.httpHandler.value : nil;
        if (fn && ![fn isUndefined]) {
            NSDictionary *cancelReq = @{
                @"method": @"POST",
                @"url": @"/cancel",
                @"path": @"/cancel",
                @"query": @"",
                @"headers": @{},
                @"bodyText": @"",
                @"bodyFilePath": @"",
                @"remoteAddress": @"127.0.0.1"
            };
            [fn callWithArguments:@[cancelReq]];
        }
    });
}

- (void)handleIpcCommandPlist {
    NSDictionary *cmdDict = AppReadAtomicPlist(@AIRVOICE_IPC_CMD_PLIST);
    if (!cmdDict) return;
    unlink(AIRVOICE_IPC_CMD_PLIST);

    NSString *cmd = [cmdDict[@"cmd"] isKindOfClass:[NSString class]] ? cmdDict[@"cmd"] : nil;
    NSNumber *seqNum = [cmdDict[@"seq"] respondsToSelector:@selector(unsignedLongLongValue)] ? cmdDict[@"seq"] : @(0);
    if (!cmd.length) return;

    if ([cmd isEqualToString:@"cancel"]) {
        [self triggerImmediateCancel];
        AppWriteAtomicPlist(@AIRVOICE_IPC_REPLY_PLIST, @{ @"seq": seqNum, @"status": @"cancelled" });
        return;
    }

    if ([cmd isEqualToString:@"start"] && ![self isDictationEnabledThreadSafe]) {
        AppWriteAtomicPlist(@AIRVOICE_IPC_REPLY_PLIST, @{
            @"seq": seqNum,
            @"status": @"error",
            @"error": @"AirVoice7 is toggled OFF"
        });
        return;
    }

    if (![cmd isEqualToString:@"start"] && ![cmd isEqualToString:@"stop"]) {
        AppWriteAtomicPlist(@AIRVOICE_IPC_REPLY_PLIST, @{
            @"seq": seqNum,
            @"status": @"error",
            @"error": @"Unsupported IPC command"
        });
        return;
    }

    NSString *reqPath = [cmd isEqualToString:@"start"] ? @"/start" : @"/stop";
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.queue, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;

        JSValue *fn = strongSelf.httpHandler ? strongSelf.httpHandler.value : nil;
        if (!fn || [fn isUndefined]) {
            AppWriteAtomicPlist(@AIRVOICE_IPC_REPLY_PLIST, @{
                @"seq": seqNum,
                @"status": @"error",
                @"error": @"JS runtime not loaded"
            });
            return;
        }

        NSDictionary *reqObj = @{
            @"method": @"POST",
            @"url": reqPath,
            @"path": reqPath,
            @"query": @"",
            @"headers": @{},
            @"bodyText": @"",
            @"bodyFilePath": @"",
            @"remoteAddress": @"127.0.0.1"
        };
        JSValue *resVal = [fn callWithArguments:@[reqObj]];
        NSDictionary *resDict = [resVal toDictionary];
        int status = [resDict[@"status"] intValue] ?: 200;
        NSString *bodyText = [resDict[@"bodyText"] isKindOfClass:[NSString class]] ? resDict[@"bodyText"] : @"";

        NSMutableDictionary *reply = [NSMutableDictionary dictionary];
        reply[@"seq"] = seqNum;
        if (bodyText.length > 0) {
            NSData *jsonData = [bodyText dataUsingEncoding:NSUTF8StringEncoding];
            id parsed = jsonData ? [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:nil] : nil;
            if ([parsed isKindOfClass:[NSDictionary class]]) {
                for (id k in (NSDictionary *)parsed) {
                    id v = ((NSDictionary *)parsed)[k];
                    if ([k isKindOfClass:[NSString class]] && v != nil && v != [NSNull null]) {
                        reply[k] = v;
                    }
                }
            }
        }
        if (!reply[@"status"]) {
            reply[@"status"] = (status >= 200 && status < 300) ? @"ok" : @"error";
        }
        AppWriteAtomicPlist(@AIRVOICE_IPC_REPLY_PLIST, reply);
    });
}

#pragma mark - Control HTTP Server (127.0.0.1:18080)

- (int)startHttpServerOnPort:(int)port handler:(JSValue *)handlerVal {
    [self stopHttpServer];
    if (!handlerVal || [handlerVal isUndefined] || [handlerVal isNull]) {
        return -1;
    }
    self.httpHandler = [JSManagedValue managedValueWithValue:handlerVal];
    [self.context.virtualMachine addManagedReference:self.httpHandler withOwner:self];

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        [self logMessage:[NSString stringWithFormat:@"socket() failed: %s", strerror(errno)]];
        return -1;
    }

    int opt = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    // Strict loopback binding only (127.0.0.1)
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        [self logMessage:[NSString stringWithFormat:@"bind(127.0.0.1:%d) failed: %s", port, strerror(errno)]];
        close(fd);
        return -1;
    }

    if (listen(fd, 32) < 0) {
        [self logMessage:[NSString stringWithFormat:@"listen() failed: %s", strerror(errno)]];
        close(fd);
        return -1;
    }

    socklen_t addrLen = sizeof(addr);
    int boundPort = port;
    if (getsockname(fd, (struct sockaddr *)&addr, &addrLen) == 0) {
        boundPort = ntohs(addr.sin_port);
    }

    self.listenFd = fd;
    __weak typeof(self) weakSelf = self;
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, self.ioQueue);
    dispatch_source_set_event_handler(src, ^{
        [weakSelf acceptPendingConnections];
    });
    dispatch_source_set_cancel_handler(src, ^{
        close(fd);
    });
    self.acceptSource = src;
    dispatch_resume(src);
    return boundPort;
}

- (void)stopHttpServer {
    dispatch_sync(self.ioQueue, ^{
        if (self.acceptSource) {
            dispatch_source_cancel(self.acceptSource);
            self.acceptSource = nil;
        }
        self.listenFd = -1;
        for (AppHttpConnection *conn in [self.activeConnections copy]) {
            [self closeConnection:conn];
        }
    });
    if (self.httpHandler && self.context) {
        [self.context.virtualMachine removeManagedReference:self.httpHandler withOwner:self];
    }
    self.httpHandler = nil;
}

- (void)acceptPendingConnections {
    while (self.listenFd >= 0) {
        struct sockaddr_in peer;
        socklen_t peerLen = sizeof(peer);
        int cfd = accept(self.listenFd, (struct sockaddr *)&peer, &peerLen);
        if (cfd < 0) break;

        if (ntohl(peer.sin_addr.s_addr) != INADDR_LOOPBACK) {
            close(cfd);
            continue;
        }

        int one = 1;
        setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        int flags = fcntl(cfd, F_GETFL, 0);
        if (flags >= 0) fcntl(cfd, F_SETFL, flags | O_NONBLOCK);

        char ipBuf[INET_ADDRSTRLEN] = "127.0.0.1";
        inet_ntop(AF_INET, &peer.sin_addr, ipBuf, sizeof(ipBuf));

        AppHttpConnection *conn = [[AppHttpConnection alloc] init];
        conn.fd = cfd;
        conn.remoteAddress = [NSString stringWithUTF8String:ipBuf];
        [self.activeConnections addObject:conn];

        __weak typeof(self) weakSelf = self;
        dispatch_source_t rs = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)cfd, 0, self.ioQueue);
        dispatch_source_set_event_handler(rs, ^{
            [weakSelf handleReadableConnection:conn];
        });
        dispatch_source_set_cancel_handler(rs, ^{
            if (!conn.handedOff) {
                if (conn.fd >= 0) {
                    close(conn.fd);
                    conn.fd = -1;
                }
                [conn cleanupTempFile];
            }
        });
        conn.readSource = rs;
        dispatch_resume(rs);
    }
}

- (void)closeConnection:(AppHttpConnection *)conn {
    if (!conn) return;
    [self.activeConnections removeObject:conn];
    if (conn.readSource) {
        dispatch_source_cancel(conn.readSource);
        conn.readSource = nil;
    } else if (!conn.handedOff) {
        if (conn.fd >= 0) {
            close(conn.fd);
            conn.fd = -1;
        }
        [conn cleanupTempFile];
    }
}

- (void)handleReadableConnection:(AppHttpConnection *)conn {
    uint8_t buf[32768];
    while (YES) {
        ssize_t n = recv(conn.fd, buf, sizeof(buf), 0);
        if (n < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) return;
            [self closeConnection:conn];
            return;
        }
        if (n == 0) {
            if (conn.headersParsed && !conn.isChunked && conn.bodyReceived >= conn.contentLength) {
                [self dispatchCompleteConnection:conn];
            } else {
                [self closeConnection:conn];
            }
            return;
        }

        if (!conn.headersParsed) {
            [conn.headerBuf appendBytes:buf length:(NSUInteger)n];
            NSData *delim = [@"\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding];
            NSRange found = [conn.headerBuf rangeOfData:delim options:0 range:NSMakeRange(0, conn.headerBuf.length)];
            if (found.location == NSNotFound) {
                if (conn.headerBuf.length > 65536) {
                    [self closeConnection:conn];
                    return;
                }
                continue;
            }

            NSData *headData = [conn.headerBuf subdataWithRange:NSMakeRange(0, found.location)];
            NSString *headStr = [[NSString alloc] initWithData:headData encoding:NSUTF8StringEncoding] ?: @"";
            NSArray *lines = [headStr componentsSeparatedByString:@"\r\n"];
            if (lines.count == 0) {
                [self closeConnection:conn];
                return;
            }
            NSArray *reqLine = [lines[0] componentsSeparatedByString:@" "];
            conn.method = reqLine.count > 0 ? [reqLine[0] uppercaseString] : @"GET";
            conn.url = reqLine.count > 1 ? reqLine[1] : @"/";
            NSRange qRange = [conn.url rangeOfString:@"?"];
            if (qRange.location != NSNotFound) {
                conn.path = [conn.url substringToIndex:qRange.location];
                conn.query = [conn.url substringFromIndex:qRange.location + 1];
            } else {
                conn.path = conn.url;
                conn.query = @"";
            }

            for (NSUInteger i = 1; i < lines.count; i++) {
                NSRange colon = [lines[i] rangeOfString:@":"];
                if (colon.location == NSNotFound) continue;
                NSString *k = [[[lines[i] substringToIndex:colon.location] lowercaseString]
                    stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                NSString *v = [[lines[i] substringFromIndex:colon.location + 1]
                    stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                conn.headers[k] = v;
            }

            NSString *te = [conn.headers[@"transfer-encoding"] lowercaseString];
            conn.isChunked = (te && [te rangeOfString:@"chunked"].location != NSNotFound);
            conn.contentLength = [conn.headers[@"content-length"] longLongValue];
            if (conn.contentLength < 0 || conn.contentLength > kMaxHttpBodyBytes) {
                int errFd = conn.fd;
                conn.handedOff = YES;
                [self closeConnection:conn];
                WriteHttpJsonAndClose(errFd, 413, @"{\"status\":\"error\",\"error\":\"Payload too large\"}");
                return;
            }
            conn.headersParsed = YES;

            NSUInteger bodyStart = found.location + found.length;
            NSUInteger extraLen = conn.headerBuf.length - bodyStart;

            if (conn.isChunked) {
                conn.smallBodyBuf = [NSMutableData data];
                if (extraLen > 0) {
                    const uint8_t *extraBytes = (const uint8_t *)conn.headerBuf.bytes + bodyStart;
                    [conn.smallBodyBuf appendBytes:extraBytes length:extraLen];
                }
            } else if (conn.contentLength > 0 && conn.contentLength < kSmallBodyThresholdBytes) {
                conn.smallBodyBuf = [NSMutableData dataWithCapacity:(NSUInteger)conn.contentLength];
                if (extraLen > 0) {
                    NSUInteger copyLen = (NSUInteger)MIN((long long)extraLen, conn.contentLength);
                    const uint8_t *extraBytes = (const uint8_t *)conn.headerBuf.bytes + bodyStart;
                    [conn.smallBodyBuf appendBytes:extraBytes length:copyLen];
                    conn.bodyReceived += (long long)copyLen;
                }
            } else if (conn.contentLength >= kSmallBodyThresholdBytes) {
                [[NSFileManager defaultManager] createDirectoryAtPath:@APP_TMP_DIR
                                          withIntermediateDirectories:YES
                                                           attributes:nil
                                                                error:nil];
                conn.uploadTempPath = [NSString stringWithFormat:@"%@/req-%llu.tmp",
                                       @APP_TMP_DIR, (unsigned long long)(++self.uploadSeq)];
                conn.uploadFd = open([conn.uploadTempPath UTF8String], O_CREAT | O_WRONLY | O_TRUNC, 0644);
                if (conn.uploadFd < 0) {
                    [self closeConnection:conn];
                    return;
                }
                if (extraLen > 0) {
                    NSUInteger writeLen = (NSUInteger)MIN((long long)extraLen, conn.contentLength);
                    const uint8_t *extraBytes = (const uint8_t *)conn.headerBuf.bytes + bodyStart;
                    ssize_t w = write(conn.uploadFd, extraBytes, writeLen);
                    if (w > 0) conn.bodyReceived += w;
                }
            }
            conn.headerBuf = nil;
        } else if (conn.isChunked) {
            if ((long long)conn.smallBodyBuf.length + (long long)n > kMaxHttpBodyBytes) {
                [self closeConnection:conn];
                return;
            }
            [conn.smallBodyBuf appendBytes:buf length:(NSUInteger)n];
        } else if (conn.uploadFd >= 0) {
            long long remaining = conn.contentLength - conn.bodyReceived;
            size_t toWrite = (size_t)MIN((long long)n, MAX(0LL, remaining));
            if (toWrite > 0) {
                ssize_t w = write(conn.uploadFd, buf, toWrite);
                if (w > 0) conn.bodyReceived += w;
            }
        } else if (conn.smallBodyBuf) {
            long long remaining = conn.contentLength - conn.bodyReceived;
            NSUInteger toAppend = (NSUInteger)MIN((long long)n, MAX(0LL, remaining));
            if (toAppend > 0) {
                [conn.smallBodyBuf appendBytes:buf length:toAppend];
                conn.bodyReceived += (long long)toAppend;
            }
        }

        if (conn.headersParsed) {
            if (conn.isChunked) {
                BOOL complete = NO;
                NSData *decoded = DecodeChunkedBodyData(conn.smallBodyBuf, &complete);
                if (complete) {
                    if ((long long)decoded.length >= kSmallBodyThresholdBytes) {
                        [[NSFileManager defaultManager] createDirectoryAtPath:@APP_TMP_DIR
                                                  withIntermediateDirectories:YES
                                                                   attributes:nil
                                                                        error:nil];
                        conn.uploadTempPath = [NSString stringWithFormat:@"%@/req-%llu.tmp",
                                               @APP_TMP_DIR, (unsigned long long)(++self.uploadSeq)];
                        if ([decoded writeToFile:conn.uploadTempPath atomically:NO]) {
                            conn.smallBodyBuf = nil;
                        } else {
                            conn.smallBodyBuf = [decoded mutableCopy];
                            conn.uploadTempPath = nil;
                        }
                    } else {
                        conn.smallBodyBuf = [decoded mutableCopy];
                    }
                    [self dispatchCompleteConnection:conn];
                    return;
                }
            } else if (conn.bodyReceived >= conn.contentLength) {
                [self dispatchCompleteConnection:conn];
                return;
            }
        }
    }
}

- (void)dispatchCompleteConnection:(AppHttpConnection *)conn {
    if (conn.uploadFd >= 0) {
        close(conn.uploadFd);
        conn.uploadFd = -1;
    }
    conn.handedOff = YES;
    [self.activeConnections removeObject:conn];
    if (conn.readSource) {
        dispatch_source_cancel(conn.readSource);
        conn.readSource = nil;
    }

    // Fast-path POST /cancel directly on ioQueue so it never blocks behind an in-flight /stop TLS call.
    if ([conn.method isEqualToString:@"POST"] && [conn.path isEqualToString:@"/cancel"]) {
        int clientFd = conn.fd;
        conn.fd = -1;
        [conn cleanupTempFile];
        [self triggerImmediateCancel];
        WriteHttpJsonAndClose(clientFd, 200, @"{\"status\":\"cancelled\"}");
        return;
    }

    // Reject POST /start immediately when AirVoice7 toggle is OFF.
    if ([conn.method isEqualToString:@"POST"] && [conn.path isEqualToString:@"/start"] && ![self isDictationEnabledThreadSafe]) {
        int clientFd = conn.fd;
        conn.fd = -1;
        [conn cleanupTempFile];
        WriteHttpJsonAndClose(clientFd, 403, @"{\"status\":\"error\",\"error\":\"AirVoice7 is toggled OFF\"}");
        return;
    }

    __weak typeof(self) weakSelf = self;
    dispatch_async(self.queue, ^{
        [weakSelf finishAndRespond:conn];
    });
}

- (void)finishAndRespond:(AppHttpConnection *)conn {
    int clientFd = conn.fd;
    conn.fd = -1;

    JSValue *fn = self.httpHandler ? self.httpHandler.value : nil;
    if (!fn || [fn isUndefined]) {
        [conn cleanupTempFile];
        WriteHttpJsonAndClose(clientFd, 503, @"{\"status\":\"error\",\"error\":\"JS runtime not loaded\"}");
        return;
    }

    NSString *reqBodyText = @"";
    if (!conn.uploadTempPath.length && conn.smallBodyBuf.length > 0) {
        reqBodyText = [[NSString alloc] initWithData:conn.smallBodyBuf encoding:NSUTF8StringEncoding] ?: @"";
    }
    conn.smallBodyBuf = nil;

    NSDictionary *reqObj = @{
        @"method": conn.method ?: @"GET",
        @"url": conn.url ?: @"/",
        @"path": conn.path ?: @"/",
        @"query": conn.query ?: @"",
        @"headers": conn.headers ?: @{},
        @"bodyText": reqBodyText,
        @"bodyFilePath": conn.uploadTempPath ?: @"",
        @"remoteAddress": conn.remoteAddress ?: @"127.0.0.1"
    };

    JSValue *resVal = [fn callWithArguments:@[reqObj]];
    NSDictionary *resDict = [resVal toDictionary];
    int status = [resDict[@"status"] intValue] ?: 200;
    NSDictionary *headers = [resDict[@"headers"] isKindOfClass:[NSDictionary class]] ? resDict[@"headers"] : @{};
    NSString *filePath = [resDict[@"filePath"] isKindOfClass:[NSString class]] ? resDict[@"filePath"] : nil;
    NSString *bodyBase64 = [resDict[@"bodyBase64"] isKindOfClass:[NSString class]] ? resDict[@"bodyBase64"] : nil;
    NSString *bodyText = [resDict[@"bodyText"] isKindOfClass:[NSString class]] ? resDict[@"bodyText"] : @"";

    NSData *bodyData = nil;
    long long contentLen = 0;
    int streamFd = -1;

    if (filePath.length > 0) {
        struct stat st;
        if (stat([filePath UTF8String], &st) == 0 && S_ISREG(st.st_mode)) {
            streamFd = open([filePath UTF8String], O_RDONLY);
            contentLen = st.st_size;
        }
    }
    if (streamFd < 0) {
        if (bodyBase64.length > 0) {
            bodyData = [[NSData alloc] initWithBase64EncodedString:bodyBase64 options:0];
        } else {
            bodyData = [bodyText dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
        }
        // Keep /health "enabled" field aligned with the native daemon toggle state.
        if (([conn.path isEqualToString:@"/health"] || [conn.path isEqualToString:@"/api/health"]) &&
            bodyData.length > 0 && ![self isDictationEnabledThreadSafe]) {
            id parsed = [NSJSONSerialization JSONObjectWithData:bodyData options:NSJSONReadingMutableContainers error:nil];
            if ([parsed isKindOfClass:[NSMutableDictionary class]]) {
                parsed[@"enabled"] = @NO;
                NSData *updated = [NSJSONSerialization dataWithJSONObject:parsed options:0 error:nil];
                if (updated) bodyData = updated;
            }
        }
        contentLen = (long long)bodyData.length;
    }

    NSMutableString *head = [NSMutableString stringWithFormat:@"HTTP/1.1 %d %@\r\n", status, HttpReasonPhrase(status)];
    for (id k in headers) {
        NSString *keyStr = [k description];
        NSString *low = [keyStr lowercaseString];
        if ([low isEqualToString:@"content-length"] ||
            [low isEqualToString:@"connection"] ||
            [low isEqualToString:@"transfer-encoding"]) {
            continue;
        }
        [head appendFormat:@"%@: %@\r\n", keyStr, headers[k]];
    }
    [head appendFormat:@"Content-Length: %lld\r\nConnection: close\r\n\r\n", contentLen];
    NSData *headBytes = [head dataUsingEncoding:NSUTF8StringEncoding];
    WriteAllBytes(clientFd, (const uint8_t *)headBytes.bytes, headBytes.length);

    if (streamFd >= 0) {
        uint8_t chunk[32768];
        ssize_t r;
        while ((r = read(streamFd, chunk, sizeof(chunk))) > 0) {
            WriteAllBytes(clientFd, chunk, (size_t)r);
        }
        close(streamFd);
    } else if (bodyData.length > 0) {
        WriteAllBytes(clientFd, (const uint8_t *)bodyData.bytes, bodyData.length);
    }

    if (clientFd >= 0) close(clientFd);
    [conn cleanupTempFile];
}

#pragma mark - TLS Upgrade Proxy Server (127.0.0.1:8080)

- (BOOL)startProxyServerOnPort:(int)port {
    [self stopProxyServer];

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        [self logMessage:[NSString stringWithFormat:@"[WARN] TLS proxy socket() failed: %s", strerror(errno)]];
        return NO;
    }

    int opt = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    // Strict loopback binding only (127.0.0.1)
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        [self logMessage:[NSString stringWithFormat:@"[WARN] TLS proxy failed to bind 127.0.0.1:%d (%s), degrading without proxy", port, strerror(errno)]];
        close(fd);
        return NO;
    }

    if (listen(fd, 32) < 0) {
        [self logMessage:[NSString stringWithFormat:@"[WARN] TLS proxy listen() failed on %d: %s", port, strerror(errno)]];
        close(fd);
        return NO;
    }

    self.proxyListenFd = fd;
    __weak typeof(self) weakSelf = self;
    dispatch_queue_t bgQueue = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, self.ioQueue);
    dispatch_source_set_event_handler(src, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        while (strongSelf.proxyListenFd >= 0) {
            struct sockaddr_in peer;
            socklen_t peerLen = sizeof(peer);
            int cfd = accept(strongSelf.proxyListenFd, (struct sockaddr *)&peer, &peerLen);
            if (cfd < 0) break;

            if (ntohl(peer.sin_addr.s_addr) != INADDR_LOOPBACK) {
                close(cfd);
                continue;
            }
            int one = 1;
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

            dispatch_async(bgQueue, ^{
                dispatch_semaphore_wait(strongSelf.proxyConcurrencySem, DISPATCH_TIME_FOREVER);
                [strongSelf handleProxyClientFd:cfd];
                dispatch_semaphore_signal(strongSelf.proxyConcurrencySem);
            });
        }
    });
    dispatch_source_set_cancel_handler(src, ^{
        close(fd);
    });
    self.proxyAcceptSource = src;
    dispatch_resume(src);
    [self logMessage:[NSString stringWithFormat:@"TLS upgrade proxy listening on 127.0.0.1:%d", port]];
    return YES;
}

- (void)stopProxyServer {
    dispatch_sync(self.ioQueue, ^{
        if (self.proxyAcceptSource) {
            dispatch_source_cancel(self.proxyAcceptSource);
            self.proxyAcceptSource = nil;
        }
        self.proxyListenFd = -1;
    });
}

- (void)handleProxyClientFd:(int)cfd {
    struct timeval tv;
    tv.tv_sec = 15;
    tv.tv_usec = 0;
    setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    NSMutableData *raw = [NSMutableData data];
    NSData *delim = [@"\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding];
    NSRange headEnd = NSMakeRange(NSNotFound, 0);
    uint8_t buf[16384];

    while (raw.length < 65536) {
        ssize_t n = recv(cfd, buf, sizeof(buf), 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            close(cfd);
            return;
        }
        [raw appendBytes:buf length:(NSUInteger)n];
        headEnd = [raw rangeOfData:delim options:0 range:NSMakeRange(0, raw.length)];
        if (headEnd.location != NSNotFound) break;
    }
    if (headEnd.location == NSNotFound) {
        WriteHttpJsonAndClose(cfd, 400, @"{\"status\":\"error\",\"error\":\"Malformed HTTP headers\"}");
        return;
    }

    NSData *headData = [raw subdataWithRange:NSMakeRange(0, headEnd.location)];
    NSString *headStr = [[NSString alloc] initWithData:headData encoding:NSUTF8StringEncoding] ?: @"";
    NSArray *lines = [headStr componentsSeparatedByString:@"\r\n"];
    if (lines.count == 0) {
        WriteHttpJsonAndClose(cfd, 400, @"{\"status\":\"error\",\"error\":\"Empty HTTP request\"}");
        return;
    }

    NSArray *reqLine = [lines[0] componentsSeparatedByString:@" "];
    NSString *method = reqLine.count > 0 ? [reqLine[0] uppercaseString] : @"GET";
    NSString *reqUrl = reqLine.count > 1 ? reqLine[1] : @"/";

    NSMutableDictionary *fwdHeaders = [NSMutableDictionary dictionary];
    long long contentLength = 0;
    BOOL isChunked = NO;
    for (NSUInteger i = 1; i < lines.count; i++) {
        NSRange colon = [lines[i] rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        NSString *origKey = [[lines[i] substringToIndex:colon.location]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSString *lowKey = [origKey lowercaseString];
        NSString *val = [[lines[i] substringFromIndex:colon.location + 1]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];

        if ([lowKey isEqualToString:@"content-length"]) {
            contentLength = [val longLongValue];
            continue;
        }
        if ([lowKey isEqualToString:@"transfer-encoding"]) {
            if ([[val lowercaseString] rangeOfString:@"chunked"].location != NSNotFound) {
                isChunked = YES;
            }
            continue;
        }
        if ([lowKey isEqualToString:@"host"] ||
            [lowKey isEqualToString:@"connection"] ||
            [lowKey isEqualToString:@"keep-alive"] ||
            [lowKey isEqualToString:@"proxy-connection"] ||
            [lowKey isEqualToString:@"te"] ||
            [lowKey isEqualToString:@"upgrade"]) {
            continue;
        }
        fwdHeaders[origKey] = val;
    }

    if (contentLength < 0 || contentLength > kMaxProxyBodyBytes) {
        WriteHttpJsonAndClose(cfd, 413, @"{\"status\":\"error\",\"error\":\"Proxy body too large\"}");
        return;
    }

    NSUInteger bodyOffset = headEnd.location + headEnd.length;
    NSMutableData *bodyBuf = [NSMutableData data];
    if (raw.length > bodyOffset) {
        [bodyBuf appendBytes:(const uint8_t *)raw.bytes + bodyOffset length:(raw.length - bodyOffset)];
    }

    NSData *bodyData = nil;
    if (isChunked) {
        BOOL complete = NO;
        bodyData = DecodeChunkedBodyData(bodyBuf, &complete);
        while (!complete && (long long)bodyBuf.length < kMaxProxyBodyBytes) {
            ssize_t n = recv(cfd, buf, sizeof(buf), 0);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) break;
            [bodyBuf appendBytes:buf length:(NSUInteger)n];
            bodyData = DecodeChunkedBodyData(bodyBuf, &complete);
        }
        if (!complete) {
            WriteHttpJsonAndClose(cfd, 400, @"{\"status\":\"error\",\"error\":\"Incomplete chunked body\"}");
            return;
        }
    } else if (contentLength > 0) {
        while ((long long)bodyBuf.length < contentLength) {
            ssize_t n = recv(cfd, buf, sizeof(buf), 0);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) break;
            long long need = contentLength - (long long)bodyBuf.length;
            [bodyBuf appendBytes:buf length:(NSUInteger)MIN((long long)n, need)];
        }
        if ((long long)bodyBuf.length > contentLength) {
            [bodyBuf setLength:(NSUInteger)contentLength];
        }
        bodyData = bodyBuf;
    }

    if ([reqUrl isEqualToString:@"/health"]) {
        WriteHttpJsonAndClose(cfd, 200, @"{\"ok\":true,\"proxy\":true,\"port\":8080}");
        return;
    }

    NSString *targetUrl = nil;
    if ([reqUrl hasPrefix:@"/https://"] || [reqUrl hasPrefix:@"/http://"]) {
        targetUrl = [reqUrl substringFromIndex:1];
    } else if ([reqUrl hasPrefix:@"https://"] || [reqUrl hasPrefix:@"http://"]) {
        targetUrl = reqUrl;
    } else {
        WriteHttpJsonAndClose(cfd, 400, @"{\"status\":\"error\",\"error\":\"Expected /https://... or /http://... target URL\"}");
        return;
    }

    AirVoiceTlsRequest *tlsReq = [[AirVoiceTlsRequest alloc] init];
    tlsReq.method = method;
    tlsReq.url = targetUrl;
    tlsReq.headers = fwdHeaders;
    if (bodyData.length > 0) {
        tlsReq.bodyData = bodyData;
    }
    tlsReq.caCertPath = [self resolveCaCertPath];
    tlsReq.timeoutMs = 15000;

    AirVoiceTlsResponse *resp = [AirVoiceTlsClient executeRequest:tlsReq];
    if (!resp || (!resp.ok && resp.status <= 0)) {
        NSString *errMsg = (resp && resp.errorMessage.length > 0) ? resp.errorMessage : @"Upstream TLS request failed";
        NSDictionary *errObj = @{ @"status": @"error", @"error": errMsg };
        NSData *errData = [NSJSONSerialization dataWithJSONObject:errObj options:0 error:nil];
        NSString *errStr = errData ? [[NSString alloc] initWithData:errData encoding:NSUTF8StringEncoding] : @"{\"status\":\"error\"}";
        WriteHttpJsonAndClose(cfd, 502, errStr);
        return;
    }

    NSData *respBody = resp.bodyData;
    if (!respBody && resp.bodyText.length > 0) {
        respBody = [resp.bodyText dataUsingEncoding:NSUTF8StringEncoding];
    }
    if (!respBody) respBody = [NSData data];

    int status = (int)(resp.status > 0 ? resp.status : 200);
    NSMutableString *respHead = [NSMutableString stringWithFormat:@"HTTP/1.1 %d %@\r\n", status, HttpReasonPhrase(status)];
    if ([resp.headers isKindOfClass:[NSDictionary class]]) {
        for (id k in resp.headers) {
            NSString *keyStr = [k description];
            NSString *low = [keyStr lowercaseString];
            if ([low isEqualToString:@"transfer-encoding"] ||
                [low isEqualToString:@"connection"] ||
                [low isEqualToString:@"keep-alive"] ||
                [low isEqualToString:@"content-length"]) {
                continue;
            }
            [respHead appendFormat:@"%@: %@\r\n", keyStr, resp.headers[k]];
        }
    }
    [respHead appendFormat:@"Content-Length: %lu\r\nConnection: close\r\n\r\n", (unsigned long)respBody.length];

    NSData *respHeadBytes = [respHead dataUsingEncoding:NSUTF8StringEncoding];
    WriteAllBytes(cfd, (const uint8_t *)respHeadBytes.bytes, respHeadBytes.length);
    if (respBody.length > 0) {
        WriteAllBytes(cfd, (const uint8_t *)respBody.bytes, respBody.length);
    }
    close(cfd);
}

#pragma mark - Native TLS & Config Bridge Helpers

- (id)readConfigObject {
    NSError *readErr = nil;
    NSData *data = [NSData dataWithContentsOfFile:@APP_CONFIG_FILE options:0 error:&readErr];
    if (!data || data.length == 0) {
        [self logMessage:[NSString stringWithFormat:@"Config diagnostic: unable to read %@ (%@)",
                          @APP_CONFIG_FILE, readErr.localizedDescription ?: @"empty or missing"]];
        return [NSNull null];
    }

    const uint8_t *rawBytes = (const uint8_t *)data.bytes;
    if (data.length >= 3 && rawBytes[0] == 0xEF && rawBytes[1] == 0xBB && rawBytes[2] == 0xBF) {
        data = [data subdataWithRange:NSMakeRange(3, data.length - 3)];
    }
    if (data.length == 0) {
        [self logMessage:[NSString stringWithFormat:@"Config diagnostic: %@ contains only UTF-8 BOM", @APP_CONFIG_FILE]];
        return [NSNull null];
    }

    NSError *err = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
    if (err || ![obj isKindOfClass:[NSDictionary class]]) {
        [self logMessage:[NSString stringWithFormat:@"Failed to parse %@: %@",
                          @APP_CONFIG_FILE, err.localizedDescription ?: @"invalid JSON"]];
        return [NSNull null];
    }

    NSDictionary *rawDict = (NSDictionary *)obj;
    NSMutableDictionary *cleaned = [NSMutableDictionary dictionaryWithCapacity:rawDict.count];
    NSCharacterSet *ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    for (id key in rawDict) {
        id val = rawDict[key];
        if ([val isKindOfClass:[NSString class]]) {
            cleaned[key] = [(NSString *)val stringByTrimmingCharactersInSet:ws];
        } else {
            cleaned[key] = val;
        }
    }

    NSString *asrKey = nil;
    for (NSString *k in @[@"asrApiKey", @"asr_api_key", @"apiKey", @"api_key"]) {
        id v = cleaned[k];
        if ([v isKindOfClass:[NSString class]] && [(NSString *)v length] > 0) {
            asrKey = (NSString *)v;
            break;
        }
    }
    if (!asrKey.length) {
        [self logMessage:[NSString stringWithFormat:@"Config diagnostic (%@): asrApiKey is empty", @APP_CONFIG_FILE]];
    }

    return cleaned;
}

- (NSDictionary *)executeTlsRequestFromJSValue:(JSValue *)reqVal {
    NSDictionary *dict = [reqVal toDictionary];
    if (![dict isKindOfClass:[NSDictionary class]]) {
        return @{ @"ok": @NO, @"status": @0, @"headers": @{}, @"bodyText": @"", @"error": @"Invalid TLS request object" };
    }

    uint64_t startEpoch = [self currentCancelEpoch];

    AirVoiceTlsRequest *req = [[AirVoiceTlsRequest alloc] init];
    req.method = [dict[@"method"] isKindOfClass:[NSString class]] ? dict[@"method"] : @"GET";
    req.url = [dict[@"url"] isKindOfClass:[NSString class]] ? dict[@"url"] : @"";

    if ([dict[@"headers"] isKindOfClass:[NSDictionary class]]) {
        NSDictionary *rawHeaders = dict[@"headers"];
        NSMutableDictionary *cleanHeaders = [NSMutableDictionary dictionaryWithCapacity:rawHeaders.count];
        for (id k in rawHeaders) {
            id v = rawHeaders[k];
            if ([k isKindOfClass:[NSString class]] && [v isKindOfClass:[NSString class]]) {
                cleanHeaders[k] = v;
            }
        }
        req.headers = cleanHeaders;
    }

    if ([dict[@"bodyText"] isKindOfClass:[NSString class]]) {
        NSString *bt = dict[@"bodyText"];
        if (bt.length > 0) {
            req.bodyData = [bt dataUsingEncoding:NSUTF8StringEncoding];
        }
    }

    if ([dict[@"multipartFields"] isKindOfClass:[NSDictionary class]]) {
        NSDictionary *rawFields = dict[@"multipartFields"];
        NSMutableDictionary *cleanFields = [NSMutableDictionary dictionaryWithCapacity:rawFields.count];
        for (id k in rawFields) {
            id v = rawFields[k];
            if ([k isKindOfClass:[NSString class]] && v != nil && v != [NSNull null]) {
                cleanFields[k] = [v isKindOfClass:[NSString class]] ? v : [v description];
            }
        }
        req.multipartFields = cleanFields;
    }

    if ([dict[@"multipartAudio"] isKindOfClass:[NSDictionary class]]) {
        NSDictionary *mpAudio = dict[@"multipartAudio"];
        req.multipartFieldName = [mpAudio[@"fieldName"] isKindOfClass:[NSString class]] ? mpAudio[@"fieldName"] : @"file";
        req.multipartFileName = [mpAudio[@"fileName"] isKindOfClass:[NSString class]] ? mpAudio[@"fileName"] : @"speech.wav";
        req.multipartMimeType = [mpAudio[@"mimeType"] isKindOfClass:[NSString class]] ? mpAudio[@"mimeType"] : @"audio/wav";

        NSString *wavHandle = [mpAudio[@"wavHandle"] isKindOfClass:[NSString class]] ? mpAudio[@"wavHandle"] : nil;
        NSData *audioData = nil;
        if (wavHandle.length > 0) {
            audioData = self.wavBuffers[wavHandle];
        }
        if (!audioData && [mpAudio[@"wavBase64"] isKindOfClass:[NSString class]]) {
            NSString *b64 = mpAudio[@"wavBase64"];
            if (b64.length > 0) {
                audioData = [[NSData alloc] initWithBase64EncodedString:b64 options:NSDataBase64DecodingIgnoreUnknownCharacters];
            }
        }
        req.multipartFileData = audioData;
    }

    req.caCertPath = [self resolveCaCertPath];

    NSInteger timeoutMs = 15000;
    if ([dict[@"timeoutMs"] respondsToSelector:@selector(integerValue)]) {
        NSInteger parsedTimeout = [dict[@"timeoutMs"] integerValue];
        if (parsedTimeout > 0) timeoutMs = parsedTimeout;
    }
    req.timeoutMs = timeoutMs;

    if (!req.url.length) {
        return @{ @"ok": @NO, @"status": @0, @"headers": @{}, @"bodyText": @"", @"error": @"Missing URL" };
    }

    // Run blocking mbedTLS network I/O on tlsWorkQueue while jsQueue waits on an interruptible semaphore,
    // keeping JSContext strictly single-threaded while allowing POST /cancel to abort wait in < 1ms.
    AppPendingTlsCall *call = [[AppPendingTlsCall alloc] init];
    [self.stateLock lock];
    if (self.cancelEpoch != startEpoch) {
        [self.stateLock unlock];
        return @{ @"ok": @NO, @"status": @0, @"headers": @{}, @"bodyText": @"", @"error": @"Cancelled" };
    }
    self.inflightTlsCall = call;
    [self.stateLock unlock];

    [self.tlsWorkQueue addOperationWithBlock:^{
        AirVoiceTlsResponse *bgResp = [AirVoiceTlsClient executeRequest:req];
        [call.lock lock];
        call.response = bgResp;
        call.completed = YES;
        [call.lock unlock];
        dispatch_semaphore_signal(call.semaphore);
    }];

    dispatch_semaphore_wait(call.semaphore, DISPATCH_TIME_FOREVER);

    [self.stateLock lock];
    if (self.inflightTlsCall == call) {
        self.inflightTlsCall = nil;
    }
    BOOL wasCancelled = (self.cancelEpoch != startEpoch);
    [self.stateLock unlock];

    if (wasCancelled) {
        return @{ @"ok": @NO, @"status": @0, @"headers": @{}, @"bodyText": @"", @"error": @"Cancelled" };
    }

    [call.lock lock];
    AirVoiceTlsResponse *resp = call.response;
    [call.lock unlock];

    if (!resp) {
        return @{ @"ok": @NO, @"status": @0, @"headers": @{}, @"bodyText": @"", @"error": @"Empty TLS response" };
    }

    NSString *bodyText = resp.bodyText;
    if (!bodyText && resp.bodyData.length > 0) {
        bodyText = [[NSString alloc] initWithData:resp.bodyData encoding:NSUTF8StringEncoding] ?: @"";
    }

    return @{
        @"ok": @(resp.ok),
        @"status": @(resp.status),
        @"headers": resp.headers ?: @{},
        @"bodyText": bodyText ?: @"",
        @"error": resp.errorMessage ?: @""
    };
}

#pragma mark - JSContext Lifecycle & Canonical 25-Symbol Bridge

- (void)installBridgeOnContext:(JSContext *)ctx {
    __weak typeof(self) weakSelf = self;

    ctx.exceptionHandler = ^(JSContext *context, JSValue *exception) {
        (void)context;
        [weakSelf logMessage:[NSString stringWithFormat:@"JS exception: %@", exception]];
    };

    ctx[@"__ios7Log"] = ^(JSValue *msg) {
        [weakSelf logMessage:SafeJSString(msg)];
    };

    ctx[@"__nativeLog"] = ^(JSValue *msg) {
        [weakSelf logMessage:SafeJSString(msg)];
    };

    ctx[@"__ios7GetLanIp"] = ^NSString * {
        return GetLanIPv4Address();
    };

    ctx[@"__ios7IsUserToggle"] = ^BOOL {
        return weakSelf.lastWasUserToggle;
    };

    ctx[@"__ios7OpenUrl"] = ^BOOL(JSValue *urlVal) {
        return OpenUrlViaSpringBoardServices(SafeJSString(urlVal));
    };

    ctx[@"__ios7SetTimeout"] = ^double(JSValue *fnVal, JSValue *msVal) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !fnVal || [fnVal isUndefined]) return 0;
        NSUInteger tid = ++strongSelf.timerSeq;
        double ms = [msVal toDouble];
        if (ms < 0) ms = 0;

        JSManagedValue *managedFn = [JSManagedValue managedValueWithValue:fnVal];
        [strongSelf.context.virtualMachine addManagedReference:managedFn withOwner:strongSelf];

        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, strongSelf.queue);
        dispatch_source_set_timer(timer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ms * NSEC_PER_MSEC)),
                                  DISPATCH_TIME_FOREVER,
                                  10 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(timer, ^{
            dispatch_source_cancel(timer);
            [strongSelf.timers removeObjectForKey:@(tid)];
            JSValue *cb = managedFn.value;
            if (cb && ![cb isUndefined]) {
                [cb callWithArguments:@[]];
            }
            if (strongSelf.context) {
                [strongSelf.context.virtualMachine removeManagedReference:managedFn withOwner:strongSelf];
            }
        });
        strongSelf.timers[@(tid)] = timer;
        dispatch_resume(timer);
        return (double)tid;
    };

    ctx[@"__ios7ClearTimeout"] = ^(JSValue *idVal) {
        NSNumber *key = @((NSUInteger)[idVal toUInt32]);
        dispatch_source_t timer = weakSelf.timers[key];
        if (timer) {
            dispatch_source_cancel(timer);
            [weakSelf.timers removeObjectForKey:key];
        }
    };

    ctx[@"__ios7GetBaseDir"] = ^NSString * {
        return @APP_DATA_DIR;
    };

    ctx[@"__ios7StatFile"] = ^NSDictionary *(JSValue *pathVal) {
        NSString *p = SafeJSString(pathVal);
        struct stat st;
        if (!p.length || stat([p UTF8String], &st) != 0) {
            return @{ @"exists": @NO, @"isDirectory": @NO, @"isFile": @NO, @"size": @0, @"mtimeMs": @0 };
        }
        return @{
            @"exists": @YES,
            @"isDirectory": @(S_ISDIR(st.st_mode)),
            @"isFile": @(S_ISREG(st.st_mode)),
            @"size": @((double)st.st_size),
            @"mtimeMs": @((double)st.st_mtime * 1000.0)
        };
    };

    ctx[@"__ios7ListFiles"] = ^NSArray *(JSValue *dirVal) {
        NSString *dir = SafeJSString(dirVal);
        NSFileManager *fm = [NSFileManager defaultManager];
        NSArray *names = [fm contentsOfDirectoryAtPath:dir error:nil];
        if (!names) return @[];
        NSMutableArray *result = [NSMutableArray arrayWithCapacity:names.count];
        for (NSString *name in names) {
            NSString *full = [dir stringByAppendingPathComponent:name];
            struct stat st;
            if (stat([full UTF8String], &st) != 0) continue;
            [result addObject:@{
                @"name": name,
                @"size": @((double)st.st_size),
                @"mtimeMs": @((double)st.st_mtime * 1000.0),
                @"isDirectory": @(S_ISDIR(st.st_mode))
            }];
        }
        return result;
    };

    ctx[@"__ios7ReadFileBase64"] = ^id(JSValue *pathVal, JSValue *offsetVal, JSValue *lenVal) {
        NSString *p = SafeJSString(pathVal);
        NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:p];
        if (!fh) return [NSNull null];
        unsigned long long offset = (unsigned long long)MAX(0.0, [offsetVal toDouble]);
        NSUInteger len = (NSUInteger)MAX(0.0, [lenVal toDouble]);
        [fh seekToFileOffset:offset];
        NSData *data = (len > 0) ? [fh readDataOfLength:len] : [fh readDataToEndOfFile];
        [fh closeFile];
        return [data base64EncodedStringWithOptions:0];
    };

    ctx[@"__ios7WriteFileBase64"] = ^BOOL(JSValue *pathVal, JSValue *b64Val, JSValue *appendVal) {
        NSString *p = SafeJSString(pathVal);
        NSData *data = [[NSData alloc] initWithBase64EncodedString:SafeJSString(b64Val) options:0];
        if (!p.length || !data) return NO;
        [[NSFileManager defaultManager] createDirectoryAtPath:[p stringByDeletingLastPathComponent]
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
        if ([appendVal toBool] && [[NSFileManager defaultManager] fileExistsAtPath:p]) {
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:p];
            if (!fh) return NO;
            [fh seekToEndOfFile];
            [fh writeData:data];
            [fh closeFile];
            return YES;
        }
        return [data writeToFile:p atomically:YES];
    };

    ctx[@"__ios7Mkdirp"] = ^BOOL(JSValue *pathVal) {
        NSString *p = SafeJSString(pathVal);
        if (!p.length) return NO;
        return [[NSFileManager defaultManager] createDirectoryAtPath:p
                                         withIntermediateDirectories:YES
                                                          attributes:nil
                                                               error:nil];
    };

    ctx[@"__ios7DeleteFile"] = ^BOOL(JSValue *pathVal) {
        NSString *p = SafeJSString(pathVal);
        if (!p.length) return NO;
        return [[NSFileManager defaultManager] removeItemAtPath:p error:nil];
    };

    ctx[@"__ios7MoveFile"] = ^BOOL(JSValue *srcVal, JSValue *destVal, JSValue *appendVal) {
        NSString *src = SafeJSString(srcVal);
        NSString *dst = SafeJSString(destVal);
        NSFileManager *fm = [NSFileManager defaultManager];
        if (!src.length || !dst.length || ![fm fileExistsAtPath:src]) return NO;
        [fm createDirectoryAtPath:[dst stringByDeletingLastPathComponent]
      withIntermediateDirectories:YES
                       attributes:nil
                            error:nil];
        if ([appendVal toBool] && [fm fileExistsAtPath:dst]) {
            NSData *chunk = [NSData dataWithContentsOfFile:src];
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:dst];
            if (!fh || !chunk) return NO;
            [fh seekToEndOfFile];
            [fh writeData:chunk];
            [fh closeFile];
            [fm removeItemAtPath:src error:nil];
            return YES;
        }
        [fm removeItemAtPath:dst error:nil];
        if (rename([src UTF8String], [dst UTF8String]) == 0) {
            return YES;
        }
        BOOL copied = [fm copyItemAtPath:src toPath:dst error:nil];
        if (copied) [fm removeItemAtPath:src error:nil];
        return copied;
    };

    ctx[@"__ios7HttpStart"] = ^int(JSValue *portVal, JSValue *handlerVal) {
        return [weakSelf startHttpServerOnPort:[portVal toInt32] handler:handlerVal];
    };

    ctx[@"__ios7HttpStop"] = ^{
        [weakSelf stopHttpServer];
    };

    ctx[@"__ios7AudioStart"] = ^NSDictionary * {
        NSError *err = nil;
        BOOL ok = [[AirVoiceAudioRecorder sharedRecorder] startRecording:&err];
        if (!ok) {
            return @{ @"ok": @NO, @"error": err.localizedDescription ?: @"Failed to start AudioQueue recording" };
        }
        return @{ @"ok": @YES, @"error": @"" };
    };

    ctx[@"__ios7AudioStop"] = ^NSDictionary * {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return @{ @"ok": @NO, @"wavHandle": @"", @"byteLength": @0, @"durationMs": @0, @"error": @"Daemon released" };
        }
        NSUInteger durMs = 0;
        NSError *err = nil;
        NSData *wavData = [[AirVoiceAudioRecorder sharedRecorder] stopRecordingWithDurationMs:&durMs error:&err];
        if (!wavData || wavData.length == 0) {
            return @{
                @"ok": @NO,
                @"wavHandle": @"",
                @"byteLength": @0,
                @"durationMs": @0,
                @"error": err.localizedDescription ?: @"No active recording buffer"
            };
        }
        NSString *handleId = [NSString stringWithFormat:@"wav-%llu", (unsigned long long)(++strongSelf.wavSeq)];
        strongSelf.wavBuffers[handleId] = wavData;
        return @{
            @"ok": @YES,
            @"wavHandle": handleId,
            @"byteLength": @(wavData.length),
            @"durationMs": @(durMs),
            @"error": @""
        };
    };

    ctx[@"__ios7AudioCancel"] = ^BOOL {
        [[AirVoiceAudioRecorder sharedRecorder] cancelRecording];
        [weakSelf.wavBuffers removeAllObjects];
        return YES;
    };

    ctx[@"__ios7AudioReleaseWav"] = ^(JSValue *handleVal) {
        NSString *handleId = SafeJSString(handleVal);
        if (handleId.length > 0) {
            [weakSelf.wavBuffers removeObjectForKey:handleId];
        }
    };

    ctx[@"__ios7TlsRequest"] = ^NSDictionary *(JSValue *reqVal) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return @{ @"ok": @NO, @"status": @0, @"headers": @{}, @"bodyText": @"", @"error": @"Daemon released" };
        }
        return [strongSelf executeTlsRequestFromJSValue:reqVal];
    };

    ctx[@"__nativeHttpRequest"] = ^NSDictionary *(JSValue *reqVal) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return @{ @"ok": @NO, @"status": @0, @"headers": @{}, @"bodyText": @"", @"error": @"Daemon released" };
        }
        return [strongSelf executeTlsRequestFromJSValue:reqVal];
    };

    ctx[@"__ios7ReadConfig"] = ^id {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        return strongSelf ? [strongSelf readConfigObject] : [NSNull null];
    };

    ctx[@"__nativeReadConfig"] = ^id {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        return strongSelf ? [strongSelf readConfigObject] : [NSNull null];
    };
}

- (void)startHostWithUserToggle:(BOOL)userToggle {
    [self stopHost];
    self.lastWasUserToggle = userToggle;

    NSString *bundlePath = [self resolveBundleJsPath];
    NSString *script = bundlePath ? [NSString stringWithContentsOfFile:bundlePath
                                                              encoding:NSUTF8StringEncoding
                                                                 error:nil] : nil;
    if (!script.length) {
        [self logMessage:[NSString stringWithFormat:@"Missing JS bundle (checked %@ and %@)", @APP_MAIN_JS_FILE, @APP_LEGACY_MAIN_JS_FILE]];
        [self.stateLock lock];
        self.dictationEnabled = NO;
        [self.stateLock unlock];
        [self syncPublicState:NO];
        return;
    }

    JSContext *ctx = [[JSContext alloc] init];
    self.context = ctx;
    [self installBridgeOnContext:ctx];

    [self logMessage:[NSString stringWithFormat:@"Evaluating %@ (userToggle=%d, headless=1)", bundlePath, (int)userToggle]];
    [ctx evaluateScript:script];
    JSValue *startFn = ctx[@"start"];
    if (startFn && ![startFn isUndefined]) {
        // Headless launch: strictly pass openBrowser=@NO and never open Safari.
        [startFn callWithArguments:@[@{ @"isUserToggle": @(userToggle), @"openBrowser": @NO }]];
    }
    self.running = YES;
}

- (void)setDictationEnabled:(BOOL)enabled userToggle:(BOOL)userToggle {
    self.lastWasUserToggle = userToggle;
    if (enabled) {
        [self.stateLock lock];
        self.dictationEnabled = YES;
        [self.stateLock unlock];

        if (!self.running || !self.context || self.listenFd < 0) {
            [self startHostWithUserToggle:userToggle];
        }
        [self syncPublicState:self.running];
    } else {
        [self.stateLock lock];
        self.dictationEnabled = NO;
        [self.stateLock unlock];

        [self triggerImmediateCancel];
        [self syncPublicState:NO];
    }
}

- (void)stopHost {
    for (dispatch_source_t timer in self.timers.allValues) {
        dispatch_source_cancel(timer);
    }
    [self.timers removeAllObjects];

    [self cancelRecordingAndInflightTls];
    [self.wavBuffers removeAllObjects];

    if (self.context) {
        JSValue *stopFn = self.context[@"stop"];
        if (stopFn && ![stopFn isUndefined]) {
            [stopFn callWithArguments:@[]];
        }
    }
    [self stopHttpServer];
    self.context = nil;
    self.running = NO;
}

@end

int main(int argc, char *argv[]) {
    (void)argc;
    (void)argv;
    signal(SIGPIPE, SIG_IGN);

    @autoreleasepool {
        [[NSFileManager defaultManager] createDirectoryAtPath:@APP_RUNTIME_DIR
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
        [[NSFileManager defaultManager] createDirectoryAtPath:@APP_DATA_DIR
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
        [[NSFileManager defaultManager] createDirectoryAtPath:@APP_TMP_DIR
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
        [[NSString stringWithFormat:@"%d\n", getpid()] writeToFile:@APP_PID_FILE
                                                        atomically:YES
                                                          encoding:NSUTF8StringEncoding
                                                             error:nil];

        dispatch_queue_t serialQueue = dispatch_queue_create(APP_QUEUE_LABEL, DISPATCH_QUEUE_SERIAL);
        AppDaemon *daemon = [[AppDaemon alloc] initWithQueue:serialQueue];

        int toggleToken = NOTIFY_TOKEN_INVALID;
        int startToken = NOTIFY_TOKEN_INVALID;
        int stopToken = NOTIFY_TOKEN_INVALID;
        int reloadToken = NOTIFY_TOKEN_INVALID;
        int ipcToken = NOTIFY_TOKEN_INVALID;

        notify_register_dispatch(APP_NOTIFY_TOGGLE, &toggleToken, serialQueue, ^(int token) {
            uint64_t state = 0;
            if (notify_get_state(token, &state) == NOTIFY_STATUS_OK) {
                [daemon setDictationEnabled:(state != 0) userToggle:YES];
            }
        });

        notify_register_dispatch(APP_NOTIFY_START, &startToken, serialQueue, ^(int token) {
            (void)token;
            if (toggleToken != NOTIFY_TOKEN_INVALID) notify_set_state(toggleToken, 1);
            [daemon setDictationEnabled:YES userToggle:YES];
        });

        notify_register_dispatch(APP_NOTIFY_STOP, &stopToken, serialQueue, ^(int token) {
            (void)token;
            if (toggleToken != NOTIFY_TOKEN_INVALID) notify_set_state(toggleToken, 0);
            [daemon setDictationEnabled:NO userToggle:YES];
        });

        notify_register_dispatch(APP_NOTIFY_RELOAD, &reloadToken, serialQueue, ^(int token) {
            (void)token;
            [daemon logMessage:@"Hot-reloading bundle.js via Darwin notification"];
            BOOL keepEnabled = [daemon isDictationEnabledThreadSafe];
            [daemon startHostWithUserToggle:NO];
            [daemon setDictationEnabled:keepEnabled userToggle:NO];
        });

        notify_register_dispatch(AIRVOICE_NOTIFY_IPC_CMD, &ipcToken, daemon.ioQueue, ^(int token) {
            (void)token;
            [daemon handleIpcCommandPlist];
        });

        // Restore persisted ON/OFF state on boot, keeping 127.0.0.1:18080 and 127.0.0.1:8080 ready.
        NSString *diskRaw = [NSString stringWithContentsOfFile:@APP_STATE_FILE
                                                      encoding:NSUTF8StringEncoding
                                                         error:nil];
        BOOL bootOn = diskRaw &&
            [[diskRaw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] isEqualToString:@"1"];

        dispatch_async(serialQueue, ^{
            [daemon startProxyServerOnPort:APP_PROXY_PORT];
            [daemon startHostWithUserToggle:NO];
            [daemon setDictationEnabled:bootOn userToggle:NO];
        });

        dispatch_main();
    }
    return 0;
}

__asm__(
    ".section __TEXT,__info_plist\n"
    ".globl _kAirVoiceEmbeddedInfoPlist\n"
    ".no_dead_strip _kAirVoiceEmbeddedInfoPlist\n"
    "_kAirVoiceEmbeddedInfoPlist:\n"
    ".incbin \"Info.plist\"\n"
    ".text\n"
);
