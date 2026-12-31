#import "AVSpeechRecognizer.h"
#import "AVDictationSession.h"
#import "AVAudioRecorder.h"
#import "AVHTTPClient.h"
#include <assert.h>

static NSString *input;
static BOOL failAI;
static int calls;
@implementation AirVoiceTlsRequest
@end
@implementation AirVoiceTlsResponse
@end
@implementation AVHTTPClient
+ (AirVoiceTlsResponse *)executeRequest:(AirVoiceTlsRequest *)req {
    calls++;
    AirVoiceTlsResponse *r = [AirVoiceTlsResponse new];
    r.ok = YES;
    r.status = 200;
    if (req.multipartFileData) {
        assert([req.headers[@"Authorization"] isEqual:@"Bearer test"]);
        r.bodyText = input;
    } else {
        assert(!req.headers[@"Authorization"]);
        assert(req.bodyData.length);
        r.ok = !failAI;
        r.bodyText = @"{\"choices\":[{\"message\":{\"content\":\" Hello \"}}]}";
    }
    return r;
}
@end

@implementation AV7AudioRecorder
+ (instancetype)sharedRecorder { return [self new]; }
- (BOOL)startRecording:(NSError **)error { return YES; }
- (void)cancelRecording {}
- (BOOL)isRecording { return NO; }
- (NSData *)stopRecordingWithDurationMs:(NSUInteger *)duration error:(NSError **)error {
    return [NSMutableData dataWithLength:128];
}
+ (NSData *)buildWavDataFromPcmBytes:(const void *)p length:(NSUInteger)n sampleRate:(uint32_t)rate {
    abort();
}
@end

static void Expect(AVDictationSession *s, NSString *cmd, NSString *status) {
    __block BOOL replied = NO;
    [s command:cmd reply:^(NSDictionary *r) {
        assert([r[@"status"] isEqual:status]);
        replied = YES;
    }];
    assert(replied);
}

int main(void) {
    @autoreleasepool {
        AVSpeechRecognizer *speech = [AVSpeechRecognizer new];
        NSDictionary *cfg = @{@"asr_api_key":@" Bearer test "};
        NSData *wav = [NSData data];
        input = @"{\"text\":\"<|zh|>  正常  听写\"}";
        assert([[speech recognize:wav config:cfg][@"text"] isEqual:@"正常 听写"]);
        assert(calls == 1);
        input = @"{\"text\":\"翻译成英文，你好\"}";
        assert([[speech recognize:wav config:cfg][@"text"] isEqual:@"Hello"]);
        failAI = YES;
        assert([[speech recognize:wav config:cfg][@"text"] isEqual:@"翻译成英文，你好"]);
        input = @"{\"text\":null}";
        assert([[speech recognize:wav config:cfg][@"status"] isEqual:@"error"]);
        speech.cancelled = YES;
        [speech recognize:wav config:cfg];
        assert(calls == 6);

        dispatch_queue_t q = dispatch_queue_create("test", DISPATCH_QUEUE_SERIAL);
        AVDictationSession *s = [[AVDictationSession alloc] initWithQueue:q];
        dispatch_sync(q, ^{
            Expect(s, @"start", @"error");
            [s setEnabled:YES];
            Expect(s, @"stop", @"error");
            Expect(s, @"start", @"recording");
            Expect(s, @"start", @"error");
            __block int replies = 0;
            [s command:@"stop" reply:^(NSDictionary *r) {
                assert([r[@"error"] isEqual:@"Cancelled"]);
                replies++;
            }];
            Expect(s, @"cancel", @"cancelled");
            assert(replies == 1);
            Expect(s, @"start", @"recording");
            [s setEnabled:NO];
            Expect(s, @"start", @"error");
        });
    }
    return 0;
}
