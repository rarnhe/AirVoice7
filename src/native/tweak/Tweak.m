#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#include <AudioToolbox/AudioToolbox.h>
#include <substrate.h>
#include <notify.h>
#include <spawn.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#import "AppGeneratedConfig.h"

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
static int gToggleWatchToken = NOTIFY_TOKEN_INVALID;
static int gStateWatchToken = NOTIFY_TOKEN_INVALID;
static int gLockWatchToken = NOTIFY_TOKEN_INVALID;

static BOOL gIsSpringBoard = NO;
static CFAbsoluteTime gLastToggleAt = 0;

static AirVoiceTweakState gDictationState = AirVoiceTweakStateIdle;
static BOOL gDismissingNativeUI = NO;
static CFAbsoluteTime gLastMicActionAt = 0;
static uint64_t gDictationEpoch = 0;
static uint64_t gIpcSeq = 0;
static dispatch_queue_t gNetQueue = nil;

// SpringBoard original IMPs
static UIImage *(*orig_SBApplicationIcon_generateIconImage)(id, SEL, int) = NULL;
static void (*orig_SBApplicationIcon_launchFromLocation)(id, SEL, int) = NULL;
static void (*orig_SBApplicationIcon_launchFromLocationContext)(id, SEL, int, id) = NULL;
static void (*orig_SBIconController_iconTapped)(id, SEL, id) = NULL;

// Dictation / Keyboard original IMPs
static BOOL (*orig_UIDictationController_cls_isEnabled)(id, SEL) = NULL;
static BOOL (*orig_UIDictationController_cls_dictationIsFunctional)(id, SEL) = NULL;
static BOOL (*orig_UIDictationController_cls_fetchSupportsDictation)(id, SEL) = NULL;
static BOOL (*orig_UIDictationController_dictationEnabled)(id, SEL) = NULL;
static BOOL (*orig_UIDictationController_supportsInputMode_error)(id, SEL, id, NSError * __autoreleasing *) = NULL;
static BOOL (*orig_UIDictationController_disabledDueToTelephony)(id, SEL) = NULL;
static void (*orig_UIDictationController_startDictation)(id, SEL) = NULL;
static void (*orig_UIDictationController_startDictationForFileAtURL)(id, SEL, id) = NULL;
static void (*orig_UIDictationController_switchToDictationInputMode)(id, SEL) = NULL;
static void (*orig_UIDictationController_stopDictation)(id, SEL) = NULL;
static void (*orig_UIDictationController_cancelDictation)(id, SEL) = NULL;
static void (*orig_UIDictationController_startConnectionForReason)(id, SEL, NSInteger) = NULL;
static void (*orig_UIDictationController_startConnection)(id, SEL) = NULL;
static void (*orig_UIDictationController_startConnectionForFileURL_mode)(id, SEL, id, id) = NULL;
static void (*orig_UIDictationController_startConnectionForFileURL_mode_opts)(id, SEL, id, id, id) = NULL;
static float (*orig_UIDictationController_audioLevelForFlamesView_arg)(id, SEL, id) = NULL;
static float (*orig_UIDictationController_audioLevelForFlamesView)(id, SEL) = NULL;
static BOOL (*orig_UIKeyboardImpl_shouldShowDictationKey)(id, SEL) = NULL;
static void (*orig_UIKeyboardImpl_dismissKeyboard)(id, SEL) = NULL;

@interface NSObject (AirVoicePrivateUIKitAndSB)
+ (instancetype)sharedInstance;
+ (instancetype)activeInstance;
- (id)model;
- (BOOL)isEditing;
- (id)icon;
- (void)setHighlighted:(BOOL)highlighted;
- (id)expectedIconForDisplayIdentifier:(NSString *)identifier;
- (id)applicationIconForDisplayIdentifier:(NSString *)identifier;
- (NSString *)applicationBundleID;
- (NSString *)leafIdentifier;
- (NSString *)displayIdentifier;
- (void)reloadIconImage;
- (void)reloadIconImagePurgingImageCache:(BOOL)purge;
- (void)insertText:(NSString *)text;
- (void)show;
- (void)setState:(int)state;
- (void)returnToKeyboard;
- (void)finishReturnToKeyboard;
@end

typedef struct {
    const char *selName;
    IMP hook;
    IMP *orig;
    BOOL isClass;
} AirVoiceHookSpec;

#pragma mark - Helpers & State Sync

static dispatch_queue_t AirVoiceNetQueue(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gNetQueue = dispatch_queue_create("com.local.airvoice7.tweak.net", DISPATCH_QUEUE_SERIAL);
    });
    return gNetQueue;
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
    return gIsSpringBoard ? ReadDiskState() : NO;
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
static BOOL ParseResponseObj(id obj, NSString **outText, NSString **outError) {
    if (![obj isKindOfClass:[NSDictionary class]]) {
        if (outError) *outError = @"bad_json";
        return NO;
    }
    NSDictionary *d = (NSDictionary *)obj;
    if ([d[@"status"] isEqual:@"error"]) {
        if (outError && [d[@"error"] isKindOfClass:[NSString class]]) *outError = d[@"error"];
        return NO;
    }
    if (outText && [d[@"text"] isKindOfClass:[NSString class]]) *outText = d[@"text"];
    return YES;
}

__attribute__((noinline))
static BOOL SendPlistFallbackCommand(const char *cmd, int timeoutMs, NSString **outText, NSString **outError) {
    uint64_t seq = ++gIpcSeq;
    char xml[256];
    int xmlLen = snprintf(xml, sizeof(xml),
        "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict>"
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

    for (int i = 0; i < (timeoutMs > 0 ? timeoutMs : 3000) / 40; i++) {
        NSDictionary *reply = [NSDictionary dictionaryWithContentsOfFile:@AIRVOICE_IPC_REPLY_PLIST];
        if (reply && [reply[@"seq"] unsignedLongLongValue] == seq) {
            return ParseResponseObj(reply, outText, outError);
        }
        usleep(40000);
    }
    if (outError) *outError = @"ipc_timeout";
    return NO;
}

__attribute__((noinline))
static BOOL SendLoopbackPost(const char *path, int timeoutMs, BOOL allowFallback, NSString **outText, NSString **outError) {
    int connErr = 0;
    int fd = ConnectLoopback(timeoutMs, &connErr);
    if (fd < 0) {
        if (allowFallback && (connErr == EACCES || connErr == EPERM)) {
            if (SendPlistFallbackCommand(path + 1, timeoutMs, outText, outError)) return YES;
            if (outError && *outError) return NO;
        }
        if (outError) *outError = (connErr == ECONNREFUSED ? @"daemon_down" : @"connect_err");
        return NO;
    }

    char req[128];
    int reqLen = snprintf(req, sizeof(req), "POST %s HTTP/1.1\r\nHost: 127.0.0.1:18080\r\nConnection: close\r\nContent-Length: 0\r\n\r\n", path);
    if (send(fd, req, (size_t)reqLen, 0) < reqLen) {
        close(fd);
        if (outError) *outError = @"send_err";
        return NO;
    }

    char buf[8192];
    size_t len = 0;
    ssize_t n;
    while (len < sizeof(buf) - 1 && (n = recv(fd, buf + len, sizeof(buf) - 1 - len, 0)) > 0) {
        len += (size_t)n;
    }
    int recvErr = (n < 0) ? errno : 0;
    close(fd);

    if (len == 0) {
        if (outError) *outError = (recvErr == EAGAIN || recvErr == EWOULDBLOCK) ? @"timeout_15s" : @"empty_resp";
        return NO;
    }
    buf[len] = '\0';

    char *sep = strstr(buf, "\r\n\r\n");
    if (!sep) {
        if (outError) *outError = @"bad_http";
        return NO;
    }
    char *body = sep + 4;
    id obj = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytesNoCopy:body length:len - (size_t)(body - buf) freeWhenDone:NO]
                                             options:0
                                               error:nil];
    return ParseResponseObj(obj, outText, outError);
}

#pragma mark - SpringBoard Headless Dual-State Icon & Lockscreen

static BOOL IsTargetIcon(id icon) {
    NSString *bid = nil;
    if ([icon respondsToSelector:@selector(applicationBundleID)]) bid = [icon applicationBundleID];
    else if ([icon respondsToSelector:@selector(leafIdentifier)]) bid = [icon leafIdentifier];
    else if ([icon respondsToSelector:@selector(displayIdentifier)]) bid = [icon displayIdentifier];
    return [bid isEqualToString:@APP_BUNDLE_ID];
}

static void RefreshSpringBoardIcon(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        id ctrl = [NSClassFromString(@"SBIconController") sharedInstance];
        id model = [ctrl respondsToSelector:@selector(model)] ? [ctrl model] : nil;
        id icon = [model respondsToSelector:@selector(expectedIconForDisplayIdentifier:)]
            ? [model expectedIconForDisplayIdentifier:@APP_BUNDLE_ID]
            : ([model respondsToSelector:@selector(applicationIconForDisplayIdentifier:)]
               ? [model applicationIconForDisplayIdentifier:@APP_BUNDLE_ID]
               : nil);
        if ([icon respondsToSelector:@selector(reloadIconImagePurgingImageCache:)]) {
            [icon reloadIconImagePurgingImageCache:YES];
        } else if ([icon respondsToSelector:@selector(reloadIconImage)]) {
            [icon reloadIconImage];
        }
    });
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
            SendLoopbackPost("/cancel", 600, NO, nil, nil);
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

static UIImage *hook_SBApplicationIcon_generateIconImage(id self, SEL _cmd, int format) {
    UIImage *origImg = orig_SBApplicationIcon_generateIconImage(self, _cmd, format);
    if (origImg && IsTargetIcon(self) && IsAirVoiceEnabled()) {
        NSString *name = ([UIScreen mainScreen].scale >= 2.0) ? @"Icon-On-76@2x.png" : @"Icon-On-76.png";
        UIImage *onImg = [UIImage imageWithContentsOfFile:[@APP_BUNDLE_PATH stringByAppendingPathComponent:name]];
        if (onImg) {
            CGSize sz = origImg.size;
            CGRect rect = CGRectMake(0, 0, sz.width, sz.height);
            UIGraphicsBeginImageContextWithOptions(sz, NO, origImg.scale);
            [origImg drawInRect:rect];
            [onImg drawInRect:rect blendMode:kCGBlendModeSourceIn alpha:1.0];
            UIImage *masked = UIGraphicsGetImageFromCurrentImageContext();
            UIGraphicsEndImageContext();
            if (masked) return masked;
        }
    }
    return origImg;
}

static void hook_SBApplicationIcon_launchFromLocation(id self, SEL _cmd, int location) {
    if (IsTargetIcon(self)) { ToggleInPlace(); return; }
    orig_SBApplicationIcon_launchFromLocation(self, _cmd, location);
}

static void hook_SBApplicationIcon_launchFromLocationContext(id self, SEL _cmd, int location, id context) {
    if (IsTargetIcon(self)) { ToggleInPlace(); return; }
    orig_SBApplicationIcon_launchFromLocationContext(self, _cmd, location, context);
}

static void hook_SBIconController_iconTapped(id self, SEL _cmd, id iconView) {
    BOOL editing = [self respondsToSelector:@selector(isEditing)] ? [self isEditing] : NO;
    id icon = [iconView respondsToSelector:@selector(icon)] ? [iconView icon] : nil;
    if (!editing && IsTargetIcon(icon)) {
        if ([iconView respondsToSelector:@selector(setHighlighted:)]) [iconView setHighlighted:NO];
        ToggleInPlace();
        return;
    }
    orig_SBIconController_iconTapped(self, _cmd, iconView);
}

#pragma mark - Native iOS 7 UIDictationView Driver & Safe Insertion

__attribute__((noinline))
static id ActiveDictationView(void) {
    Class cls = NSClassFromString(@"UIDictationView");
    if (!cls) return nil;
    id view = [cls respondsToSelector:@selector(activeInstance)] ? [cls activeInstance] : nil;
    if (!view && [cls respondsToSelector:@selector(sharedInstance)]) view = [cls sharedInstance];
    return view;
}

__attribute__((noinline))
static void SetNativeDictationViewState(int state, BOOL showIfNeeded) {
    id dictView = ActiveDictationView();
    if (!dictView) return;
    if (showIfNeeded && [dictView respondsToSelector:@selector(show)]) {
        [dictView show];
    }
    if ([dictView respondsToSelector:@selector(setState:)]) {
        [dictView setState:state];
    }
}

__attribute__((noinline))
static void DismissNativeDictationUI(void) {
    if (gDismissingNativeUI) return;
    gDismissingNativeUI = YES;

    id dictView = ActiveDictationView();
    if (dictView) {
        if ([dictView respondsToSelector:@selector(setState:)]) [dictView setState:0];
        if ([dictView respondsToSelector:@selector(returnToKeyboard)]) {
            [dictView returnToKeyboard];
        } else if ([dictView respondsToSelector:@selector(finishReturnToKeyboard)]) {
            [dictView finishReturnToKeyboard];
        }
    }

    if (orig_UIDictationController_cancelDictation) {
        Class dictCls = NSClassFromString(@"UIDictationController");
        id ctrl = (dictCls && [dictCls respondsToSelector:@selector(sharedInstance)]) ? [dictCls sharedInstance] : nil;
        if (ctrl) orig_UIDictationController_cancelDictation(ctrl, @selector(cancelDictation));
    }

    gDismissingNativeUI = NO;
}

#pragma mark - Dictation State Machine

__attribute__((noinline))
static void HandleCancelDictation(void) {
    if (gDictationState == AirVoiceTweakStateIdle) return;
    gDictationEpoch++;
    gDictationState = AirVoiceTweakStateIdle;
    DismissNativeDictationUI();
    dispatch_async(AirVoiceNetQueue(), ^{
        SendLoopbackPost("/cancel", 2000, YES, nil, nil);
    });
}

__attribute__((noinline))
static void DispatchVoiceOp(const char *path, int timeoutMs, BOOL isStop) {
    uint64_t myEpoch = ++gDictationEpoch;
    dispatch_async(AirVoiceNetQueue(), ^{
        NSString *text = nil;
        NSString *err = nil;
        BOOL ok = SendLoopbackPost(path, timeoutMs, YES, &text, &err);
        if (ok && !isStop) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (myEpoch != gDictationEpoch) return;
            gDictationState = AirVoiceTweakStateIdle;
            DismissNativeDictationUI();
            if (ok) {
                if (text.length > 0) {
                    id kbd = [NSClassFromString(@"UIKeyboardImpl") activeInstance];
                    if ([kbd respondsToSelector:@selector(insertText:)]) [kbd insertText:text];
                }
            } else {
                NSLog(@"[AirVoiceTweak] %s err=%@", path, err ?: @"unknown");
            }
        });
    });
}

__attribute__((noinline))
static void HandleStopDictation(void) {
    if (gDictationState != AirVoiceTweakStateRecording) return;
    gDictationState = AirVoiceTweakStateProcessing;
    SetNativeDictationViewState(3, NO); // Native thinking/recognizing animation
    DispatchVoiceOp("/stop", 15000, YES);
}

__attribute__((noinline))
static void HandleStartOrToggleDictation(void) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - gLastMicActionAt < 0.30) return; // 300ms Debounce
    gLastMicActionAt = now;

    if (gDictationState == AirVoiceTweakStateRecording) {
        HandleStopDictation();
        return;
    }
    if (gDictationState == AirVoiceTweakStateProcessing) return;

    gDictationState = AirVoiceTweakStateRecording;
    SetNativeDictationViewState(2, YES); // Native listening waveform animation
    DispatchVoiceOp("/start", 3000, NO);
}

#pragma mark - UIDictationController & UIKeyboardImpl Hooks

static BOOL hook_UIDictationController_cls_isEnabled(id self, SEL _cmd) {
    return IsAirVoiceEnabled() ? YES : (orig_UIDictationController_cls_isEnabled ? orig_UIDictationController_cls_isEnabled(self, _cmd) : NO);
}
static BOOL hook_UIDictationController_cls_dictationIsFunctional(id self, SEL _cmd) {
    return IsAirVoiceEnabled() ? YES : (orig_UIDictationController_cls_dictationIsFunctional ? orig_UIDictationController_cls_dictationIsFunctional(self, _cmd) : NO);
}
static BOOL hook_UIDictationController_cls_fetchSupportsDictation(id self, SEL _cmd) {
    return IsAirVoiceEnabled() ? YES : (orig_UIDictationController_cls_fetchSupportsDictation ? orig_UIDictationController_cls_fetchSupportsDictation(self, _cmd) : NO);
}
static BOOL hook_UIDictationController_dictationEnabled(id self, SEL _cmd) {
    return IsAirVoiceEnabled() ? YES : (orig_UIDictationController_dictationEnabled ? orig_UIDictationController_dictationEnabled(self, _cmd) : NO);
}
static BOOL hook_UIDictationController_supportsInputMode_error(id self, SEL _cmd, id mode, NSError * __autoreleasing *err) {
    if (IsAirVoiceEnabled()) { if (err) *err = nil; return YES; }
    return orig_UIDictationController_supportsInputMode_error ? orig_UIDictationController_supportsInputMode_error(self, _cmd, mode, err) : NO;
}
static BOOL hook_UIDictationController_disabledDueToTelephony(id self, SEL _cmd) {
    return IsAirVoiceEnabled() ? NO : (orig_UIDictationController_disabledDueToTelephony ? orig_UIDictationController_disabledDueToTelephony(self, _cmd) : NO);
}
static BOOL hook_UIKeyboardImpl_shouldShowDictationKey(id self, SEL _cmd) {
    return IsAirVoiceEnabled() ? YES : (orig_UIKeyboardImpl_shouldShowDictationKey ? orig_UIKeyboardImpl_shouldShowDictationKey(self, _cmd) : NO);
}

static void hook_UIDictationController_startDictation(id self, SEL _cmd) {
    if (!IsAirVoiceEnabled()) {
        if (gDictationState != AirVoiceTweakStateIdle) HandleCancelDictation();
        if (orig_UIDictationController_startDictation) orig_UIDictationController_startDictation(self, _cmd);
        return;
    }
    HandleStartOrToggleDictation();
}
static void hook_UIDictationController_startDictationForFileAtURL(id self, SEL _cmd, id url) {
    if (!IsAirVoiceEnabled()) {
        if (orig_UIDictationController_startDictationForFileAtURL) orig_UIDictationController_startDictationForFileAtURL(self, _cmd, url);
        return;
    }
    HandleStartOrToggleDictation();
}
static void hook_UIDictationController_switchToDictationInputMode(id self, SEL _cmd) {
    if (!IsAirVoiceEnabled()) {
        if (orig_UIDictationController_switchToDictationInputMode) orig_UIDictationController_switchToDictationInputMode(self, _cmd);
        return;
    }
    if (gDictationState == AirVoiceTweakStateIdle) {
        HandleStartOrToggleDictation();
        if (orig_UIDictationController_switchToDictationInputMode) orig_UIDictationController_switchToDictationInputMode(self, _cmd);
        SetNativeDictationViewState(2, YES);
    } else {
        HandleStartOrToggleDictation();
    }
}
static void hook_UIDictationController_stopDictation(id self, SEL _cmd) {
    if (!IsAirVoiceEnabled() && gDictationState == AirVoiceTweakStateIdle) {
        if (orig_UIDictationController_stopDictation) orig_UIDictationController_stopDictation(self, _cmd);
        return;
    }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - gLastMicActionAt < 0.30) return;
    gLastMicActionAt = now;
    HandleStopDictation();
}
static void hook_UIDictationController_cancelDictation(id self, SEL _cmd) {
    if (gDismissingNativeUI || (!IsAirVoiceEnabled() && gDictationState == AirVoiceTweakStateIdle)) {
        if (orig_UIDictationController_cancelDictation) orig_UIDictationController_cancelDictation(self, _cmd);
        return;
    }
    HandleCancelDictation();
}
static void hook_UIDictationController_startConnectionForReason(id self, SEL _cmd, NSInteger reason) {
    if (IsAirVoiceEnabled()) return;
    if (orig_UIDictationController_startConnectionForReason) orig_UIDictationController_startConnectionForReason(self, _cmd, reason);
}
static void hook_UIDictationController_startConnection(id self, SEL _cmd) {
    if (IsAirVoiceEnabled()) return;
    if (orig_UIDictationController_startConnection) orig_UIDictationController_startConnection(self, _cmd);
}
static void hook_UIDictationController_startConnectionForFileURL_mode(id self, SEL _cmd, id url, id mode) {
    if (IsAirVoiceEnabled()) return;
    if (orig_UIDictationController_startConnectionForFileURL_mode) orig_UIDictationController_startConnectionForFileURL_mode(self, _cmd, url, mode);
}
static void hook_UIDictationController_startConnectionForFileURL_mode_opts(id self, SEL _cmd, id url, id mode, id opts) {
    if (IsAirVoiceEnabled()) return;
    if (orig_UIDictationController_startConnectionForFileURL_mode_opts) orig_UIDictationController_startConnectionForFileURL_mode_opts(self, _cmd, url, mode, opts);
}
__attribute__((noinline))
static float DynamicAudioLevel(void) {
    double t = CFAbsoluteTimeGetCurrent() * 2.5;
    double f = t - (double)(long)t;
    double tri = (f < 0.5) ? (f * 2.0) : (2.0 - f * 2.0);
    return 0.22f + 0.35f * (float)tri;
}
static float hook_UIDictationController_audioLevelForFlamesView_arg(id self, SEL _cmd, id view) {
    if (IsAirVoiceEnabled() && gDictationState == AirVoiceTweakStateRecording) return DynamicAudioLevel();
    return orig_UIDictationController_audioLevelForFlamesView_arg ? orig_UIDictationController_audioLevelForFlamesView_arg(self, _cmd, view) : 0.0f;
}
static float hook_UIDictationController_audioLevelForFlamesView(id self, SEL _cmd) {
    if (IsAirVoiceEnabled() && gDictationState == AirVoiceTweakStateRecording) return DynamicAudioLevel();
    return orig_UIDictationController_audioLevelForFlamesView ? orig_UIDictationController_audioLevelForFlamesView(self, _cmd) : 0.0f;
}
static void hook_UIKeyboardImpl_dismissKeyboard(id self, SEL _cmd) {
    if (gDictationState != AirVoiceTweakStateIdle) HandleCancelDictation();
    if (orig_UIKeyboardImpl_dismissKeyboard) orig_UIKeyboardImpl_dismissKeyboard(self, _cmd);
}

#pragma mark - Table-Driven Safe Hook Installation

static const AirVoiceHookSpec kDictHooks[] = {
    { "isEnabled", (IMP)hook_UIDictationController_cls_isEnabled, (IMP *)&orig_UIDictationController_cls_isEnabled, YES },
    { "dictationIsFunctional", (IMP)hook_UIDictationController_cls_dictationIsFunctional, (IMP *)&orig_UIDictationController_cls_dictationIsFunctional, YES },
    { "fetchCurrentInputModeSupportsDictation", (IMP)hook_UIDictationController_cls_fetchSupportsDictation, (IMP *)&orig_UIDictationController_cls_fetchSupportsDictation, YES },
    { "dictationEnabled", (IMP)hook_UIDictationController_dictationEnabled, (IMP *)&orig_UIDictationController_dictationEnabled, NO },
    { "supportsInputMode:error:", (IMP)hook_UIDictationController_supportsInputMode_error, (IMP *)&orig_UIDictationController_supportsInputMode_error, NO },
    { "disabledDueToTelephonyActivity", (IMP)hook_UIDictationController_disabledDueToTelephony, (IMP *)&orig_UIDictationController_disabledDueToTelephony, NO },
    { "startDictation", (IMP)hook_UIDictationController_startDictation, (IMP *)&orig_UIDictationController_startDictation, NO },
    { "startDictationForFileAtURL:", (IMP)hook_UIDictationController_startDictationForFileAtURL, (IMP *)&orig_UIDictationController_startDictationForFileAtURL, NO },
    { "switchToDictationInputMode", (IMP)hook_UIDictationController_switchToDictationInputMode, (IMP *)&orig_UIDictationController_switchToDictationInputMode, NO },
    { "stopDictation", (IMP)hook_UIDictationController_stopDictation, (IMP *)&orig_UIDictationController_stopDictation, NO },
    { "cancelDictation", (IMP)hook_UIDictationController_cancelDictation, (IMP *)&orig_UIDictationController_cancelDictation, NO },
    { "startConnectionForReason:", (IMP)hook_UIDictationController_startConnectionForReason, (IMP *)&orig_UIDictationController_startConnectionForReason, NO },
    { "startConnection", (IMP)hook_UIDictationController_startConnection, (IMP *)&orig_UIDictationController_startConnection, NO },
    { "startConnectionForFileAtURL:forInputModeIdentifier:", (IMP)hook_UIDictationController_startConnectionForFileURL_mode, (IMP *)&orig_UIDictationController_startConnectionForFileURL_mode, NO },
    { "startConnectionForFileAtURL:forInputModeIdentifier:additionalOptions:", (IMP)hook_UIDictationController_startConnectionForFileURL_mode_opts, (IMP *)&orig_UIDictationController_startConnectionForFileURL_mode_opts, NO },
    { "audioLevelForFlamesView:", (IMP)hook_UIDictationController_audioLevelForFlamesView_arg, (IMP *)&orig_UIDictationController_audioLevelForFlamesView_arg, NO },
    { "audioLevelForFlamesView", (IMP)hook_UIDictationController_audioLevelForFlamesView, (IMP *)&orig_UIDictationController_audioLevelForFlamesView, NO }
};

static const AirVoiceHookSpec kKbdHooks[] = {
    { "shouldShowDictationKey", (IMP)hook_UIKeyboardImpl_shouldShowDictationKey, (IMP *)&orig_UIKeyboardImpl_shouldShowDictationKey, NO },
    { "dismissKeyboard", (IMP)hook_UIKeyboardImpl_dismissKeyboard, (IMP *)&orig_UIKeyboardImpl_dismissKeyboard, NO }
};

static const AirVoiceHookSpec kAppIconHooks[] = {
    { "generateIconImage:", (IMP)hook_SBApplicationIcon_generateIconImage, (IMP *)&orig_SBApplicationIcon_generateIconImage, NO },
    { "launchFromLocation:", (IMP)hook_SBApplicationIcon_launchFromLocation, (IMP *)&orig_SBApplicationIcon_launchFromLocation, NO },
    { "launchFromLocation:context:", (IMP)hook_SBApplicationIcon_launchFromLocationContext, (IMP *)&orig_SBApplicationIcon_launchFromLocationContext, NO }
};

static const AirVoiceHookSpec kIconCtrlHooks[] = {
    { "iconTapped:", (IMP)hook_SBIconController_iconTapped, (IMP *)&orig_SBIconController_iconTapped, NO }
};

static void ApplyHookTable(Class cls, const AirVoiceHookSpec *specs, size_t count) {
    if (!cls) return;
    Class meta = object_getClass(cls);
    for (size_t i = 0; i < count; i++) {
        SEL sel = sel_registerName(specs[i].selName);
        if (specs[i].isClass) {
            if (meta && [cls respondsToSelector:sel]) MSHookMessageEx(meta, sel, specs[i].hook, specs[i].orig);
        } else if ([cls instancesRespondToSelector:sel]) {
            MSHookMessageEx(cls, sel, specs[i].hook, specs[i].orig);
        }
    }
}

static void OnAppResignActiveCF(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *obj, CFDictionaryRef info) {
    (void)center; (void)observer; (void)name; (void)obj; (void)info;
    HandleCancelDictation();
}

__attribute__((constructor))
static void AirVoiceTweakInit(void) {
    @autoreleasepool {
        NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
        gIsSpringBoard = [bundleId isEqualToString:@"com.apple.springboard"];

        notify_register_check(APP_NOTIFY_TOGGLE, &gToggleToken);
        notify_register_check(APP_NOTIFY_STATE, &gStateSyncToken);

        if (gIsSpringBoard) {
            if (notify_register_check(APP_NOTIFY_TWEAK, &gTweakActiveToken) == NOTIFY_STATUS_OK) {
                notify_set_state(gTweakActiveToken, 1);
                notify_post(APP_NOTIFY_TWEAK);
            }
            uint64_t initial = ReadDiskState() ? 1 : 0;
            SyncNotifyStates(initial);

            notify_handler_t refreshBlk = ^(int token) { (void)token; RefreshSpringBoardIcon(); };
            notify_register_dispatch(APP_NOTIFY_STATE, &gStateWatchToken, dispatch_get_main_queue(), refreshBlk);
            notify_register_dispatch(APP_NOTIFY_TOGGLE, &gToggleWatchToken, dispatch_get_main_queue(), refreshBlk);
            notify_register_dispatch(AIRVOICE_LOCKSTATE_NOTIFY, &gLockWatchToken, AirVoiceNetQueue(), ^(int token) {
                uint64_t locked = 0;
                if (notify_get_state(token, &locked) == NOTIFY_STATUS_OK && locked != 0) {
                    SendLoopbackPost("/cancel", 600, NO, nil, nil);
                }
            });

            ApplyHookTable(NSClassFromString(@"SBApplicationIcon"), kAppIconHooks, sizeof(kAppIconHooks) / sizeof(kAppIconHooks[0]));
            ApplyHookTable(NSClassFromString(@"SBIconController"), kIconCtrlHooks, 1);
        } else if (![bundleId isEqualToString:@APP_BUNDLE_ID]) {
            notify_register_dispatch(APP_NOTIFY_STATE, &gStateWatchToken, dispatch_get_main_queue(), ^(int token) {
                (void)token;
                if (!IsAirVoiceEnabled()) HandleCancelDictation();
            });
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetLocalCenter(), NULL, OnAppResignActiveCF,
                (__bridge CFStringRef)UIApplicationWillResignActiveNotification, NULL,
                CFNotificationSuspensionBehaviorDeliverImmediately);
        }

        if (![bundleId isEqualToString:@APP_BUNDLE_ID]) {
            ApplyHookTable(NSClassFromString(@"UIDictationController"), kDictHooks, sizeof(kDictHooks) / sizeof(kDictHooks[0]));
            ApplyHookTable(NSClassFromString(@"UIKeyboardImpl"), kKbdHooks, sizeof(kKbdHooks) / sizeof(kKbdHooks[0]));
        }
    }
}
