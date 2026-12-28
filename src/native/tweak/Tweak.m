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
static int gToggleWatchToken = NOTIFY_TOKEN_INVALID;
static int gStateWatchToken = NOTIFY_TOKEN_INVALID;
static int gLockWatchToken = NOTIFY_TOKEN_INVALID;

static BOOL gIsSpringBoard = NO;
static CFAbsoluteTime gLastToggleAt = 0;

static AirVoiceTweakState gDictationState = AirVoiceTweakStateIdle;
static CFAbsoluteTime gLastMicActionAt = 0;
static uint64_t gDictationEpoch = 0;
static uint64_t gIpcSeq = 0;
static dispatch_queue_t gNetQueue = nil;

// SpringBoard original IMPs
static UIImage *(*orig_SBApplicationIcon_generateIconImage)(id, SEL, int) = NULL;
static void (*orig_SBApplicationIcon_launchFromLocation)(id, SEL, int) = NULL;
static void (*orig_SBApplicationIcon_launchFromLocationContext)(id, SEL, int, id) = NULL;
static void (*orig_SBIconController_iconTapped)(id, SEL, id) = NULL;

// UIDictationController & UIKeyboardImpl original IMPs
static BOOL (*orig_UIDictationController_supportsInputMode_error)(id, SEL, id, NSError * __autoreleasing *) = NULL;
static BOOL (*orig_UIDictationController_disabledDueToTelephony)(id, SEL) = NULL;
static id (*orig_UIDictationController_dictationConnection)(id, SEL) = NULL;
static float (*orig_UIDictationController_audioLevelForFlamesView_arg)(id, SEL, id) = NULL;
static void (*orig_UIKeyboardImpl_dismissKeyboard)(id, SEL) = NULL;

// AssistantServices (AFDictationConnection) original IMPs
static BOOL (*orig_AFDictationConnection_cls_supportedForLang)(id, SEL, id) = NULL;
static void (*orig_AFDictationConnection_preheatWithDevice)(id, SEL, id) = NULL;
static void (*orig_AFDictationConnection_start2)(id, SEL, id, id) = NULL;
static void (*orig_AFDictationConnection_stopSpeechOpts)(id, SEL, id) = NULL;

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
- (id)delegate;
- (void)dictationConnectionSpeechRecordingWillBegin:(id)connection;
- (void)dictationConnectionSpeechRecordingDidBegin:(id)connection;
- (void)dictationConnectionSpeechRecordingDidEnd:(id)connection;
- (void)dictationConnectionSpeechRecordingDidCancel:(id)connection;
- (void)dictationConnectionSpeechRecognitionDidSucceed:(id)connection;
@end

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
static BOOL ParseResponseObj(id obj, NSString **outText) {
    if (![obj isKindOfClass:[NSDictionary class]]) return NO;
    NSDictionary *d = (NSDictionary *)obj;
    if ([d[@"status"] isEqual:@"error"]) return NO;
    if (outText && [d[@"text"] isKindOfClass:[NSString class]]) *outText = d[@"text"];
    return YES;
}

__attribute__((noinline))
static BOOL SendPlistFallbackCommand(const char *cmd, int timeoutMs, NSString **outText) {
    uint64_t seq = ++gIpcSeq;
    char xml[224];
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

    for (int i = 0; i < (timeoutMs > 0 ? timeoutMs : 3000) / 40; i++) {
        NSDictionary *reply = [NSDictionary dictionaryWithContentsOfFile:@AIRVOICE_IPC_REPLY_PLIST];
        if (reply && [reply[@"seq"] unsignedLongLongValue] == seq) {
            return ParseResponseObj(reply, outText);
        }
        usleep(40000);
    }
    return NO;
}

__attribute__((noinline))
static BOOL SendLoopbackPost(const char *path, int timeoutMs, BOOL allowFallback, NSString **outText) {
    int connErr = 0;
    int fd = ConnectLoopback(timeoutMs, &connErr);
    if (fd < 0) {
        if (allowFallback && (connErr == EACCES || connErr == EPERM)) {
            return SendPlistFallbackCommand(path + 1, timeoutMs, outText);
        }
        return NO;
    }

    char req[128];
    int reqLen = snprintf(req, sizeof(req), "POST %s HTTP/1.1\r\nHost: 127.0.0.1:18080\r\nConnection: close\r\nContent-Length: 0\r\n\r\n", path);
    if (send(fd, req, (size_t)reqLen, 0) < reqLen) { close(fd); return NO; }

    char buf[8192];
    size_t len = 0;
    ssize_t n;
    while (len < sizeof(buf) - 1 && (n = recv(fd, buf + len, sizeof(buf) - 1 - len, 0)) > 0) {
        len += (size_t)n;
    }
    close(fd);
    if (len == 0) return NO;
    buf[len] = '\0';

    char *sep = strstr(buf, "\r\n\r\n");
    if (!sep) return NO;
    char *body = sep + 4;
    id obj = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytesNoCopy:body length:len - (size_t)(body - buf) freeWhenDone:NO]
                                             options:0
                                               error:nil];
    return ParseResponseObj(obj, outText);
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

static UIImage *hook_SBApplicationIcon_generateIconImage(id self, SEL _cmd, int format) {
    UIImage *origImg = orig_SBApplicationIcon_generateIconImage(self, _cmd, format);
    if (origImg && IsTargetIcon(self) && IsAirVoiceEnabled()) {
        NSString *imgPath = ([UIScreen mainScreen].scale >= 2.0)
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

#pragma mark - AFDictationConnection Proxy State Machine (Native UIDictationController UI)

__attribute__((noinline))
static void NotifyDelegate1(id conn, SEL sel) {
    id delegate = [conn respondsToSelector:@selector(delegate)] ? [conn delegate] : nil;
    if (!delegate || ![delegate respondsToSelector:sel]) return;
    void (*fn)(id, SEL, id) = (void (*)(id, SEL, id))[delegate methodForSelector:sel];
    if (fn) fn(delegate, sel, conn);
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
static void DispatchAFVoiceOp(id conn, const char *path, int timeoutMs, BOOL isStop) {
    uint64_t myEpoch = ++gDictationEpoch;
    dispatch_async(AirVoiceNetQueue(), ^{
        NSString *text = nil;
        BOOL ok = SendLoopbackPost(path, timeoutMs, YES, &text);
        if (ok && !isStop) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (myEpoch != gDictationEpoch) return;
            gDictationState = AirVoiceTweakStateIdle;
            if (ok && text.length > 0) {
                id kbd = [NSClassFromString(@"UIKeyboardImpl") activeInstance];
                if ([kbd respondsToSelector:@selector(insertText:)]) [kbd insertText:text];
            }
            SEL doneSel = isStop
                ? @selector(dictationConnectionSpeechRecognitionDidSucceed:)
                : @selector(dictationConnectionSpeechRecordingDidCancel:);
            NotifyDelegate1(conn, doneSel);
        });
    });
}

__attribute__((noinline))
static void HandleAFStartSpeech(id conn) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (gDictationState != AirVoiceTweakStateIdle || (now - gLastMicActionAt < 0.30)) return;
    gLastMicActionAt = now;

    gDictationState = AirVoiceTweakStateRecording;
    NotifyDelegate1(conn, @selector(dictationConnectionSpeechRecordingWillBegin:));
    NotifyDelegate1(conn, @selector(dictationConnectionSpeechRecordingDidBegin:));
    DispatchAFVoiceOp(conn, "/start", 3000, NO);
}

__attribute__((noinline))
static void HandleAFStopSpeech(id conn) {
    if (gDictationState != AirVoiceTweakStateRecording) return;
    gDictationState = AirVoiceTweakStateProcessing;
    NotifyDelegate1(conn, @selector(dictationConnectionSpeechRecordingDidEnd:));
    DispatchAFVoiceOp(conn, "/stop", 15000, YES);
}

__attribute__((noinline))
static void HandleAFCancelSpeech(id conn) {
    if (gDictationState == AirVoiceTweakStateIdle) return;
    CancelBackgroundRecordingOnly();
    NotifyDelegate1(conn, @selector(dictationConnectionSpeechRecordingDidCancel:));
}

#pragma mark - Table-Driven Safe Hook Installation & Shared Dispatchers

typedef struct {
    const char *selName;
    IMP hook;
    IMP *orig;
    BOOL isClass;
} AirVoiceHookSpec;

typedef struct {
    SEL sel;
    IMP orig;
    uint8_t tag;
} AirVoiceDynSlot;

static AirVoiceDynSlot gDynSlots[20];
static size_t gDynSlotCount = 0;

static IMP FindDynOrig(SEL sel, uint8_t tag) {
    for (size_t i = 0; i < gDynSlotCount; i++) {
        if (gDynSlots[i].sel == sel && gDynSlots[i].tag == tag) return gDynSlots[i].orig;
    }
    return NULL;
}

static BOOL hook_BoolYesWhenEnabled(id self, SEL _cmd) {
    if (IsAirVoiceEnabled()) return YES;
    IMP orig = FindDynOrig(_cmd, class_isMetaClass(object_getClass(self)) ? 1 : 0);
    return orig ? ((BOOL (*)(id, SEL))orig)(self, _cmd) : NO;
}

static float hook_AudioLevel0(id self, SEL _cmd) {
    if (IsRecordingActive()) {
        float w = TriangleWave01();
        if (_cmd == @selector(averagePower)) return -28.0f + 22.0f * w;
        if (_cmd == @selector(peakPower)) return -22.0f + 20.0f * w;
        return 0.22f + 0.50f * w;
    }
    IMP orig = FindDynOrig(_cmd, 2);
    return orig ? ((float (*)(id, SEL))orig)(self, _cmd) : 0.0f;
}

static void hook_AFVoid0(id self, SEL _cmd) {
    if (IsAirVoiceEnabled() || gDictationState != AirVoiceTweakStateIdle) {
        if (_cmd == @selector(stopSpeech)) HandleAFStopSpeech(self);
        else if (_cmd == @selector(cancelSpeech)) HandleAFCancelSpeech(self);
        return;
    }
    IMP orig = FindDynOrig(_cmd, 3);
    if (orig) ((void (*)(id, SEL))orig)(self, _cmd);
}

static void hook_AFStart3OrFile(id self, SEL _cmd, id a, id b, id c) {
    if (!IsAirVoiceEnabled()) {
        IMP orig = FindDynOrig(_cmd, 4);
        if (orig) ((void (*)(id, SEL, id, id, id))orig)(self, _cmd, a, b, c);
        return;
    }
    HandleAFStartSpeech(self);
}

static void InstallAssistantServicesHooksOnce(void);

static void hook_DictEntryVoid(id self, SEL _cmd) {
    InstallAssistantServicesHooksOnce();
    IMP orig = FindDynOrig(_cmd, 5);
    if (orig) ((void (*)(id, SEL))orig)(self, _cmd);
}

typedef struct {
    const char *selName;
    IMP hook;
    uint8_t tag;
} AirVoiceDynSpec;

static void ApplyDynTable(Class cls, const AirVoiceDynSpec *specs, size_t count) {
    if (!cls) return;
    for (size_t i = 0; i < count && gDynSlotCount < sizeof(gDynSlots) / sizeof(gDynSlots[0]); i++) {
        SEL sel = sel_registerName(specs[i].selName);
        BOOL isClass = (specs[i].tag == 1);
        Class target = isClass ? object_getClass(cls) : cls;
        BOOL responds = isClass ? [cls respondsToSelector:sel] : [cls instancesRespondToSelector:sel];
        if (target && responds) {
            gDynSlots[gDynSlotCount].sel = sel;
            gDynSlots[gDynSlotCount].tag = specs[i].tag;
            MSHookMessageEx(target, sel, specs[i].hook, &gDynSlots[gDynSlotCount].orig);
            gDynSlotCount++;
        }
    }
}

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

static BOOL hook_AFDictationConnection_cls_supportedForLang(id self, SEL _cmd, id lang) {
    return IsAirVoiceEnabled() ? YES : (orig_AFDictationConnection_cls_supportedForLang ? orig_AFDictationConnection_cls_supportedForLang(self, _cmd, lang) : NO);
}
static void hook_AFDictationConnection_preheatWithDevice(id self, SEL _cmd, id dev) {
    if (IsAirVoiceEnabled()) return;
    if (orig_AFDictationConnection_preheatWithDevice) orig_AFDictationConnection_preheatWithDevice(self, _cmd, dev);
}
static void hook_AFDictationConnection_start2(id self, SEL _cmd, id lang, id opts) {
    if (!IsAirVoiceEnabled()) {
        if (orig_AFDictationConnection_start2) orig_AFDictationConnection_start2(self, _cmd, lang, opts);
        return;
    }
    HandleAFStartSpeech(self);
}
static void hook_AFDictationConnection_stopSpeechOpts(id self, SEL _cmd, id opts) {
    if (!IsAirVoiceEnabled() && gDictationState == AirVoiceTweakStateIdle) {
        if (orig_AFDictationConnection_stopSpeechOpts) orig_AFDictationConnection_stopSpeechOpts(self, _cmd, opts);
        return;
    }
    HandleAFStopSpeech(self);
}

static const AirVoiceDynSpec kAFPrefDynHooks[] = {
    { "dictationIsEnabled", (IMP)hook_BoolYesWhenEnabled, 0 }
};

static const AirVoiceDynSpec kAFConnDynHooks[] = {
    { "dictationIsEnabled", (IMP)hook_BoolYesWhenEnabled, 1 },
    { "averagePower", (IMP)hook_AudioLevel0, 2 },
    { "peakPower", (IMP)hook_AudioLevel0, 2 },
    { "preheat", (IMP)hook_AFVoid0, 3 },
    { "stopSpeech", (IMP)hook_AFVoid0, 3 },
    { "cancelSpeech", (IMP)hook_AFVoid0, 3 },
    { "startDictationWithLanguageCode:options:speechOptions:", (IMP)hook_AFStart3OrFile, 4 },
    { "startDictationWithSpeechFileAtURL:options:forLanguage:", (IMP)hook_AFStart3OrFile, 4 }
};

static const AirVoiceHookSpec kAFConnHooks[] = {
    { "dictationIsSupportedForLanguageCode:", (IMP)hook_AFDictationConnection_cls_supportedForLang, (IMP *)&orig_AFDictationConnection_cls_supportedForLang, YES },
    { "preheatWithRecordDeviceIdentifier:", (IMP)hook_AFDictationConnection_preheatWithDevice, (IMP *)&orig_AFDictationConnection_preheatWithDevice, NO },
    { "startDictationWithLanguageCode:options:", (IMP)hook_AFDictationConnection_start2, (IMP *)&orig_AFDictationConnection_start2, NO },
    { "stopSpeechWithOptions:", (IMP)hook_AFDictationConnection_stopSpeechOpts, (IMP *)&orig_AFDictationConnection_stopSpeechOpts, NO }
};

__attribute__((noinline))
static void InstallAssistantServicesHooksOnce(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if (!NSClassFromString(@"AFDictationConnection")) {
            dlopen("/System/Library/PrivateFrameworks/AssistantServices.framework/AssistantServices", RTLD_LAZY);
        }
        ApplyDynTable(NSClassFromString(@"AFPreferences"), kAFPrefDynHooks, 1);
        Class afConn = NSClassFromString(@"AFDictationConnection");
        ApplyDynTable(afConn, kAFConnDynHooks, sizeof(kAFConnDynHooks) / sizeof(kAFConnDynHooks[0]));
        ApplyHookTable(afConn, kAFConnHooks, sizeof(kAFConnHooks) / sizeof(kAFConnHooks[0]));
    });
}

#pragma mark - UIDictationController & UIKeyboardImpl Hooks (Pass-through UI)

static BOOL hook_UIDictationController_supportsInputMode_error(id self, SEL _cmd, id mode, NSError * __autoreleasing *err) {
    if (IsAirVoiceEnabled()) { if (err) *err = nil; return YES; }
    return orig_UIDictationController_supportsInputMode_error ? orig_UIDictationController_supportsInputMode_error(self, _cmd, mode, err) : NO;
}
static BOOL hook_UIDictationController_disabledDueToTelephony(id self, SEL _cmd) {
    return IsAirVoiceEnabled() ? NO : (orig_UIDictationController_disabledDueToTelephony ? orig_UIDictationController_disabledDueToTelephony(self, _cmd) : NO);
}
static id hook_UIDictationController_dictationConnection(id self, SEL _cmd) {
    InstallAssistantServicesHooksOnce();
    return orig_UIDictationController_dictationConnection ? orig_UIDictationController_dictationConnection(self, _cmd) : nil;
}
static float hook_UIDictationController_audioLevelForFlamesView_arg(id self, SEL _cmd, id view) {
    if (IsRecordingActive()) return 0.22f + 0.50f * TriangleWave01();
    return orig_UIDictationController_audioLevelForFlamesView_arg ? orig_UIDictationController_audioLevelForFlamesView_arg(self, _cmd, view) : 0.0f;
}
static void hook_UIKeyboardImpl_dismissKeyboard(id self, SEL _cmd) {
    CancelBackgroundRecordingOnly();
    if (orig_UIKeyboardImpl_dismissKeyboard) orig_UIKeyboardImpl_dismissKeyboard(self, _cmd);
}

static const AirVoiceDynSpec kDictDynHooks[] = {
    { "isEnabled", (IMP)hook_BoolYesWhenEnabled, 1 },
    { "dictationIsFunctional", (IMP)hook_BoolYesWhenEnabled, 1 },
    { "fetchCurrentInputModeSupportsDictation", (IMP)hook_BoolYesWhenEnabled, 1 },
    { "dictationEnabled", (IMP)hook_BoolYesWhenEnabled, 0 },
    { "audioLevelForFlamesView", (IMP)hook_AudioLevel0, 2 },
    { "startDictation", (IMP)hook_DictEntryVoid, 5 },
    { "switchToDictationInputMode", (IMP)hook_DictEntryVoid, 5 }
};

static const AirVoiceHookSpec kDictHooks[] = {
    { "supportsInputMode:error:", (IMP)hook_UIDictationController_supportsInputMode_error, (IMP *)&orig_UIDictationController_supportsInputMode_error, NO },
    { "disabledDueToTelephonyActivity", (IMP)hook_UIDictationController_disabledDueToTelephony, (IMP *)&orig_UIDictationController_disabledDueToTelephony, NO },
    { "dictationConnection", (IMP)hook_UIDictationController_dictationConnection, (IMP *)&orig_UIDictationController_dictationConnection, NO },
    { "audioLevelForFlamesView:", (IMP)hook_UIDictationController_audioLevelForFlamesView_arg, (IMP *)&orig_UIDictationController_audioLevelForFlamesView_arg, NO }
};

static const AirVoiceDynSpec kKbdDynHooks[] = {
    { "shouldShowDictationKey", (IMP)hook_BoolYesWhenEnabled, 0 }
};

static const AirVoiceHookSpec kKbdHooks[] = {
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

static void OnAppResignActiveCF(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *obj, CFDictionaryRef info) {
    (void)center; (void)observer; (void)name; (void)obj; (void)info;
    CancelBackgroundRecordingOnly();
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
                    SendLoopbackPost("/cancel", 600, NO, nil);
                }
            });

            ApplyHookTable(NSClassFromString(@"SBApplicationIcon"), kAppIconHooks, sizeof(kAppIconHooks) / sizeof(kAppIconHooks[0]));
            ApplyHookTable(NSClassFromString(@"SBIconController"), kIconCtrlHooks, 1);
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
            Class dictCls = NSClassFromString(@"UIDictationController");
            ApplyDynTable(dictCls, kDictDynHooks, sizeof(kDictDynHooks) / sizeof(kDictDynHooks[0]));
            ApplyHookTable(dictCls, kDictHooks, sizeof(kDictHooks) / sizeof(kDictHooks[0]));

            Class kbdCls = NSClassFromString(@"UIKeyboardImpl");
            ApplyDynTable(kbdCls, kKbdDynHooks, 1);
            ApplyHookTable(kbdCls, kKbdHooks, 1);
        }
    }
}
