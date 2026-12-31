#import "AVSound.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>

// Only airvoice7d owns this audio session. Never reconfigure the host app.
static AVAudioPlayer *player;
static NSUInteger generation;
static BOOL active;

void AVStopCue(void) {
    ++generation;
    [player stop];
    player = nil;
    if (active) {
        [[AVAudioSession sharedInstance] setActive:NO error:NULL];
        active = NO;
    }
}

// dispatch_main does not pump an NSRunLoop. Check the player's real state on
// the control queue and cap the wait even if the audio route disappears.
static void CheckCue(NSUInteger token, dispatch_queue_t queue, unsigned remaining,
                     dispatch_block_t completion) {
    if (token != generation) return;
    if (player.playing && remaining) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC), queue, ^{
            CheckCue(token, queue, remaining - 1, completion);
        });
        return;
    }
    NSLog(@"[AVT] cue finished timeout=%d", remaining == 0);
    AVStopCue();
    if (completion) completion();
}

void AVPlayCue(BOOL begin, dispatch_queue_t queue, dispatch_block_t completion) {
    AVStopCue();
    NSUInteger token = generation;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *error = nil;
    // Ambient mixes with other audio and honors the system mute switch.
    active = [session setCategory:AVAudioSessionCategoryAmbient error:&error] &&
             [session setActive:YES error:&error];
    NSArray *names = begin ? @[@"jbl_begin", @"begin_record"] : @[@"jbl_confirm", @"end_record"];
    if (active) {
        for (NSString *name in names) {
            NSString *file = [NSString stringWithFormat:@"/System/Library/Audio/UISounds/%@.caf", name];
            player = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:file] error:&error];
            if (player && [player prepareToPlay] && [player play]) {
                NSLog(@"[AVT] cue %@ playing duration=%.3f volume=%.2f", name, player.duration, session.outputVolume);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC), queue, ^{
                    CheckCue(token, queue, 39, completion);
                });
                return;
            }
            player = nil;
        }
    }
    // Playback failure must not disable dictation. Use the system recording
    // cue and give it a brief interval before taking the microphone.
    NSLog(@"[AVT] cue fallback begin=%d error=%@", begin, error);
    AVStopCue();
    NSUInteger fallback = generation;
    AudioServicesPlaySystemSound(begin ? 1113 : 1114);
    if (completion) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 350 * NSEC_PER_MSEC), queue, ^{
            if (generation == fallback) completion();
        });
    }
}
