#import <Foundation/Foundation.h>
#include <stdio.h>
#include <AudioToolbox/AudioToolbox.h>
#include <unistd.h>
#include <stdio.h>
static SystemSoundID gDictSounds[3] = {0, 0, 0};
__attribute__((noinline))
static void SoundDone(SystemSoundID sound, void *unused) {
    NSLog(@"[AVT] sound complete %u", (unsigned)sound);
}

void PlayDictationSound(int idx) {
    static const char * const kCafs[3] = { "jbl_begin.caf", "jbl_confirm.caf", "jbl_cancel.caf" };
    static const SystemSoundID kFallbacks[3] = { 1110, 1111, 1112 };
    if (!gDictSounds[idx]) {
        OSStatus status = -1;
        char path[80];
        int n = snprintf(path, sizeof(path), "/System/Library/Audio/UISounds/%s", kCafs[idx]);
        if (n > 0 && n < (int)sizeof(path) && access(path, R_OK) == 0) {
            CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)n, false);
            if (url) {
                status = AudioServicesCreateSystemSoundID(url, &gDictSounds[idx]);
                CFRelease(url);
            }
        }
        if (status) gDictSounds[idx] = kFallbacks[idx];
        OSStatus cb = AudioServicesAddSystemSoundCompletion(gDictSounds[idx],
            CFRunLoopGetMain(), NULL, SoundDone, NULL);
        NSLog(@"[AVT] sound %d create=%d callback=%d", idx, (int)status, (int)cb);
    }
    NSLog(@"[AVT] play %u", (unsigned)gDictSounds[idx]);
    AudioServicesPlaySystemSound(gDictSounds[idx]);
}
