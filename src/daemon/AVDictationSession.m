#import "AVDictationSession.h"
#import "AVSpeechRecognizer.h"
#import "AVAudioRecorder.h"
#import "AVConstants.h"

static NSDictionary *Failure(NSString *message) {
    return @{@"status":@"error", @"error":message ?: @"Audio error"};
}

@implementation AVDictationSession {
    dispatch_queue_t _control;
    NSOperationQueue *_network;
    BOOL _enabled;
    BOOL _recording;
    AVSpeechRecognizer *_active;
    AVReply _pending;
}

- (instancetype)initWithQueue:(dispatch_queue_t)queue {
    if ((self = [super init])) {
        _control = queue;
        _network = [NSOperationQueue new];
        _network.maxConcurrentOperationCount = 2;
    }
    return self;
}

- (void)finish:(NSDictionary *)result {
    AVReply callback = _pending;
    _pending = nil;
    _active = nil;
    if (callback) callback(result);
}

- (void)cancel {
    _active.cancelled = YES;
    if (_recording) [[AV7AudioRecorder sharedRecorder] cancelRecording];
    _recording = NO;
    [self finish:Failure(@"Cancelled")];
}

- (void)setEnabled:(BOOL)enabled {
    _enabled = enabled;
    if (!enabled) [self cancel];
}

- (void)command:(NSString *)command reply:(AVReply)reply {
    AV7AudioRecorder *audio = [AV7AudioRecorder sharedRecorder];
    if ([command isEqual:@"health"]) {
        reply(@{@"status":@"ok", @"enabled":@(_enabled),
                @"mode":_recording ? @"recording" : (_active ? @"processing" : @"idle")});
        return;
    }
    if ([command isEqual:@"cancel"]) {
        [self cancel];
        reply(@{@"status":@"cancelled"});
        return;
    }
    if (!_enabled) return reply(Failure(@"AirVoice7 is OFF"));
    NSError *error = nil;
    if ([command isEqual:@"start"]) {
        if (_active || _network.operationCount >= 2) return reply(Failure(@"Busy"));
        _recording = [audio startRecording:&error];
        if (_recording) {
            AVSpeechRecognizer *token = [AVSpeechRecognizer new];
            _active = token;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_SEC), _control, ^{
                if (self->_active == token && self->_recording) [self cancel];
            });
            reply(@{@"status":@"recording"});
        } else reply(Failure(error.localizedDescription));
        return;
    }
    if (![command isEqual:@"stop"] || !_recording) return reply(Failure(@"Not recording"));
    _recording = NO;
    NSUInteger duration = 0;
    NSData *wav = [audio stopRecordingWithDurationMs:&duration error:&error];
    AVSpeechRecognizer *job = _active;
    _pending = [reply copy];
    if (wav.length <= 44) return [self finish:Failure(error.localizedDescription)];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 32 * NSEC_PER_SEC), _control, ^{
        if (self->_active == job) {
            job.cancelled = YES;
            [self finish:Failure(@"Recognition timed out")];
        }
    });
    [_network addOperationWithBlock:^{
        if (job.cancelled) return;
        NSData *data = [NSData dataWithContentsOfFile:@APP_CONFIG_FILE];
        id cfg = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        NSDictionary *result = [cfg isKindOfClass:NSDictionary.class] ?
            [job recognize:wav config:cfg] : Failure(@"Invalid config.json");
        dispatch_async(self->_control, ^{
            if (self->_active == job) [self finish:result];
        });
    }];
}
@end
