// Exercise the production finish path with a simulated keyboard on macOS.
#import "AVDictationHook.m"
#include <assert.h>

void MSHookMessageEx(Class cls, SEL sel, IMP imp, IMP *old) {
    *old = method_setImplementation(class_getInstanceMethod(cls, sel), imp);
}
BOOL IsAirVoiceEnabled(void) { return YES; }
dispatch_queue_t AirVoiceNetQueue(void) { return dispatch_get_main_queue(); }
BOOL SendLoopbackPost(const char *path, int ms, BOOL fallback, NSString **out) { abort(); }

@interface Editor : NSObject
@property(strong) id pending;
@property int removals;
@property BOOL inserting;
@property(copy) void (^onRemove)(void);
@end
@implementation Editor
- (id)insertDictationResultPlaceholder { return self.pending = [NSObject new]; }
- (void)removeDictationResultPlaceholder:(id)token willInsertResult:(BOOL)insert {
    assert(token && token == self.pending);
    self.pending = nil;
    self.removals++;
    self.inserting = insert;
    if (self.onRemove) self.onRemove();
}
@end

@interface UIKeyboardImpl : NSObject
@property(strong) Editor *inputDelegate;
@property int writes;
@property BOOL raiseAfterWrite;
@end
static UIKeyboardImpl *keyboard;
@implementation UIKeyboardImpl
+ (instancetype)activeInstance { return keyboard; }
- (void)insertText:(NSString *)text {
    assert(gOwner && IsFinishing() && !self.inputDelegate.pending);
    assert([text isEqual:@"你好"]);
    self.writes++;
    FinishVoice(@"duplicate", NO);
    if (self.raiseAfterWrite) [NSException raise:@"AfterWrite" format:@"test"];
}
@end

@interface Connection : NSObject
@property int cancels, failures;
@end
@implementation Connection
- (id)delegate { return self; }
- (void)dictationConnectionSpeechRecordingDidCancel:(id)conn { self.cancels++; }
- (void)dictationConnection:(id)conn speechRecognitionDidFail:(NSError *)error { self.failures++; }
@end

static id Begin(Connection *conn, Editor *input) {
    assert(!gOwner && gDictationState == AirVoiceTweakStateIdle);
    gOwner = conn;
    gKeyboard = keyboard;
    keyboard.inputDelegate = input;
    gDictationState = AirVoiceTweakStateProcessing;
    ++gDictationEpoch;
    AVTrackInput(input);
    return [input insertDictationResultPlaceholder];
}

int main(void) {
    @autoreleasepool {
        keyboard = [UIKeyboardImpl new];
        Connection *conn = [Connection new];
        Editor *input = [Editor new];
        input.onRemove = ^{
            assert(IsFinishing() && gOwner);
            assert(AVHandleControl(gOwner, 7) && AVHandleControl(gOwner, 8));
            FinishVoice(@"duplicate", NO);
        };
        for (int i = 1; i <= 30; ++i) {
            id token = Begin(conn, input);
            FinishVoice(@"你好", NO);
            FinishVoice(@"duplicate", NO);
            [input removeDictationResultPlaceholder:token willInsertResult:YES];
            assert(input.inserting && input.removals == i && keyboard.writes == i);
            assert(!gOwner && !gKeyboard && !AVSameInput(input));
        }
        input.onRemove = nil;
        id token = Begin(conn, input);
        [input removeDictationResultPlaceholder:token willInsertResult:YES];
        FinishVoice(@"你好", NO);
        assert(input.removals == 31 && keyboard.writes == 31);
        Begin(conn, input);
        FinishVoice(nil, YES);
        assert(!input.inserting && conn.cancels == 1 && !input.pending);
        Begin(conn, input);
        FinishVoice(nil, NO);
        assert(!input.inserting && conn.failures == 1 && !input.pending);
        Editor *other = [Editor new];
        Begin(conn, input);
        keyboard.inputDelegate = other;
        [other insertDictationResultPlaceholder];
        FinishVoice(@"你好", NO);
        assert(conn.cancels == 2 && !input.pending && other.pending);
        Begin(conn, input);
        input.onRemove = ^{ keyboard.inputDelegate = other; };
        FinishVoice(@"你好", NO);
        assert(keyboard.writes == 31 && !input.pending && other.pending);
        input.onRemove = nil;
        Begin(conn, input);
        keyboard.raiseAfterWrite = YES;
        FinishVoice(@"你好", NO);
        assert(keyboard.writes == 32 && !gOwner && !gKeyboard);
        Begin(conn, input);
        keyboard.raiseAfterWrite = NO;
        FinishVoice(@"你好", NO);
        assert(keyboard.writes == 33 && gDictationState == AirVoiceTweakStateIdle);
    }
    return 0;
}
