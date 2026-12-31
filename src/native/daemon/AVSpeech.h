#import <Foundation/Foundation.h>

@interface AVSpeech : NSObject
@property (atomic) BOOL cancelled;
- (NSDictionary *)recognize:(NSData *)wav config:(NSDictionary *)config;
@end
