#import "AVSpeechInternal.h"

NSString *Option(NSDictionary *config, NSArray *keys, NSString *fallback) {
    for (NSString *key in keys) {
        NSString *value = Trim(config[key]);
        if (value.length) return value;
    }
    return fallback;
}
