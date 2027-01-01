#import "AVSpeechInternal.h"

NSString *Trim(id value) {
    return [value isKindOfClass:NSString.class] ?
        [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : @"";
}

NSString *Replace(NSString *text, NSString *pattern, NSString *replacement) {
    return [text stringByReplacingOccurrencesOfString:pattern withString:replacement
        options:NSRegularExpressionSearch range:NSMakeRange(0, text.length)];
}

NSString *Prompt(NSString *text, NSDictionary *config) {
    id prefixes = config[@"wakePrefixes"] ?: config[@"wake_prefixes"];
    NSMutableArray *words = [NSMutableArray array];
    if ([prefixes isKindOfClass:NSArray.class]) {
        for (id item in prefixes) if (Trim(item).length) [words addObject:Trim(item)];
    }
    if (!words.count) [words addObjectsFromArray:@[@"问一下", @"翻译成英文", @"翻译成中文", @"润色"]];
    for (NSString *word in words) {
        if (![text hasPrefix:word]) continue;
        NSString *rest = Replace([text substringFromIndex:word.length], @"^[\\s,，:：、。!！?？-]+", @"");
        if (!rest.length) rest = text;
        if ([word hasPrefix:@"翻译成英文"]) return [@"仅输出英文译文：\n" stringByAppendingString:rest];
        if ([word hasPrefix:@"翻译成中文"]) return [@"仅输出中文译文：\n" stringByAppendingString:rest];
        if ([word hasPrefix:@"润色"]) return [@"仅输出润色后的文本：\n" stringByAppendingString:rest];
        return rest;
    }
    return nil;
}
