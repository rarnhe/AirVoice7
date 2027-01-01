#import <objc/runtime.h>
#import "AVHooks.h"
#import "AVResult.h"
#import <AudioToolbox/AudioToolbox.h>
#include "AirVoiceSession.h"
typedef NS_ENUM(NSInteger, AirVoiceTweakState) {
    AirVoiceTweakStateIdle = 0,
    AirVoiceTweakStateRecording = 1,
    AirVoiceTweakStateProcessing = 2
};

static AirVoiceTweakState gDictationState = AirVoiceTweakStateIdle;
static id gOwner;
static BOOL gFinishing;
static NSString *gLanguage;
static id Input(id keyboard) {
    return [keyboard respondsToSelector:@selector(inputDelegate)] ? [keyboard inputDelegate] : ([keyboard respondsToSelector:@selector(delegate)] ? [keyboard delegate] : nil);
}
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
    if ([delegate respondsToSelector:sel])
        ((void (*)(id,SEL,id))[delegate methodForSelector:sel])(delegate,sel,conn);
}

// Release ownership before callbacks. UIKit can synchronously re-enter stop/cancel.
static void FinishVoice(NSString *text, BOOL cancelled) {
    id conn = gOwner;
    if (!conn) return;
    gFinishing = YES;
    id keyboard = gKeyboard;
    id input = Input(keyboard);
    BOOL same = keyboard && keyboard == [NSClassFromString(@"UIKeyboardImpl") activeInstance]
        && AVSameInput(input);
    BOOL recordingError = gDictationState != AirVoiceTweakStateProcessing;
    gOwner = nil;
    gKeyboard = nil;
    gDictationEpoch++;
    gDictationState = AirVoiceTweakStateIdle;
    id delegate = [conn respondsToSelector:@selector(delegate)] ? [conn delegate] : nil;
    BOOL delivered = NO;
    if (cancelled || !same) NotifyDelegate1(conn, @selector(dictationConnectionSpeechRecordingDidCancel:));
    else if (!text.length) AVReportFailure(delegate, conn, recordingError);
    else delivered = AVDeliverPhrases(delegate, conn, text, gLanguage);
    gLanguage = nil;
    BOOL fallback = same && !cancelled && text.length && !delivered &&
                    [keyboard respondsToSelector:@selector(insertText:)];
    NSLog(@"[AVT] finish same=%d native=%d fallback=%d", same, delivered, fallback);
    AVClearPlaceholder(delivered || fallback);
    gFinishing = NO;
    if (delivered || !same) return;
    Class dvCls = NSClassFromString(@"UIDictationView");

    id dictView = [dvCls respondsToSelector:@selector(activeInstance)] ? [dvCls activeInstance] : nil;
    if (!dictView && [dvCls respondsToSelector:@selector(sharedInstance)]) dictView = [dvCls sharedInstance];
    if ([dictView respondsToSelector:@selector(returnToKeyboard)]) {
        [dictView returnToKeyboard];
    } else if ([dictView respondsToSelector:@selector(finishReturnToKeyboard)]) {
        [dictView finishReturnToKeyboard];
    }
    if (fallback && keyboard == [NSClassFromString(@"UIKeyboardImpl") activeInstance]
        && Input(keyboard) == input) [keyboard insertText:text];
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

BOOL HandleAFStartSpeech(id conn, BOOL controlsReady, id language) {
    if (![NSThread isMainThread] || gFinishing) return NO;
    if (gOwner) return gOwner == conn;
    if (!controlsReady || !IsAirVoiceEnabled()) return NO;
    gOwner = conn;
    gKeyboard = [NSClassFromString(@"UIKeyboardImpl") activeInstance];
    gLanguage = [language isKindOfClass:NSString.class] ? [language copy] : nil;
    AVTrackInput(Input(gKeyboard));
    gStarting = YES;
    gStopPending = NO;
    gDictationEpoch++;
    NotifyDelegate1(conn, @selector(dictationConnectionSpeechRecordingWillBegin:));
    if (gOwner == conn) DispatchAFVoiceOp(conn, NO);
    return YES;
}

static void HandleAFStopSpeech(id conn) {
    if (gDictationState != AirVoiceTweakStateRecording) return;
    gDictationState = AirVoiceTweakStateProcessing;
    NotifyDelegate1(conn, @selector(dictationConnectionSpeechRecordingDidEnd:));
    if (gOwner == conn) DispatchAFVoiceOp(conn, YES);
}

BOOL AVHandleControl(id conn, unsigned tag) {
    switch (AVRouteControl(tag, conn == gOwner, gStarting,
                           gDictationState == AirVoiceTweakStateRecording)) {
        case AVForward: return NO;
        case AVDefer: gStopPending = YES; break;
        case AVStop: HandleAFStopSpeech(conn); break;
        case AVCancel: AudioServicesPlaySystemSound(1112); CancelBackgroundRecordingOnly(); break;
        case AVIgnore: break;
    }
    return YES;
}
