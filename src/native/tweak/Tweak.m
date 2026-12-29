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
static int gStateWatchToken = NOTIFY_TOKEN_INVALID;
static int gLockWatchToken = NOTIFY_TOKEN_INVALID;

static CFAbsoluteTime gLastToggleAt = 0;

static AirVoiceTweakState gDictationState = AirVoiceTweakStateIdle;
static CFAbsoluteTime gLastMicActionAt = 0;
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
static void PlayDictationSound(int idx) {
    static const char * const kCafs[3] = { "jbl_begin.caf", "jbl_confirm.caf", "jbl_cancel.caf" };
    static const SystemSoundID kFallbacks[3] = { 1110, 1111, 1112 };
    if (gDictSounds[idx] == 0) {
        char path[80];
        int n = snprintf(path, sizeof(path), "/System/Library/Audio/UISounds/%s", kCafs[idx]);
        if (n > 0 && n < (int)sizeof(path) && access(path, R_OK) == 0) {
            CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)n, false);
            if (url) {
                AudioServicesCreateSystemSoundID(url, &gDictSounds[idx]);
                CFRelease(url);
            }
        }
    }
    AudioServicesPlaySystemSound(gDictSounds[idx] != 0 ? gDictSounds[idx] : kFallbacks[idx]);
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
static float TriangleWave01(void) {
    double t = CFAbsoluteTimeGetCurrent() * 2.5;
    double f = t - (double)(long)t;
    return (float)((f < 0.5) ? (f * 2.0) : (2.0 - f * 2.0));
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

static UIImage *hook_SBApplicationIcon_generateIconImage(__unsafe_unretained id self, SEL _cmd, int format) {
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
    if (!delegate || ![delegate respondsToSelector:sel]) return;
    void (*fn)(id, SEL, id) = (void (*)(id, SEL, id))[delegate methodForSelector:sel];
    if (fn) fn(delegate, sel, conn);
}

__attribute__((noinline))
static void DismissDictationViewCleanly(id conn) {
    NotifyDelegate1(conn, @selector(dictationConnectionSpeechRecordingDidCancel:));
    Class dvCls = NSClassFromString(@"UIDictationView");
    if (!dvCls) return;
    id dictView = [dvCls respondsToSelector:@selector(activeInstance)] ? [dvCls activeInstance] : nil;
    if (!dictView && [dvCls respondsToSelector:@selector(sharedInstance)]) dictView = [dvCls sharedInstance];
    if ([dictView respondsToSelector:@selector(returnToKeyboard)]) {
        [dictView returnToKeyboard];
    } else if ([dictView respondsToSelector:@selector(finishReturnToKeyboard)]) {
        [dictView finishReturnToKeyboard];
    }
}

__attribute__((noinline))
static void CancelBackgroundRecordingOnly(void) {
    if (gDictationState == AirVoiceTweakStateIdle) return;
    gDictationEpoch++;
    gDictationState = AirVoiceTweakStateIdle;
    dispatch_async(AirVoiceNetQueue(), ^{
        SendLoopbackPost("/cancel", 2000, YES, nil);
    });
}

__attribute__((noinline))
static void DispatchAFVoiceOp(id conn, const char *path, int timeoutMs, BOOL isStop, uint64_t myEpoch) {
    dispatch_async(AirVoiceNetQueue(), ^{
        NSString *text = nil;
        BOOL ok = SendLoopbackPost(path, timeoutMs, YES, &text);
        if (ok && !isStop) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (myEpoch != gDictationEpoch) return;
            gDictationState = AirVoiceTweakStateIdle;
            DismissDictationViewCleanly(conn);
            if (ok && text.length > 0) {
                id kbd = [NSClassFromString(@"UIKeyboardImpl") activeInstance];
                if ([kbd respondsToSelector:@selector(insertText:)]) {
                    [kbd performSelectorOnMainThread:@selector(insertText:) withObject:text waitUntilDone:NO];
                }
            }
        });
    });
}

__attribute__((noinline))
static void HandleAFStartSpeech(id conn) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (gDictationState != AirVoiceTweakStateIdle || (now - gLastMicActionAt < 0.30)) return;
    gLastMicActionAt = now;

    gDictationState = AirVoiceTweakStateRecording;
    uint64_t myEpoch = ++gDictationEpoch;
    PlayDictationSound(0);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (myEpoch != gDictationEpoch || gDictationState != AirVoiceTweakStateRecording) return;
        NotifyDelegate1(conn, @selector(dictationConnectionSpeechRecordingWillBegin:));
        NotifyDelegate1(conn, @selector(dictationConnectionSpeechRecordingDidBegin:));
    });
    DispatchAFVoiceOp(conn, "/start", 3000, NO, myEpoch);
}

__attribute__((noinline))
static void HandleAFStopSpeech(id conn) {
    if (gDictationState != AirVoiceTweakStateRecording) return;
    gDictationState = AirVoiceTweakStateProcessing;
    uint64_t myEpoch = ++gDictationEpoch;
    PlayDictationSound(1);
    NotifyDelegate1(conn, @selector(dictationConnectionSpeechRecordingDidEnd:));
    DispatchAFVoiceOp(conn, "/stop", 20000, YES, myEpoch);
}

__attribute__((noinline))
static void HandleAFCancelSpeech(id conn) {
    if (gDictationState == AirVoiceTweakStateIdle) return;
    PlayDictationSound(2);
    CancelBackgroundRecordingOnly();
    DismissDictationViewCleanly(conn);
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

static BOOL hook_Bool0(__unsafe_unretained id self, SEL _cmd) {
    uint8_t clsTag = class_isMetaClass(object_getClass(self)) ? 1 : 0;
    AirVoiceDynSlot *slot = FindDynSlot(_cmd, clsTag, clsTag ? 1 : 2);
    if (IsAirVoiceEnabled()) return (slot && slot->tag == 2) ? NO : YES;
    return (slot && slot->orig) ? ((BOOL (*)(id, SEL))slot->orig)(self, _cmd) : NO;
}

static BOOL hook_Bool1(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id arg) {
    if (IsAirVoiceEnabled()) return YES;
    AirVoiceDynSlot *slot = FindDynSlot(_cmd, 1, 1);
    return (slot && slot->orig) ? ((BOOL (*)(id, SEL, id))slot->orig)(self, _cmd, arg) : NO;
}

static float hook_AudioLevel0(__unsafe_unretained id self, SEL _cmd) {
    AirVoiceDynSlot *slot = FindDynSlot(_cmd, 3, 5);
    if (IsRecordingActive()) {
        float w = TriangleWave01();
        if (slot && slot->tag == 3) return -28.0f + 22.0f * w;
        if (slot && slot->tag == 4) return -22.0f + 20.0f * w;
        return 0.22f + 0.50f * w;
    }
    return (slot && slot->orig) ? ((float (*)(id, SEL))slot->orig)(self, _cmd) : 0.0f;
}

static float hook_AudioLevel1(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id view) {
    if (IsRecordingActive()) return 0.22f + 0.50f * TriangleWave01();
    AirVoiceDynSlot *slot = FindDynSlot(_cmd, 5, 5);
    return (slot && slot->orig) ? ((float (*)(id, SEL, id))slot->orig)(self, _cmd, view) : 0.0f;
}

static void hook_AFVoid0(__unsafe_unretained id self, SEL _cmd) {
    AirVoiceDynSlot *slot = FindDynSlot(_cmd, 6, 8);
    if (IsAirVoiceEnabled() || gDictationState != AirVoiceTweakStateIdle) {
        if (slot && slot->tag == 7) HandleAFStopSpeech(self);
        else if (slot && slot->tag == 8) HandleAFCancelSpeech(self);
        return;
    }
    if (slot && slot->orig) ((void (*)(id, SEL))slot->orig)(self, _cmd);
}

static void hook_AFVoid1(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id arg) {
    AirVoiceDynSlot *slot = FindDynSlot(_cmd, 6, 7);
    if (IsAirVoiceEnabled() || gDictationState != AirVoiceTweakStateIdle) {
        if (slot && slot->tag == 7) HandleAFStopSpeech(self);
        return;
    }
    if (slot && slot->orig) ((void (*)(id, SEL, id))slot->orig)(self, _cmd, arg);
}

static void hook_AFStart2(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id a, __unsafe_unretained id b) {
    if (!IsAirVoiceEnabled()) {
        AirVoiceDynSlot *slot = FindDynSlot(_cmd, 9, 9);
        if (slot && slot->orig) ((void (*)(id, SEL, id, id))slot->orig)(self, _cmd, a, b);
        return;
    }
    HandleAFStartSpeech(self);
}

static void hook_AFStart3(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id a, __unsafe_unretained id b, __unsafe_unretained id c) {
    if (!IsAirVoiceEnabled()) {
        AirVoiceDynSlot *slot = FindDynSlot(_cmd, 9, 9);
        if (slot && slot->orig) ((void (*)(id, SEL, id, id, id))slot->orig)(self, _cmd, a, b, c);
        return;
    }
    HandleAFStartSpeech(self);
}

static void InstallAssistantServicesHooksOnce(void);

static void hook_DictEntryVoid(__unsafe_unretained id self, SEL _cmd) {
    InstallAssistantServicesHooksOnce();
    AirVoiceDynSlot *slot = FindDynSlot(_cmd, 10, 10);
    if (slot && slot->orig) ((void (*)(id, SEL))slot->orig)(self, _cmd);
}

static void hook_DictEntry1(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id arg) {
    InstallAssistantServicesHooksOnce();
    AirVoiceDynSlot *slot = FindDynSlot(_cmd, 10, 10);
    if (slot && slot->orig) ((void (*)(id, SEL, id))slot->orig)(self, _cmd, arg);
}

static void hook_SBLaunch1(__unsafe_unretained id self, SEL _cmd, int loc) {
    if (IsTargetIcon(self)) { ToggleInPlace(); return; }
    AirVoiceDynSlot *slot = FindDynSlot(_cmd, 11, 11);
    if (slot && slot->orig) ((void (*)(id, SEL, int))slot->orig)(self, _cmd, loc);
}

static void hook_SBLaunch2(__unsafe_unretained id self, SEL _cmd, int loc, __unsafe_unretained id ctx) {
    if (IsTargetIcon(self)) { ToggleInPlace(); return; }
    AirVoiceDynSlot *slot = FindDynSlot(_cmd, 11, 11);
    if (slot && slot->orig) ((void (*)(id, SEL, int, id))slot->orig)(self, _cmd, loc, ctx);
}

__attribute__((noinline))
static void ApplyHooks(Class cls, const AirVoiceHookSpec *specs, size_t count) {
    if (!cls) return;
    Class meta = object_getClass(cls);
    for (size_t i = 0; i < count; i++) {
        SEL sel = sel_registerName(specs[i].selName);
        BOOL isClass = (specs[i].tag == 1);
        Class target = isClass ? meta : cls;
        BOOL responds = isClass ? [cls respondsToSelector:sel] : [cls instancesRespondToSelector:sel];
        if (!target || !responds) continue;
        if (specs[i].orig) {
            MSHookMessageEx(target, sel, specs[i].hook, specs[i].orig);
        } else if (gDynSlotCount < sizeof(gDynSlots) / sizeof(gDynSlots[0])) {
            gDynSlots[gDynSlotCount].sel = sel;
            gDynSlots[gDynSlotCount].tag = specs[i].tag;
            MSHookMessageEx(target, sel, specs[i].hook, &gDynSlots[gDynSlotCount].orig);
            gDynSlotCount++;
        } else {
            NSLog(@"[AVT] ovf:%s", specs[i].selName);
        }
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
static void InstallAssistantServicesHooksOnce(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if (!NSClassFromString(@"AFDictationConnection")) {
            dlopen("/System/Library/PrivateFrameworks/AssistantServices.framework/AssistantServices", RTLD_LAZY);
        }
        ApplyHooks(NSClassFromString(@"AFPreferences"), kAFPrefHooks, 1);
        ApplyHooks(NSClassFromString(@"AFDictationConnection"), kAFConnHooks, sizeof(kAFConnHooks) / sizeof(kAFConnHooks[0]));
    });
}

#pragma mark - UIDictationController & UIKeyboardImpl Hooks (Pass-through UI)

static BOOL hook_UIDictationController_supportsInputMode_error(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id mode, NSError * __autoreleasing *err) {
    if (IsAirVoiceEnabled()) { if (err) *err = nil; return YES; }
    return orig_UIDictationController_supportsInputMode_error ? orig_UIDictationController_supportsInputMode_error(self, _cmd, mode, err) : NO;
}
static id hook_UIDictationController_dictationConnection(__unsafe_unretained id self, SEL _cmd) {
    InstallAssistantServicesHooksOnce();
    return orig_UIDictationController_dictationConnection ? orig_UIDictationController_dictationConnection(self, _cmd) : nil;
}
static void hook_UIKeyboardImpl_dismissKeyboard(__unsafe_unretained id self, SEL _cmd) {
    CancelBackgroundRecordingOnly();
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
