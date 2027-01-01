#import <Foundation/Foundation.h>
typedef void (^AVReply)(NSDictionary *result);

// Invoke on the serial control queue. Only network work leaves that queue.
@interface AVDictationSession : NSObject
- (instancetype)initWithQueue:(dispatch_queue_t)queue;
- (void)setEnabled:(BOOL)enabled;
- (void)command:(NSString *)command reply:(AVReply)reply;
@end
