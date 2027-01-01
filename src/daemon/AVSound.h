#pragma once
#import <Foundation/Foundation.h>

// All calls and completions run on the daemon's serial audio control queue.
void AVPlayCue(BOOL begin, dispatch_queue_t queue, dispatch_block_t completion);
void AVStopCue(void);
