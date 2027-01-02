#import <objc/runtime.h>
#import "AVHooks.h"
#import "AVResult.h"
#import <AudioToolbox/AudioToolbox.h>
#include "AirVoiceSession.h"
typedef NS_ENUM(NSInteger, AirVoiceTweakState) {
    AirVoiceTweakStateIdle = 0,
    AirVoiceTweakStateRecording = 1,
    AirVoiceTweakStateProcessing,
    AirVoiceTweakStateFinishing,
    AirVoiceTweakStateCleaning
};

static AirVoiceTweakState gDictationState = AirVoiceTweakStateIdle;
static id gOwner;
static BOOL gStarting, gStopPending;
static BOOL IsFinishing(void) {
    return gDictationState == AirVoiceTweakStateFinishing ||
           gDictationState == AirVoiceTweakStateCleaning;
}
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

static BOOL SameTarget(id keyboard) {
    return keyboard && keyboard == [NSClassFromString(@"UIKeyboardImpl") activeInstance]
        && AVSameInput(Input(keyboard));
}

static void ReturnToKeyboard(void) {
    Class dvCls = NSClassFromString(@"UIDictationView");

    id dictView = [dvCls respondsToSelector:@selector(activeInstance)] ? [dvCls activeInstance] : nil;
    if (!dictView && [dvCls respondsToSelector:@selector(sharedInstance)]) dictView = [dvCls sharedInstance];
    if ([dictView respondsToSelector:@selector(returnToKeyboard)]) {
        [dictView returnToKeyboard];
    } else if ([dictView respondsToSelector:@selector(finishReturnToKeyboard)]) {
        [dictView finishReturnToKeyboard];
    }
}

// Keep ownership through all UIKit calls. Stop, cancel and placeholder
// callbacks can re-enter synchronously on the main thread.
static void FinishVoice(NSString *text, BOOL cancelled) {
    if (!gOwner || IsFinishing()) return;
    id conn = gOwner;
    id keyboard = gKeyboard;
    unsigned long long epoch = gDictationEpoch;
    BOOL recordingError = gDictationState != AirVoiceTweakStateProcessing;
    gDictationState = AirVoiceTweakStateFinishing;
    NSLog(@"[AVT] FINISH_BEGIN session=%llu cancelled=%d chars=%lu", epoch, cancelled, (unsigned long)text.length);
    @try {
        BOOL same = SameTarget(keyboard);
        BOOL insert = same && !cancelled && text.length && [keyboard respondsToSelector:@selector(insertText:)];
        id delegate = [conn respondsToSelector:@selector(delegate)] ? [conn delegate] : nil;
        if (cancelled || !same || text.length) {
            @try {
                AVEndNativeWait(delegate, conn, epoch);
            } @catch (NSException *exception) {
                NSLog(@"[AVT] NATIVE_WAIT_EXCEPTION session=%llu name=%@", epoch, exception.name);
            }
        } else {
            AVReportFailure(delegate, conn, recordingError);
        }
        NSLog(@"[AVT] PLACEHOLDER_REMOVE_BEGIN session=%llu", epoch);
        AVClearPlaceholder();
        NSLog(@"[AVT] PLACEHOLDER_REMOVE_END session=%llu", epoch);
        if (insert && SameTarget(keyboard)) {
            NSLog(@"[AVT] TEXT_INSERT_BEGIN session=%llu", epoch);
            [keyboard insertText:text];
            NSLog(@"[AVT] TEXT_INSERT_END session=%llu", epoch);
        }
        if (same && SameTarget(keyboard)) ReturnToKeyboard();
    } @catch (NSException *exception) {
        // Never retry an insertion after an exception: it may have committed.
        NSLog(@"[AVT] FINISH_EXCEPTION session=%llu name=%@", epoch, exception.name);
    } @finally {
        gDictationState = AirVoiceTweakStateCleaning;
        AVReleaseInput();
        gKeyboard = nil;
        gStarting = gStopPending = NO;
        ++gDictationEpoch;
        gOwner = nil;
        gDictationState = AirVoiceTweakStateIdle;
        NSLog(@"[AVT] SESSION_RELEASE session=%llu", epoch);
    }
}

void CancelBackgroundRecordingOnly(void) {
    if (!gOwner || IsFinishing()) return;
    dispatch_async(AirVoiceNetQueue(), ^{
        SendLoopbackPost("/cancel", 2000, YES, nil);
    });
    FinishVoice(nil, YES);
}

static void HandleAFStopSpeech(id conn);

// Reserve the connection while /start is pending. A quick Done is deferred until ACK.
static void DispatchAFVoiceOp(id conn, BOOL stop) {
    uint64_t epoch = gDictationEpoch;
    dispatch_async(AirVoiceNetQueue(), ^{
        NSString *text = nil;
        BOOL ok = SendLoopbackPost(stop ? "/stop" : "/start", stop ? 35000 : 3000, YES, &text);
        NSLog(@"[AVT] %s ok=%d chars=%lu", stop ? "stop" : "start", ok, (unsigned long)text.length);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (epoch != gDictationEpoch || conn != gOwner) return;
            if (!ok || stop) {
                if (stop && ok && text.length)
                    NSLog(@"[AVT] ASR_SUCCESS session=%llu chars=%lu", (unsigned long long)epoch, (unsigned long)text.length);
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
    if (IsFinishing()) return YES;
    if (gOwner) return gOwner == conn;
    if (!controlsReady || !IsAirVoiceEnabled()) return NO;
    gOwner = conn;
    gKeyboard = [NSClassFromString(@"UIKeyboardImpl") activeInstance];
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
    if (IsFinishing() && conn == gOwner && tag != 6) return YES;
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
