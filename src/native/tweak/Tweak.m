#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#include <AudioToolbox/AudioToolbox.h>
#include <substrate.h>
#include <notify.h>
#include <dlfcn.h>
#include <spawn.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <string.h>
#include <stdio.h>
#include <math.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#import "AppGeneratedConfig.h"
#include "AirVoiceSession.h"

extern char **environ;

#define AIRVOICE_IPC_CMD_PLIST    APP_TMP_DIR "/ipc_cmd.plist"
#define AIRVOICE_IPC_CMD_TMP      APP_TMP_DIR "/ipc_cmd.plist.tmp"
#define AIRVOICE_IPC_REPLY_PLIST  APP_TMP_DIR "/ipc_reply.plist"
#define AIRVOICE_NOTIFY_IPC_CMD   "com.local.airvoice7.ipc"
#define AIRVOICE_LOCKSTATE_NOTIFY "com.apple.springboard.lockstate"

typedef NS_ENUM(NSInteger, AirVoiceTweakState) {
    AirVoiceTweakStateIdle = 0,
    AirVoiceTweakStateRecording = 1,
    AirVoiceTweakStateProcessing = 2
};

static int gToggleToken = NOTIFY_TOKEN_INVALID;
static int gStateSyncToken = NOTIFY_TOKEN_INVALID;
static int gTweakActiveToken = NOTIFY_TOKEN_INVALID;
static int gStateWatchToken = NOTIFY_TOKEN_INVALID;
static int gLockWatchToken = NOTIFY_TOKEN_INVALID;

static CFAbsoluteTime gLastToggleAt = 0;

static AirVoiceTweakState gDictationState = AirVoiceTweakStateIdle;
static id gOwner;
static __weak id gKeyboard;
static BOOL gCanStop, gCanCancel;
static int gLevelToken = NOTIFY_TOKEN_INVALID;
static uint64_t gDictationEpoch = 0;
static uint64_t gIpcSeq = 0;
static dispatch_queue_t gNetQueue = nil;
static SystemSoundID gDictSounds[3] = {0, 0, 0};

// SpringBoard original IMPs
static UIImage *(*orig_SBApplicationIcon_generateIconImage)(id, SEL, int) = NULL;
static void (*orig_SBIconController_iconTapped)(id, SEL, id) = NULL;

// UIDictationController & UIKeyboardImpl original IMPs
static BOOL (*orig_UIDictationController_supportsInputMode_error)(id, SEL, id, NSError * __autoreleasing *) = NULL;
static id (*orig_UIDictationController_dictationConnection)(id, SEL) = NULL;
static void (*orig_UIKeyboardImpl_dismissKeyboard)(id, SEL) = NULL;

@interface NSObject (AirVoicePrivateUIKitAndSB)
+ (instancetype)sharedInstance;
+ (instancetype)activeInstance;
- (id)model;
- (BOOL)isEditing;
- (id)icon;
- (void)setHighlighted:(BOOL)highlighted;
- (id)expectedIconForDisplayIdentifier:(NSString *)identifier;
- (NSString *)applicationBundleID;
- (NSString *)leafIdentifier;
- (void)reloadIconImagePurgingImageCache:(BOOL)purge;
- (void)insertText:(NSString *)text;
- (void)returnToKeyboard;
- (void)finishReturnToKeyboard;
- (id)delegate;
- (void)dictationConnectionSpeechRecordingWillBegin:(id)connection;
- (void)dictationConnectionSpeechRecordingDidBegin:(id)connection;
- (void)dictationConnectionSpeechRecordingDidEnd:(id)connection;
- (void)dictationConnectionSpeechRecordingDidCancel:(id)connection;
@end

#pragma mark - Helpers & State Sync

static dispatch_queue_t AirVoiceNetQueue(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gNetQueue = dispatch_queue_create("com.local.airvoice7.tweak.net", DISPATCH_QUEUE_SERIAL);
    });
    return gNetQueue;
}

__attribute__((noinline))
static void SoundDone(SystemSoundID sound, void *unused) {
    NSLog(@"[AVT] sound complete %u", (unsigned)sound);
}

static void PlayDictationSound(int idx) {
    static const char * const kCafs[3] = { "jbl_begin.caf", "jbl_confirm.caf", "jbl_cancel.caf" };
    static const SystemSoundID kFallbacks[3] = { 1110, 1111, 1112 };
    if (!gDictSounds[idx]) {
        OSStatus status = -1;
        char path[80];
        int n = snprintf(path, sizeof(path), "/System/Library/Audio/UISounds/%s", kCafs[idx]);
        if (n > 0 && n < (int)sizeof(path) && access(path, R_OK) == 0) {
            CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)n, false);
            if (url) {
                status = AudioServicesCreateSystemSoundID(url, &gDictSounds[idx]);
                CFRelease(url);
            }
        }
        if (status) gDictSounds[idx] = kFallbacks[idx];
        OSStatus cb = AudioServicesAddSystemSoundCompletion(gDictSounds[idx],
            CFRunLoopGetMain(), NULL, SoundDone, NULL);
        NSLog(@"[AVT] sound %d create=%d callback=%d", idx, (int)status, (int)cb);
    }
    NSLog(@"[AVT] play %u", (unsigned)gDictSounds[idx]);
    AudioServicesPlaySystemSound(gDictSounds[idx]);
}

static BOOL ReadDiskState(void) {
    int fd = open(APP_STATE_FILE, O_RDONLY);
    if (fd < 0) return NO;
    char ch = 0;
    ssize_t n = read(fd, &ch, 1);
    close(fd);
    return (n == 1 && ch == '1');
}

__attribute__((noinline))
static void SyncNotifyStates(uint64_t val) {
    if (gToggleToken != NOTIFY_TOKEN_INVALID) notify_set_state(gToggleToken, val);
    if (gStateSyncToken != NOTIFY_TOKEN_INVALID) notify_set_state(gStateSyncToken, val);
}

__attribute__((noinline))
static BOOL IsAirVoiceEnabled(void) {
    uint64_t s = 0;
    if (gStateSyncToken != NOTIFY_TOKEN_INVALID && notify_get_state(gStateSyncToken, &s) == NOTIFY_STATUS_OK) return s != 0;
    if (gToggleToken != NOTIFY_TOKEN_INVALID && notify_get_state(gToggleToken, &s) == NOTIFY_STATUS_OK) return s != 0;
    return NO;
}

__attribute__((noinline))
static BOOL IsRecordingActive(void) {
    return IsAirVoiceEnabled() && gDictationState == AirVoiceTweakStateRecording;
}

__attribute__((noinline))
static float ReadLevel(unsigned tag) {
    uint64_t levels = 0;
    notify_get_state(gLevelToken, &levels);
    float amplitude = (float)((tag == 4 ? levels >> 16 : levels) & 65535) / 32768.f;
    float db = amplitude > 0 ? 20.f * log10f(amplitude) : -96.f;
    return tag == 5 ? fmaxf(0.f, 1.f + db / 60.f) : db;
}

#pragma mark - Compact POSIX Loopback HTTP + Sandbox Plist Fallback

static int ConnectLoopback(int timeoutMs, int *outErrno) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) { if (outErrno) *outErrno = errno; return -1; }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    struct timeval tv = { timeoutMs / 1000, (timeoutMs % 1000) * 1000 };
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    struct sockaddr_in addr = { 0 };
    addr.sin_family = AF_INET;
    addr.sin_port = htons(APP_DEFAULT_PORT);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        if (outErrno) *outErrno = errno;
        close(fd);
        return -1;
    }
    return fd;
}

__attribute__((noinline))
static BOOL ParseResponseObj(id obj, const char *path, NSString **outText) {
    if (![obj isKindOfClass:[NSDictionary class]]) return NO;
    NSDictionary *d = (NSDictionary *)obj;
    if ([d[@"status"] isEqual:@"error"]) {
        NSLog(@"[AVT] %s err=%@", path, d[@"error"] ?: @"?");
        return NO;
    }
    const char *cmd = path[0] == '/' ? path + 1 : path;
    NSString *expected = cmd[0] == 'c' ? @"cancelled" : !strcmp(cmd, "start") ? @"recording" : @"ok";
    if (![d[@"status"] isEqual:expected]) return NO;
    if (outText && [d[@"text"] isKindOfClass:[NSString class]]) *outText = d[@"text"];
    return YES;
}

__attribute__((noinline))
static BOOL SendPlistFallbackCommand(const char *cmd, int timeoutMs, NSString **outText) {
    uint64_t seq = ++gIpcSeq;
    char xml[200];
    int xmlLen = snprintf(xml, sizeof(xml),
        "<plist version=\"1.0\"><dict>"
        "<key>cmd</key><string>%s</string>"
        "<key>seq</key><integer>%llu</integer>"
        "</dict></plist>",
        cmd, (unsigned long long)seq);
    int pfd = open(AIRVOICE_IPC_CMD_TMP, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (pfd < 0) return NO;
    ssize_t wn = write(pfd, xml, (size_t)xmlLen);
    close(pfd);
    if (wn != xmlLen || rename(AIRVOICE_IPC_CMD_TMP, AIRVOICE_IPC_CMD_PLIST) != 0) {
        unlink(AIRVOICE_IPC_CMD_TMP);
        return NO;
    }
    notify_post(AIRVOICE_NOTIFY_IPC_CMD);
    if (cmd[0] == 'c') return YES;

    for (int i = 0; i < timeoutMs / 40; i++) {
        NSDictionary *reply = [NSDictionary dictionaryWithContentsOfFile:@AIRVOICE_IPC_REPLY_PLIST];
        if (reply && [reply[@"seq"] unsignedLongLongValue] == seq) {
            return ParseResponseObj(reply, cmd, outText);
        }
        usleep(40000);
    }
    return NO;
}

__attribute__((noinline))
static BOOL SendLoopbackPost(const char *path, int timeoutMs, BOOL allowFallback, NSString **outText) {
    int errCode = 0;
    int fd = ConnectLoopback(timeoutMs, &errCode);
    if (fd < 0) {
        if (allowFallback && (errCode == EACCES || errCode == EPERM)) {
            return SendPlistFallbackCommand(path + 1, timeoutMs, outText);
        }
    } else {
        char req[112];
        int reqLen = snprintf(req, sizeof(req), "POST %s HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\nContent-Length: 0\r\n\r\n", path);
        ssize_t sn = send(fd, req, (size_t)reqLen, 0);
        char buf[8192];
        size_t len = 0;
        ssize_t n = 0;
        if (sn == reqLen) {
            while (len < sizeof(buf) - 1 && (n = recv(fd, buf + len, sizeof(buf) - 1 - len, 0)) > 0) len += (size_t)n;
        }
        errCode = (sn != reqLen || n < 0) ? errno : 0;
        close(fd);

        char *sep = (len > 0) ? (buf[len] = '\0', strstr(buf, "\r\n\r\n")) : NULL;
        if (sep) {
            char *body = sep + 4;
            id obj = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytesNoCopy:body length:len - (size_t)(body - buf) freeWhenDone:NO]
                                                     options:0
                                                       error:nil];
            return ParseResponseObj(obj, path, outText);
        }
    }
    NSLog(@"[AVT] %s io=%d", path, errCode);
    return NO;
}

#pragma mark - SpringBoard Headless Dual-State Icon & Lockscreen

static BOOL IsTargetIcon(__unsafe_unretained id icon) {
    NSString *bid = nil;
    if ([icon respondsToSelector:@selector(applicationBundleID)]) bid = [icon applicationBundleID];
    else if ([icon respondsToSelector:@selector(leafIdentifier)]) bid = [icon leafIdentifier];
    return [bid isEqualToString:@APP_BUNDLE_ID];
}

static void RefreshSpringBoardIcon(void) {
    id ctrl = [NSClassFromString(@"SBIconController") sharedInstance];
    id model = [ctrl respondsToSelector:@selector(model)] ? [ctrl model] : nil;
    id icon = [model respondsToSelector:@selector(expectedIconForDisplayIdentifier:)]
        ? [model expectedIconForDisplayIdentifier:@APP_BUNDLE_ID]
        : nil;
    if ([icon respondsToSelector:@selector(reloadIconImagePurgingImageCache:)]) {
        [icon reloadIconImagePurgingImageCache:YES];
    }
}

static void ToggleInPlace(void) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - gLastToggleAt < 0.25) return;
    gLastToggleAt = now;

    uint64_t nextState = IsAirVoiceEnabled() ? 0 : 1;
    mkdir(APP_RUNTIME_DIR, 0755);
    int sfd = open(APP_STATE_FILE, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (sfd >= 0) {
        char ch = nextState ? '1' : '0';
        (void)write(sfd, &ch, 1);
        close(sfd);
    }

    SyncNotifyStates(nextState);
    notify_post(APP_NOTIFY_STATE);
    notify_post(nextState ? APP_NOTIFY_START : APP_NOTIFY_STOP);
    notify_post(APP_NOTIFY_TOGGLE);

    AudioServicesPlaySystemSound(nextState ? 1104 : 1105);
    RefreshSpringBoardIcon();

    // Headless: NEVER launch AirVoice7 UI or open Safari!
    dispatch_async(AirVoiceNetQueue(), ^{
        if (!nextState) {
            SendLoopbackPost("/cancel", 600, NO, nil);
            return;
        }
        int fd = ConnectLoopback(60, NULL);
        if (fd >= 0) { close(fd); return; }
        const char *bin = (access(APP_DAEMON_BIN_PATH, X_OK) == 0) ? APP_DAEMON_BIN_PATH : APP_FALLBACK_DAEMON_BIN_PATH;
        if (access(bin, X_OK) == 0) {
            pid_t pid = 0;
            char *argv[] = { (char *)bin, NULL };
            posix_spawn(&pid, bin, NULL, NULL, argv, environ);
        }
    });
}

static void CountHook(id obj, SEL sel);

static UIImage *hook_SBApplicationIcon_generateIconImage(__unsafe_unretained id self, SEL _cmd, int format) {
    CountHook(self, _cmd);
    UIImage *origImg = orig_SBApplicationIcon_generateIconImage(self, _cmd, format);
    if (origImg && IsTargetIcon(self) && IsAirVoiceEnabled()) {
        NSString *imgPath = (origImg.scale >= 2.0)
            ? @APP_BUNDLE_PATH "/Icon-On-76@2x.png"
            : @APP_BUNDLE_PATH "/Icon-On-76.png";
        UIImage *onImg = [UIImage imageWithContentsOfFile:imgPath];
        if (onImg) {
            CGRect rect = (CGRect){ {0.0, 0.0}, origImg.size };
            UIGraphicsBeginImageContextWithOptions(rect.size, NO, origImg.scale);
            [origImg drawInRect:rect];
            [onImg drawInRect:rect blendMode:kCGBlendModeSourceIn alpha:1.0];
            UIImage *masked = UIGraphicsGetImageFromCurrentImageContext();
            UIGraphicsEndImageContext();
            if (masked) return masked;
        }
    }
    return origImg;
}

static void hook_SBIconController_iconTapped(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id iconView) {
    CountHook(self, _cmd);
    BOOL editing = [self respondsToSelector:@selector(isEditing)] ? [self isEditing] : NO;
    id icon = [iconView respondsToSelector:@selector(icon)] ? [iconView icon] : nil;
    if (!editing && IsTargetIcon(icon)) {
        if ([iconView respondsToSelector:@selector(setHighlighted:)]) [iconView setHighlighted:NO];
        ToggleInPlace();
        return;
    }
    orig_SBIconController_iconTapped(self, _cmd, iconView);
}

#pragma mark - AFDictationConnection Proxy State Machine (Native UIDictationController UI)

__attribute__((noinline))
static void NotifyDelegate1(id conn, SEL sel) {
    id delegate = [conn respondsToSelector:@selector(delegate)] ? [conn delegate] : nil;
    NSLog(@"[AVT] delegate %s %s supported=%d", object_getClassName(delegate),
          sel_getName(sel), [delegate respondsToSelector:sel]);
    if ([delegate respondsToSelector:sel])
        ((void (*)(id,SEL,id))[delegate methodForSelector:sel])(delegate,sel,conn);
}

// Release ownership before callbacks. UIKit can synchronously re-enter stop/cancel.
static void FinishVoice(NSString *text, BOOL cancelled) {
    id conn = gOwner;
    if (!conn) return;
    id keyboard = gKeyboard;
    gOwner = nil;
    gKeyboard = nil;
    gDictationEpoch++;
    gDictationState = AirVoiceTweakStateIdle;
    NSLog(@"[AVT] finish %s", cancelled ? "cancel" : text.length ? "success" : "error");
    if (cancelled) NotifyDelegate1(conn, @selector(dictationConnectionSpeechRecordingDidCancel:));
    else if (!text.length) {
        SEL fail = NSSelectorFromString(@"dictationConnection:didFailWithError:");
        id d = [conn respondsToSelector:@selector(delegate)] ? [conn delegate] : nil;
        if ([d respondsToSelector:fail])
            ((void (*)(id,SEL,id,id))[d methodForSelector:fail])(d,fail,conn,
                [NSError errorWithDomain:@"AirVoice7" code:1 userInfo:nil]);
    }
    Class dvCls = NSClassFromString(@"UIDictationView");

    id dictView = [dvCls respondsToSelector:@selector(activeInstance)] ? [dvCls activeInstance] : nil;
    if (!dictView && [dvCls respondsToSelector:@selector(sharedInstance)]) dictView = [dvCls sharedInstance];
    if ([dictView respondsToSelector:@selector(returnToKeyboard)]) {
        [dictView returnToKeyboard];
    } else if ([dictView respondsToSelector:@selector(finishReturnToKeyboard)]) {
        [dictView finishReturnToKeyboard];
    }
    if (text.length && keyboard && keyboard == [NSClassFromString(@"UIKeyboardImpl") activeInstance]
        && [keyboard respondsToSelector:@selector(insertText:)]) {
        [keyboard insertText:text];
    } else if (text.length) NSLog(@"[AVT] skipped insert: keyboard changed");
}

static void CancelBackgroundRecordingOnly(void) {
    if (!gOwner) return;
    dispatch_async(AirVoiceNetQueue(), ^{
        SendLoopbackPost("/cancel", 2000, YES, nil);
    });
    FinishVoice(nil, YES);
}

static void HandleAFStopSpeech(id conn);

// Reserve the connection while /start is pending. A quick Done is deferred until ACK.
static BOOL gStarting, gStopPending;

static void DispatchAFVoiceOp(id conn, BOOL stop) {
    uint64_t epoch = gDictationEpoch;
    dispatch_async(AirVoiceNetQueue(), ^{
        NSString *text = nil;
        BOOL ok = SendLoopbackPost(stop ? "/stop" : "/start", stop ? 35000 : 3000, YES, &text);
        NSLog(@"[AVT] %s ok=%d chars=%lu", stop ? "stop" : "start", ok, (unsigned long)text.length);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (epoch != gDictationEpoch || conn != gOwner) return;
            if (!ok || stop) {
                FinishVoice(ok ? text : nil, NO);
                return;
            }
            gStarting = NO;
            gDictationState = AirVoiceTweakStateRecording;
            NotifyDelegate1(conn, @selector(dictationConnectionSpeechRecordingDidBegin:));
            if (gStopPending && conn == gOwner) HandleAFStopSpeech(conn);
        });
    });
}

static BOOL HandleAFStartSpeech(id conn) {
    if (![NSThread isMainThread]) return NO;
    if (gOwner) return gOwner == conn;
    if (!gCanStop || !gCanCancel || !IsAirVoiceEnabled()) return NO;
    gOwner = conn;
    gKeyboard = [NSClassFromString(@"UIKeyboardImpl") activeInstance];
    gStarting = YES;
    gStopPending = NO;
    gDictationEpoch++;
    PlayDictationSound(0);
    NotifyDelegate1(conn, @selector(dictationConnectionSpeechRecordingWillBegin:));
    if (gOwner == conn) DispatchAFVoiceOp(conn, NO);
    return YES;
}

static void HandleAFStopSpeech(id conn) {
    if (gDictationState != AirVoiceTweakStateRecording) return;
    gDictationState = AirVoiceTweakStateProcessing;
    PlayDictationSound(1);
    NotifyDelegate1(conn, @selector(dictationConnectionSpeechRecordingDidEnd:));
    if (gOwner == conn) DispatchAFVoiceOp(conn, YES);
}

#pragma mark - Unified Table-Driven Safe Hook Installation (Strict Exact-Arity)

typedef struct {
    const char *selName;
    IMP hook;
    IMP *orig;
    uint8_t tag;
} AirVoiceHookSpec;

typedef struct {
    SEL sel;
    Class target;
    unsigned calls;
    IMP orig;
    uint8_t tag;
} AirVoiceDynSlot;

static AirVoiceDynSlot gDynSlots[48];
static size_t gDynSlotCount = 0;

__attribute__((noinline))
static AirVoiceDynSlot *FindDynSlot(SEL sel, uint8_t minTag, uint8_t maxTag) {
    for (size_t i = 0; i < gDynSlotCount; i++) {
        if (gDynSlots[i].sel == sel && gDynSlots[i].tag >= minTag && gDynSlots[i].tag <= maxTag) {
            return &gDynSlots[i];
        }
    }
    return NULL;
}

static void CountHook(id obj, SEL sel) {
    for (size_t i = 0; i < gDynSlotCount; ++i) {
        AirVoiceDynSlot *slot = &gDynSlots[i];
        if (slot->sel != sel || class_isMetaClass(slot->target) != class_isMetaClass(object_getClass(obj))) continue;
        unsigned n = __sync_add_and_fetch(&slot->calls, 1);
        // Rate limit high-frequency UIKit probes, retain exact counters.
        if (slot->tag >= 6 || !(n & (n - 1)))
            NSLog(@"[AVT] hit %s %s #%u", object_getClassName(obj), sel_getName(sel), n);
        return;
    }
}

static BOOL hook_Bool0(__unsafe_unretained id self, SEL _cmd) {
    CountHook(self, _cmd);
    uint8_t clsTag = class_isMetaClass(object_getClass(self)) ? 1 : 0;
    AirVoiceDynSlot *slot = FindDynSlot(_cmd, clsTag, clsTag ? 1 : 2);
    if (IsAirVoiceEnabled()) return (slot && slot->tag == 2) ? NO : YES;
    return (slot && slot->orig) ? ((BOOL (*)(id, SEL))slot->orig)(self, _cmd) : NO;
}

static BOOL hook_Bool1(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id arg) {
    CountHook(self, _cmd);
    if (IsAirVoiceEnabled()) return YES;
    AirVoiceDynSlot *slot = FindDynSlot(_cmd, 1, 1);
    return (slot && slot->orig) ? ((BOOL (*)(id, SEL, id))slot->orig)(self, _cmd, arg) : NO;
}

static float hook_AudioLevel0(__unsafe_unretained id self, SEL _cmd) {
    CountHook(self, _cmd);
    AirVoiceDynSlot *slot = FindDynSlot(_cmd, 3, 5);
    if (IsRecordingActive()) {
        return ReadLevel(slot ? slot->tag : 5);
    }
    return (slot && slot->orig) ? ((float (*)(id, SEL))slot->orig)(self, _cmd) : 0.0f;
}

static float hook_AudioLevel1(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id view) {
    CountHook(self, _cmd);
    if (IsRecordingActive()) return ReadLevel(5);
    AirVoiceDynSlot *slot = FindDynSlot(_cmd, 5, 5);
    return (slot && slot->orig) ? ((float (*)(id, SEL, id))slot->orig)(self, _cmd, view) : 0.0f;
}

static BOOL RouteControl(id conn, AirVoiceDynSlot *slot) {
    if (!slot) return NO;
    switch (AVRouteControl(slot->tag, conn == gOwner, gStarting,
                           gDictationState == AirVoiceTweakStateRecording)) {
        case AVForward: return NO;
        case AVDefer: gStopPending = YES; break;
        case AVStop: HandleAFStopSpeech(conn); break;
        case AVCancel: PlayDictationSound(2); CancelBackgroundRecordingOnly(); break;
        case AVIgnore: break;
    }
    return YES;
}

static void hook_AFVoid0(__unsafe_unretained id self, SEL _cmd) {
    CountHook(self, _cmd);
    AirVoiceDynSlot *slot = FindDynSlot(_cmd, 6, 8);
    if (!RouteControl(self, slot) && slot && slot->orig)
        ((void (*)(id, SEL))slot->orig)(self, _cmd);
}

static void hook_AFVoid1(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id arg) {
    CountHook(self, _cmd);
    AirVoiceDynSlot *slot = FindDynSlot(_cmd, 6, 7);
    if (!RouteControl(self, slot) && slot && slot->orig)
        ((void (*)(id, SEL, id))slot->orig)(self, _cmd, arg);
}

static void hook_AFStart2(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id a, __unsafe_unretained id b) {
    CountHook(self, _cmd);
    if (!HandleAFStartSpeech(self)) {
        AirVoiceDynSlot *slot = FindDynSlot(_cmd, 9, 9);
        if (slot && slot->orig) ((void (*)(id, SEL, id, id))slot->orig)(self, _cmd, a, b);
        return;
    }
}

static void hook_AFStart3(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id a, __unsafe_unretained id b, __unsafe_unretained id c) {
    CountHook(self, _cmd);
    if (!HandleAFStartSpeech(self)) {
        AirVoiceDynSlot *slot = FindDynSlot(_cmd, 9, 9);
        if (slot && slot->orig) ((void (*)(id, SEL, id, id, id))slot->orig)(self, _cmd, a, b, c);
        return;
    }
}

static void InstallAssistantServicesHooks(void);

static void hook_DictEntryVoid(__unsafe_unretained id self, SEL _cmd) {
    CountHook(self, _cmd);
    InstallAssistantServicesHooks();
    AirVoiceDynSlot *slot = FindDynSlot(_cmd, 10, 10);
    if (slot && slot->orig) ((void (*)(id, SEL))slot->orig)(self, _cmd);
}

static void hook_DictEntry1(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id arg) {
    CountHook(self, _cmd);
    InstallAssistantServicesHooks();
    AirVoiceDynSlot *slot = FindDynSlot(_cmd, 10, 10);
    if (slot && slot->orig) ((void (*)(id, SEL, id))slot->orig)(self, _cmd, arg);
}

static void hook_SBLaunch1(__unsafe_unretained id self, SEL _cmd, int loc) {
    CountHook(self, _cmd);
    if (IsTargetIcon(self)) { ToggleInPlace(); return; }
    AirVoiceDynSlot *slot = FindDynSlot(_cmd, 11, 11);
    if (slot && slot->orig) ((void (*)(id, SEL, int))slot->orig)(self, _cmd, loc);
}

static void hook_SBLaunch2(__unsafe_unretained id self, SEL _cmd, int loc, __unsafe_unretained id ctx) {
    CountHook(self, _cmd);
    if (IsTargetIcon(self)) { ToggleInPlace(); return; }
    AirVoiceDynSlot *slot = FindDynSlot(_cmd, 11, 11);
    if (slot && slot->orig) ((void (*)(id, SEL, int, id))slot->orig)(self, _cmd, loc, ctx);
}

__attribute__((noinline))
static void ApplyHooks(Class cls, const AirVoiceHookSpec *specs, size_t count) {
    for (size_t i = 0; i < count; i++) {
        const AirVoiceHookSpec *spec = &specs[i];
        SEL sel = sel_registerName(spec->selName);
        Class target = spec->tag == 1 ? object_getClass(cls) : cls;
        Method method = target ? class_getInstanceMethod(target, sel) : NULL;
        const char *types = method ? method_getTypeEncoding(method) : NULL;
        if (method && method_getImplementation(method) == spec->hook) continue;
        if (FindDynSlot(sel, spec->tag, spec->tag)) continue;
        BOOL valid = method && types;
        if (valid && spec->tag >= 6 && spec->tag <= 10) {
            valid = types[0] == 'v';
            for (unsigned k = 2; k < method_getNumberOfArguments(method); ++k) {
                char type[8] = {0};
                method_getArgumentType(method, k, type, sizeof(type));
                if (type[0] != '@') valid = NO;
            }
        }
        if (valid && spec->tag >= 3 && spec->tag <= 5) valid = types[0] == 'f';
        if (!valid || gDynSlotCount >= sizeof(gDynSlots)/sizeof(*gDynSlots)) {
            NSLog(@"[AVT] skip %s %s %s", class_getName(cls), spec->selName, types ?: "missing");
            continue;
        }
        AirVoiceDynSlot *slot = &gDynSlots[gDynSlotCount];
        slot->target = target;
        slot->sel = sel;
        slot->tag = spec->tag;
        IMP *orig = spec->orig ?: &slot->orig;
        MSHookMessageEx(target, sel, spec->hook, orig);
        BOOL ok = *orig && class_getMethodImplementation(target, sel) == spec->hook;
        if (ok) {
            gDynSlotCount++;
            if (spec->tag == 7) gCanStop = YES;
            if (spec->tag == 8) gCanCancel = YES;
        }
        NSLog(@"[AVT] hook %s %s %s ok=%d", class_getName(cls), spec->selName, types, ok);
    }
}

static const AirVoiceHookSpec kAFPrefHooks[] = {
    { "dictationIsEnabled", (IMP)hook_Bool0, NULL, 0 }
};

static const AirVoiceHookSpec kAFConnHooks[] = {
    { "startDictationWithLanguageCode:options:", (IMP)hook_AFStart2, NULL, 9 },
    { "startDictationWithLanguageCode:options:speechOptions:", (IMP)hook_AFStart3, NULL, 9 },
    { "startDictationWithSpeechFileAtURL:options:forLanguage:", (IMP)hook_AFStart3, NULL, 9 },
    { "stopSpeech", (IMP)hook_AFVoid0, NULL, 7 },
    { "stopSpeechWithOptions:", (IMP)hook_AFVoid1, NULL, 7 },
    { "cancelSpeech", (IMP)hook_AFVoid0, NULL, 8 },
    { "dictationIsEnabled", (IMP)hook_Bool0, NULL, 1 },
    { "dictationIsSupportedForLanguageCode:", (IMP)hook_Bool1, NULL, 1 },
    { "averagePower", (IMP)hook_AudioLevel0, NULL, 3 },
    { "peakPower", (IMP)hook_AudioLevel0, NULL, 4 },
    { "preheat", (IMP)hook_AFVoid0, NULL, 6 },
    { "preheatWithRecordDeviceIdentifier:", (IMP)hook_AFVoid1, NULL, 6 }
};

__attribute__((noinline))
static void InstallAssistantServicesHooks(void) {
    static BOOL busy;
    if (busy || ![NSThread isMainThread]) return;
    busy = YES;
    Class cls = NSClassFromString(@"AFDictationConnection");
    if (!cls) {
        static void *framework;
        if (!framework) framework = dlopen("/System/Library/PrivateFrameworks/AssistantServices.framework/AssistantServices", RTLD_LAZY);
        if (!framework) NSLog(@"[AVT] dlopen %s", dlerror());
        cls = NSClassFromString(@"AFDictationConnection");
    }
    ApplyHooks(NSClassFromString(@"AFPreferences"), kAFPrefHooks, 1);
    ApplyHooks(cls, kAFConnHooks, sizeof(kAFConnHooks) / sizeof(*kAFConnHooks));
    busy = NO;
}

#pragma mark - UIDictationController & UIKeyboardImpl Hooks (Pass-through UI)

static BOOL hook_UIDictationController_supportsInputMode_error(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id mode, NSError * __autoreleasing *err) {
    CountHook(self, _cmd);
    if (IsAirVoiceEnabled()) { if (err) *err = nil; return YES; }
    return orig_UIDictationController_supportsInputMode_error ? orig_UIDictationController_supportsInputMode_error(self, _cmd, mode, err) : NO;
}
static id hook_UIDictationController_dictationConnection(__unsafe_unretained id self, SEL _cmd) {
    CountHook(self, _cmd);
    InstallAssistantServicesHooks();
    id conn = orig_UIDictationController_dictationConnection(self, _cmd);
    static Class last;
    Class cls = object_getClass(conn);
    if (cls && cls != last) {
        last = cls;
        unsigned count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        for (unsigned i = 0; i < count; ++i)
            NSLog(@"[AVT] runtime %s %s %s", class_getName(cls),
                sel_getName(method_getName(methods[i])), method_getTypeEncoding(methods[i]));
        free(methods);
        InstallAssistantServicesHooks();
    }
    return conn;
}
static void hook_UIKeyboardImpl_dismissKeyboard(__unsafe_unretained id self, SEL _cmd) {
    CountHook(self, _cmd);
    // UIKit dismisses its keyboard during dictation transitions. Only cancel on explicit cancel, disable or resign.
    if (orig_UIKeyboardImpl_dismissKeyboard) orig_UIKeyboardImpl_dismissKeyboard(self, _cmd);
}

static const AirVoiceHookSpec kDictHooks[] = {
    { "isEnabled", (IMP)hook_Bool0, NULL, 1 },
    { "dictationIsFunctional", (IMP)hook_Bool0, NULL, 1 },
    { "fetchCurrentInputModeSupportsDictation", (IMP)hook_Bool0, NULL, 1 },
    { "dictationEnabled", (IMP)hook_Bool0, NULL, 0 },
    { "disabledDueToTelephonyActivity", (IMP)hook_Bool0, NULL, 2 },
    { "audioLevelForFlamesView", (IMP)hook_AudioLevel0, NULL, 5 },
    { "audioLevelForFlamesView:", (IMP)hook_AudioLevel1, NULL, 5 },
    { "startDictation", (IMP)hook_DictEntryVoid, NULL, 10 },
    { "switchToDictationInputMode", (IMP)hook_DictEntryVoid, NULL, 10 },
    { "switchToDictationInputModeWithTouch:", (IMP)hook_DictEntry1, NULL, 10 },
    { "supportsInputMode:error:", (IMP)hook_UIDictationController_supportsInputMode_error, (IMP *)&orig_UIDictationController_supportsInputMode_error, 0 },
    { "dictationConnection", (IMP)hook_UIDictationController_dictationConnection, (IMP *)&orig_UIDictationController_dictationConnection, 0 }
};

static const AirVoiceHookSpec kKbdHooks[] = {
    { "shouldShowDictationKey", (IMP)hook_Bool0, NULL, 0 },
    { "dismissKeyboard", (IMP)hook_UIKeyboardImpl_dismissKeyboard, (IMP *)&orig_UIKeyboardImpl_dismissKeyboard, 0 }
};

static const AirVoiceHookSpec kAppIconHooks[] = {
    { "launchFromLocation:", (IMP)hook_SBLaunch1, NULL, 11 },
    { "launchFromLocation:context:", (IMP)hook_SBLaunch2, NULL, 11 },
    { "generateIconImage:", (IMP)hook_SBApplicationIcon_generateIconImage, (IMP *)&orig_SBApplicationIcon_generateIconImage, 0 }
};

static const AirVoiceHookSpec kIconCtrlHooks[] = {
    { "iconTapped:", (IMP)hook_SBIconController_iconTapped, (IMP *)&orig_SBIconController_iconTapped, 0 }
};

static void OnAppResignActiveCF(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *obj, CFDictionaryRef info) {
    (void)center; (void)observer; (void)name; (void)obj; (void)info;
    CancelBackgroundRecordingOnly();
}

__attribute__((constructor))
static void AirVoiceTweakInit(void) {
    @autoreleasepool {
        NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
        BOOL isSpringBoard = [bundleId isEqualToString:@"com.apple.springboard"];

        notify_register_check("com.local.airvoice7.level", &gLevelToken);
        notify_register_check(APP_NOTIFY_TOGGLE, &gToggleToken);
        notify_register_check(APP_NOTIFY_STATE, &gStateSyncToken);

        if (isSpringBoard) {
            if (notify_register_check(APP_NOTIFY_TWEAK, &gTweakActiveToken) == NOTIFY_STATUS_OK) {
                notify_set_state(gTweakActiveToken, 1);
                notify_post(APP_NOTIFY_TWEAK);
            }
            uint64_t initial = ReadDiskState() ? 1 : 0;
            SyncNotifyStates(initial);

            notify_register_dispatch(APP_NOTIFY_STATE, &gStateWatchToken, dispatch_get_main_queue(), ^(int token) {
                (void)token;
                RefreshSpringBoardIcon();
            });
            notify_register_dispatch(AIRVOICE_LOCKSTATE_NOTIFY, &gLockWatchToken, AirVoiceNetQueue(), ^(int token) {
                uint64_t locked = 0;
                if (notify_get_state(token, &locked) == NOTIFY_STATUS_OK && locked != 0) {
                    SendLoopbackPost("/cancel", 600, NO, nil);
                }
            });

            ApplyHooks(NSClassFromString(@"SBApplicationIcon"), kAppIconHooks, sizeof(kAppIconHooks) / sizeof(kAppIconHooks[0]));
            ApplyHooks(NSClassFromString(@"SBIconController"), kIconCtrlHooks, 1);
        } else if (![bundleId isEqualToString:@APP_BUNDLE_ID]) {
            notify_register_dispatch(APP_NOTIFY_STATE, &gStateWatchToken, dispatch_get_main_queue(), ^(int token) {
                (void)token;
                if (!IsAirVoiceEnabled()) CancelBackgroundRecordingOnly();
            });
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetLocalCenter(), NULL, OnAppResignActiveCF,
                (__bridge CFStringRef)UIApplicationWillResignActiveNotification, NULL,
                CFNotificationSuspensionBehaviorDeliverImmediately);
        }

        if (![bundleId isEqualToString:@APP_BUNDLE_ID]) {
            ApplyHooks(NSClassFromString(@"UIDictationController"), kDictHooks, sizeof(kDictHooks) / sizeof(kDictHooks[0]));
            ApplyHooks(NSClassFromString(@"UIKeyboardImpl"), kKbdHooks, sizeof(kKbdHooks) / sizeof(kKbdHooks[0]));
        }
    }
}
