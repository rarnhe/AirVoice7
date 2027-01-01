// Exercise the actual bridge on macOS without UIKit, Substrate or a network.
#import "AVResult.h"
#import <objc/runtime.h>
#include <assert.h>

void MSHookMessageEx(Class cls, SEL sel, IMP imp, IMP *old) {
    *old = method_setImplementation(class_getInstanceMethod(cls, sel), imp);
}

@interface AFSpeechToken : NSObject
@property(copy) NSString *text;
@end
@implementation AFSpeechToken
@end
@interface AFSpeechInterpretation : NSObject
@property(copy) NSArray *tokens;
@end
@implementation AFSpeechInterpretation
@end
@interface AFSpeechPhrase : NSObject
@property(copy) NSArray *interpretations;
@end
@implementation AFSpeechPhrase
@end

@interface Editor : NSObject
@property(retain) id pending;
@property int removals;
@property BOOL success;
@property int deliveries;
@property int failures;
@end
@implementation Editor
- (id)insertDictationResultPlaceholder {
    self.pending = [NSObject new];
    return self.pending;
}
- (void)removeDictationResultPlaceholder:(id)token willInsertResult:(BOOL)insert {
    assert(token == self.pending);
    self.pending = nil;
    self.removals++;
    self.success = insert;
}
- (void)dictationConnection:(id)c didRecognizePhrases:(NSArray *)phrases
             languageModel:(NSString *)language correctionIdentifier:(id)identifier {
    AFSpeechPhrase *phrase = phrases.firstObject;
    AFSpeechInterpretation *interpretation = phrase.interpretations.firstObject;
    AFSpeechToken *token = interpretation.tokens.firstObject;
    assert([token.text isEqual:@"测试文字"] && [language isEqual:@"zh-CN"]);
    self.deliveries++;
    [self removeDictationResultPlaceholder:self.pending willInsertResult:YES];
}
- (void)dictationConnection:(id)c speechRecognitionDidFail:(id)error {
    assert(error);
    self.failures++;
}
@end
@interface WrongSignature : NSObject
@end
@implementation WrongSignature
- (int)dictationConnection:(id)c didRecognizePhrases:(id)p languageModel:(id)m correctionIdentifier:(id)i {
    abort();
}
@end

int main(void) {
    @autoreleasepool {
        Editor *a = [Editor new], *b = [Editor new];
        AVTrackInput(a);
        assert(AVSameInput(a) && !AVSameInput(b));
        [a insertDictationResultPlaceholder];
        [b insertDictationResultPlaceholder];
        assert(AVDeliverPhrases(a, a, @"测试文字", @"zh-CN"));
        AVClearPlaceholder(YES);
        assert(a.deliveries == 1 && a.removals == 1 && a.success && b.pending);
        AVTrackInput(a);
        [a insertDictationResultPlaceholder];
        assert(!AVDeliverPhrases([WrongSignature new], a, @"测试文字", nil));
        AVClearPlaceholder(YES);
        assert(a.removals == 2 && a.success);
        for (int i = 0; i < 30; ++i) {
            AVTrackInput(a);
            [a insertDictationResultPlaceholder];
            if (i % 2) AVReportFailure(a, a, NO);
            AVClearPlaceholder(NO);
            AVClearPlaceholder(NO);
            assert(!a.pending && !a.success);
        }
        assert(a.removals == 32 && a.failures == 15 && b.removals == 0);
    }
    return 0;
}
