#import "AVSound.h"
#import "AVAudioRecorder.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>

// The recorder owns one PlayAndRecord session across both cues and capture.
// All player state, including the generation fence, belongs to the control queue.
static AVAudioPlayer *player;
static NSUInteger generation;

static void ClearPlayer(void) {
    ++generation;
    [player stop];
    player = nil;
}

void AVStopCue(void) {
    ClearPlayer();
    [[AV7AudioRecorder sharedRecorder] releaseIdleAudioSession];
}

static void FinishCue(dispatch_block_t completion) {
    if (completion) {
        ClearPlayer();
        completion(); // start capture on the already active route
    } else AVStopCue();
}

static void SystemCue(BOOL begin, dispatch_queue_t queue, dispatch_block_t completion) {
    ClearPlayer();
    NSUInteger token = generation;
    NSLog(@"[AVT] cue fallback begin=%d", begin);
    AudioServicesPlaySystemSound(begin ? 1113 : 1114);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 350 * NSEC_PER_MSEC), queue, ^{
        if (token == generation) FinishCue(completion);
    });
}

// dispatch_main does not pump an NSRunLoop. Allow startup latency, but never
// let a stalled player keep the microphone or the next session waiting.
static void CheckCue(NSUInteger token, dispatch_queue_t queue, unsigned tick,
                     BOOL advanced, dispatch_block_t completion) {
    if (token != generation) return;
    NSTimeInterval position = player.currentTime;
    advanced = advanced || position > 0;
    if (tick < 40 && (player.playing || (!advanced && tick < 5))) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC), queue, ^{
            CheckCue(token, queue, tick + 1, advanced, completion);
        });
        return;
    }
    NSLog(@"[AVT] cue finished progress=%.3f advanced=%d timeout=%d", position, advanced, tick >= 40);
    if (!advanced) SystemCue(completion != nil, queue, completion);
    else FinishCue(completion);
}

void AVPlayCue(BOOL begin, dispatch_queue_t queue, dispatch_block_t completion) {
    ClearPlayer();
    NSUInteger token = generation;
    NSError *error = nil;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    if ([[AV7AudioRecorder sharedRecorder] prepareAudioSession:&error]) {
        NSLog(@"[AVT] cue begin=%d category=%@ outputs=%@ volume=%.2f", begin, session.category,
              [session.currentRoute.outputs valueForKey:@"portType"], session.outputVolume);
        NSArray *names = begin ? @[@"jbl_begin", @"begin_record"] : @[@"jbl_confirm", @"end_record"];
        for (NSString *name in names) {
            NSString *file = [NSString stringWithFormat:@"/System/Library/Audio/UISounds/%@.caf", name];
            player = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:file] error:&error];
            if (player && [player prepareToPlay] && [player play]) {
                NSLog(@"[AVT] cue %@ duration=%.3f", name, player.duration);
                CheckCue(token, queue, 0, NO, completion);
                return;
            }
            NSLog(@"[AVT] cue %@ failed error=%@", name, error);
            player = nil;
        }
    } else NSLog(@"[AVT] cue session error=%@", error);
    SystemCue(begin, queue, completion);
}
