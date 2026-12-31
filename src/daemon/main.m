#import "AVService.h"
#include <signal.h>
int main(int argc, char *argv[]) {
    (void)argc;
    (void)argv;
    signal(SIGPIPE, SIG_IGN);

    @autoreleasepool {
        return AVRunService();
    }
}

__asm__(
    ".section __TEXT,__info_plist\n"
    ".globl _kAirVoiceEmbeddedInfoPlist\n"
    ".no_dead_strip _kAirVoiceEmbeddedInfoPlist\n"
    "_kAirVoiceEmbeddedInfoPlist:\n"
    ".incbin \"Info.plist\"\n"
    ".text\n"
);
