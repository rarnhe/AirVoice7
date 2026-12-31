#import "AVHooks.h"
#include "AirVoiceSession.h"
typedef NS_ENUM(NSInteger, AirVoiceTweakState) {
    AirVoiceTweakStateIdle = 0,
    AirVoiceTweakStateRecording = 1,
    AirVoiceTweakStateProcessing = 2
};

static AirVoiceTweakState gDictationState = AirVoiceTweakStateIdle;
static id gOwner;
static __weak id gKeyboard;
static uint64_t gDictationEpoch = 0;
__attribute__((noinline))
BOOL IsRecordingActive(void) {
    return IsAirVoiceEnabled() && gDictationState == AirVoiceTweakStateRecording;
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

void CancelBackgroundRecordingOnly(void) {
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

BOOL HandleAFStartSpeech(id conn, BOOL controlsReady) {
    if (![NSThread isMainThread]) return NO;
    if (gOwner) return gOwner == conn;
    if (!controlsReady || !IsAirVoiceEnabled()) return NO;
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

BOOL AVHandleControl(id conn, unsigned tag) {
    switch (AVRouteControl(tag, conn == gOwner, gStarting,
                           gDictationState == AirVoiceTweakStateRecording)) {
        case AVForward: return NO;
        case AVDefer: gStopPending = YES; break;
        case AVStop: HandleAFStopSpeech(conn); break;
        case AVCancel: PlayDictationSound(2); CancelBackgroundRecordingOnly(); break;
        case AVIgnore: break;
    }
    return YES;
}
