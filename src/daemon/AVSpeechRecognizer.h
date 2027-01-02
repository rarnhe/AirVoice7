#import <Foundation/Foundation.h>

@interface AVSpeechRecognizer : NSObject
@property (atomic) BOOL cancelled;
- (NSDictionary *)recognize:(NSData *)wav config:(NSDictionary *)config;
@end
