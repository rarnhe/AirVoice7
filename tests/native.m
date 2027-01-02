#import "AVSpeechRecognizer.h"
#import "AVSpeechInternal.h"
#import "AVDictationSession.h"
#import "AVAudioRecorder.h"
#import "AVHTTPClient.h"
#include <assert.h>
#import "AVSound.h"

static BOOL holdCue, capturing, shortAudio;
static int begins, ends, starts, stoppedCues;
static dispatch_block_t held;
void AVStopCue(void) { stoppedCues++; }
void AVPlayCue(BOOL begin, dispatch_queue_t queue, dispatch_block_t completion) {
    (void)queue;
    assert(!capturing);
    if (begin) {
        begins++;
        if (holdCue) held = [completion copy];
        else completion();
    } else {
        assert(!completion);
        ends++;
    }
}

static NSString *input;
static BOOL failAI;
static int calls;
static NSString *lastLlmUrl;
static NSString *lastLlmAuth;
static NSString *lastLlmModel;
static NSArray *lastLlmMessages;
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
        lastLlmUrl = req.url;
        lastLlmAuth = req.headers[@"Authorization"];
        NSDictionary *body = req.bodyData ? [NSJSONSerialization JSONObjectWithData:req.bodyData options:0 error:NULL] : nil;
        lastLlmModel = body[@"model"];
        lastLlmMessages = body[@"messages"];
        assert(req.bodyData.length);
        r.ok = !failAI;
        r.bodyText = @"{\"choices\":[{\"message\":{\"content\":\" Hello \"}}]}";
    }
    return r;
}
@end

@implementation AV7AudioRecorder
+ (instancetype)sharedRecorder { return [self new]; }
- (BOOL)prepareAudioSession:(NSError **)error { return YES; }
- (void)releaseIdleAudioSession {}
- (BOOL)startRecording:(NSError **)error { assert(!capturing); starts++; capturing = YES; return YES; }
- (void)cancelRecording { capturing = NO; }
- (BOOL)isRecording { return NO; }
- (NSData *)stopRecordingWithDurationMs:(NSUInteger *)duration error:(NSError **)error {
    assert(capturing);
    capturing = NO;
    if (shortAudio) return nil;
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
        // Test BOM + trailing comma config.json parsing
        NSMutableData *bomJson = [NSMutableData dataWithBytes:"\xEF\xBB\xBF" length:3];
        [bomJson appendData:[@"{\"asrUrl\":\"https://api.siliconflow.cn/v1/audio/transcriptions\",\"llmUrl\":\"https://api.deepseek.com\",\"llmModel\":\"deepseek-flash\",}"
                             dataUsingEncoding:NSUTF8StringEncoding]];
        NSDictionary *parsedCfg = AVParseConfigJsonData(bomJson);
        assert([parsedCfg isKindOfClass:NSDictionary.class]);
        assert([parsedCfg[@"llmModel"] isEqual:@"deepseek-flash"]);

        AVSpeechRecognizer *speech = [AVSpeechRecognizer new];
        NSDictionary *cfg = @{@"asr_api_key":@" Bearer test "};
        NSData *wav = [NSData data];

        // Keyboard dictation: pure ASR, no LLM even with former wake prefixes
        input = @"{\"text\":\"<|zh|>  正常  听写\"}";
        NSDictionary *r1 = [speech recognize:wav config:cfg];
        assert([r1[@"mode"] isEqual:@"dictation"]);
        assert([r1[@"text"] isEqual:@"正常 听写"]);
        assert(calls == 1);

        input = @"{\"text\":\"翻译成英文，你好\"}";
        NSDictionary *r2 = [speech recognize:wav config:cfg];
        assert([r2[@"mode"] isEqual:@"dictation"]);
        assert([r2[@"text"] isEqual:@"翻译成英文，你好"]);
        assert(calls == 2); // Only 1 ASR call, 0 LLM calls

        // Assistant with empty cross-domain llmApiKey: must NOT send unauthenticated LLM request
        NSURL *asrUrl = [NSURL URLWithString:@"https://api.siliconflow.cn/v1/audio/transcriptions"];
        NSDictionary *plain = @{@"status":@"ok", @"mode":@"assistant", @"text":@"翻译成英文，你好"};
        NSDictionary *rNoKey = AVAssist(cfg, @"翻译成英文，你好", nil, @"Bearer test", asrUrl, 15000, plain);
        assert([rNoKey[@"status"] isEqual:@"ok"]);
        assert([rNoKey[@"text"] isEqual:@"翻译成英文，你好"]);
        assert(calls == 2);

        // Assistant with DeepSeek base URL + default deepseek-flash + multi-turn history
        NSDictionary *llmCfg = @{
            @"asr_api_key":@" Bearer test ",
            @"llmUrl":@"https://api.deepseek.com",
            @"llmApiKey":@" Bearer ds-key "
        };
        NSArray *history = @[
            @{@"role":@"user", @"content":@"上一句"},
            @{@"role":@"assistant", @"content":@"上一答"}
        ];
        NSDictionary *rAssist = AVAssist(llmCfg, @"翻译成英文，你好", history, @"Bearer test", asrUrl, 15000, plain);
        assert([rAssist[@"status"] isEqual:@"ok"]);
        assert([rAssist[@"text"] isEqual:@"Hello"]);
        assert([lastLlmUrl isEqual:@"https://api.deepseek.com/chat/completions"]);
        assert([lastLlmModel isEqual:@"deepseek-flash"]);
        assert([lastLlmAuth isEqual:@"Bearer ds-key"]);
        assert(lastLlmMessages.count == 4);
        assert([lastLlmMessages[1][@"content"] isEqual:@"上一句"]);
        assert([lastLlmMessages[2][@"content"] isEqual:@"上一答"]);
        assert([lastLlmMessages[3][@"content"] isEqual:@"翻译成英文，你好"]);
        assert(calls == 3);

        // Same-domain asrApiKey reuse & /v1/ -> /v1/chat/completions normalization
        NSDictionary *sfCfg = @{
            @"asrUrl":@"https://api.siliconflow.cn/v1/audio/transcriptions",
            @"asrApiKey":@" Bearer test ",
            @"llmUrl":@"https://api.siliconflow.cn/v1/"
        };
        NSDictionary *rSf = AVAssist(sfCfg, @"你好", nil, @"Bearer test", asrUrl, 15000, plain);
        assert([rSf[@"text"] isEqual:@"Hello"]);
        assert([lastLlmUrl isEqual:@"https://api.siliconflow.cn/v1/chat/completions"]);
        assert([lastLlmAuth isEqual:@"Bearer test"]);
        assert(calls == 4);

        // Already ending with /chat/completions must not double-append
        NSDictionary *oaCfg = @{
            @"asrApiKey":@" Bearer test ",
            @"llmUrl":@"https://api.openai.com/v1/chat/completions/",
            @"llmApiKey":@"sk-oa"
        };
        AVAssist(oaCfg, @"你好", nil, @"Bearer test", asrUrl, 15000, plain);
        assert([lastLlmUrl isEqual:@"https://api.openai.com/v1/chat/completions"]);
        assert(calls == 5);

        // LLM failure graceful fallback
        failAI = YES;
        NSDictionary *rFail = AVAssist(llmCfg, @"翻译成英文，你好", nil, @"Bearer test", asrUrl, 15000, plain);
        assert([rFail[@"status"] isEqual:@"ok"]);
        assert([rFail[@"text"] isEqual:@"翻译成英文，你好"]);
        failAI = NO;
        assert(calls == 6);

        input = @"{\"text\":null}";
        assert([[speech recognize:wav config:cfg][@"status"] isEqual:@"error"]);
        speech.cancelled = YES;
        [speech recognize:wav config:cfg];
        assert(calls == 7);

        dispatch_queue_t q = dispatch_queue_create("test", DISPATCH_QUEUE_SERIAL);
        AVDictationSession *s = [[AVDictationSession alloc] initWithQueue:q];
        dispatch_sync(q, ^{
            Expect(s, @"start", @"error");
            [s setEnabled:YES];
            Expect(s, @"stop", @"error");
            assert(!begins && !ends);
            holdCue = YES;
            __block int cancelled = 0;
            [s command:@"start" reply:^(NSDictionary *r) {
                assert([r[@"error"] isEqual:@"Cancelled"]);
                cancelled++;
            }];
            assert(begins == 1 && !starts);
            [s command:@"health" reply:^(NSDictionary *r) { assert([r[@"mode"] isEqual:@"starting"]); }];
            Expect(s, @"start", @"error");
            Expect(s, @"cancel", @"cancelled");
            assert(cancelled == 1 && stoppedCues == 1 && !ends);
            dispatch_block_t stale = held;
            [s command:@"start" reply:^(NSDictionary *r) { assert([r[@"status"] isEqual:@"recording"]); }];
            stale();
            assert(!starts && begins == 2);
            held();
            held();
            assert(starts == 1 && capturing);
            held = nil;
            holdCue = NO;
            shortAudio = YES;
            Expect(s, @"stop", @"error");
            assert(ends == 1 && !capturing);
            shortAudio = NO;
            Expect(s, @"start", @"recording");
            Expect(s, @"start", @"error");
            __block int replies = 0;
            [s command:@"stop" reply:^(NSDictionary *r) {
                assert([r[@"error"] isEqual:@"Cancelled"]);
                replies++;
            }];
            Expect(s, @"cancel", @"cancelled");
            assert(replies == 1 && ends == 2 && !capturing);

            Expect(s, @"start", @"recording");
            [s setEnabled:NO];
            assert(!capturing && ends == 2 && starts == 3);
            Expect(s, @"start", @"error");
        });

        // Async stop completion check (handles missing/invalid config.json cleanly without deadlock)
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        dispatch_async(q, ^{
            [s setEnabled:YES];
            Expect(s, @"start", @"recording");
            [s command:@"stop" reply:^(NSDictionary *r) {
                assert([r[@"status"] isEqual:@"error"] || [r[@"status"] isEqual:@"ok"]);
                dispatch_semaphore_signal(sem);
            }];
        });
        assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0);
    }
    return 0;
}
