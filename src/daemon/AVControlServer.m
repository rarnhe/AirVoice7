#import <Foundation/Foundation.h>
#include <notify.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <sys/select.h>
#include <sys/time.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <signal.h>
#include <string.h>
#include <stdlib.h>
#import "AVConstants.h"
#import "AVService.h"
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

// Only bodyless commands are supported. Limit both header size and read time.
static NSString *ReadCommand(int fd) {
    char buf[4096];
    size_t used = 0;
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + 2;
    while (used < sizeof(buf)-1 && CFAbsoluteTimeGetCurrent() < deadline) {
        ssize_t n = recv(fd, buf+used, sizeof(buf)-1-used, 0);
        if (n <= 0) return nil;
        used += n;
        buf[used] = 0;
        if (!strstr(buf, "\r\n\r\n")) continue;
        *strstr(buf, "\r\n") = 0;
        if (!strcmp(buf,"GET /health HTTP/1.1") || !strcmp(buf,"GET /api/health HTTP/1.1")) return @"health";
        if (!strcmp(buf,"POST /start HTTP/1.1")) return @"start";
        if (!strcmp(buf,"POST /stop HTTP/1.1")) return @"stop";
        if (!strcmp(buf,"POST /cancel HTTP/1.1")) return @"cancel";
        return nil;
    }
    return nil;
}

BOOL StartControl(AVDictationSession *session, dispatch_queue_t control) {
    int server = socket(AF_INET, SOCK_STREAM, 0);
    if (server < 0) return NO;
    int yes = 1;
    setsockopt(server, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(APP_DEFAULT_PORT);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(server, (struct sockaddr *)&addr, sizeof(addr)) || listen(server, 8) ||
        fcntl(server, F_SETFL, O_NONBLOCK) < 0) {
        close(server);
        return NO;
    }
    dispatch_queue_t io = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
    static dispatch_source_t listener;
    listener = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, server, 0, io);
    if (!listener) { close(server); return NO; }
    dispatch_semaphore_t slots = dispatch_semaphore_create(12);
    dispatch_source_set_event_handler(listener, ^{
        int fd = accept(server, NULL, NULL);
        if (fd < 0) return;
        if (dispatch_semaphore_wait(slots, DISPATCH_TIME_NOW)) { close(fd); return; }
        dispatch_async(io, ^{
            fcntl(fd, F_SETFL, 0);
            struct timeval tv = {2,0};
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
            NSString *command = ReadCommand(fd);
            if (!command) {
                WriteHttpJsonAndClose(fd, 400, @"{\"status\":\"error\"}");
                dispatch_semaphore_signal(slots);
                return;
            }
            dispatch_async(control, ^{
                [session command:command reply:^(NSDictionary *result) {
                    dispatch_async(io, ^{
                        NSData *json = [NSJSONSerialization dataWithJSONObject:result options:0 error:NULL];
                        NSString *body = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
                        WriteHttpJsonAndClose(fd, [result[@"status"] isEqual:@"error"] ? 400 : 200, body);
                        dispatch_semaphore_signal(slots);
                    });
                }];
            });
        });
    });
    dispatch_resume(listener);
    return YES;
}
