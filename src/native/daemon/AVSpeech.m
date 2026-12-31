#import "AVSpeech.h"
#import "AirVoiceTlsClient.h"
#import "AppGeneratedConfig.h"

static NSString *Trim(id value) {
    return [value isKindOfClass:NSString.class] ?
        [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : @"";
}

static NSString *Option(NSDictionary *config, NSArray *keys, NSString *fallback) {
    for (NSString *key in keys) {
        NSString *value = Trim(config[key]);
        if (value.length) return value;
    }
    return fallback;
}

static NSString *Replace(NSString *text, NSString *pattern, NSString *replacement) {
    return [text stringByReplacingOccurrencesOfString:pattern withString:replacement
        options:NSRegularExpressionSearch range:NSMakeRange(0, text.length)];
}

static NSString *Prompt(NSString *text, NSDictionary *config) {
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

static NSDictionary *Post(AirVoiceTlsRequest *request, NSString *key, NSInteger timeout) {
    NSMutableDictionary *headers = [NSMutableDictionary dictionary];
    key = Replace(key, @"(?i)^Bearer\\s+", @"");
    if ([key rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location != NSNotFound) return nil;
    if (key.length) headers[@"Authorization"] = [@"Bearer " stringByAppendingString:key];
    if (request.bodyData) headers[@"Content-Type"] = @"application/json; charset=utf-8";
    request.method = @"POST";
    request.headers = headers;
    request.timeoutMs = timeout;
    request.caCertPath = [NSFileManager.defaultManager isReadableFileAtPath:@APP_CACERT_FILE]
        ? @APP_CACERT_FILE : @APP_BUNDLE_PATH "/daemon/cacert.pem";
    AirVoiceTlsResponse *response = [AirVoiceTlsClient executeRequest:request];
    if (!response.ok || response.status < 200 || response.status >= 300) {
        return @{@"failure":[NSString stringWithFormat:@"ASR HTTP %ld", (long)response.status]};
    }
    NSData *data = [response.bodyText dataUsingEncoding:NSUTF8StringEncoding];
    id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    if ([json isKindOfClass:NSDictionary.class]) return json;
    return json ? nil : @{@"text":response.bodyText ?: @""};
}

@implementation AVSpeech
- (NSDictionary *)recognize:(NSData *)wav config:(NSDictionary *)config {
    id limit = config[@"timeoutMs"] ?: config[@"timeout_ms"];
    NSInteger timeout = [limit isKindOfClass:NSNumber.class] ? [limit integerValue] : 0;
    timeout = timeout > 0 ? MIN(timeout, 15000) : 15000;
    AirVoiceTlsRequest *asr = [AirVoiceTlsRequest new];
    asr.url = Option(config, @[@"asrUrl",@"asr_url"], @"https://api.siliconflow.cn/v1/audio/transcriptions");
    NSString *key = Option(config, @[@"asrApiKey",@"asr_api_key",@"apiKey",@"api_key"], @"");
    if (!key.length && [[NSURL URLWithString:asr.url].host.lowercaseString hasPrefix:@"api.siliconflow."])
        return @{@"status":@"error", @"error":@"Missing asrApiKey"};
    asr.multipartFields = @{@"model":Option(config, @[@"asrModel",@"asr_model"], @"FunAudioLLM/SenseVoiceSmall")};
    asr.multipartFileData = wav;
    asr.multipartFieldName = @"file";
    asr.multipartFileName = @"speech.wav";
    asr.multipartMimeType = @"audio/wav";
    NSDictionary *result = self.cancelled ? nil : Post(asr, key, timeout);
    NSString *text = Trim(Replace(Replace(Trim(result[@"text"]), @"<\\|[^|>]+\\|>", @""), @"\\s+", @" "));
    if (!text.length) return @{@"status":@"error", @"error":Trim(result[@"failure"]).length ?
        Trim(result[@"failure"]) : @"No usable speech"};
    NSDictionary *plain = @{@"status":@"ok", @"mode":@"dictation", @"text":text};
    NSString *prompt = Prompt(text, config);
    if (!prompt.length || self.cancelled) return plain;

    AirVoiceTlsRequest *llm = [AirVoiceTlsRequest new];
    llm.url = Option(config, @[@"llmUrl",@"llm_url"], @"https://api.deepseek.com/chat/completions");
    // Never forward the ASR credential to another provider.
    NSString *llmKey = Option(config, @[@"llmApiKey",@"llm_api_key"], @"");
    NSURL *target = [NSURL URLWithString:llm.url];
    NSURL *source = [NSURL URLWithString:asr.url];
    if (!llmKey.length && [target.host isEqual:source.host] && [target.scheme isEqual:source.scheme] &&
        target.port.integerValue == source.port.integerValue)
        llmKey = key;
    NSDictionary *body = @{
        @"model":Option(config, @[@"llmModel",@"llm_model"], @"deepseek-chat"),
        @"stream":@NO,
        @"messages":@[
            @{@"role":@"system", @"content":Option(config, @[@"systemPrompt",@"system_prompt"], @"直接输出适合输入框的纯文本。")},
            @{@"role":@"user", @"content":prompt}
        ]
    };
    llm.bodyData = [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
    id choices = Post(llm, llmKey, timeout)[@"choices"];
    id first = [choices isKindOfClass:NSArray.class] ? [choices firstObject] : nil;
    if (![first isKindOfClass:NSDictionary.class]) return plain;
    id message = first[@"message"];
    NSString *answer = Trim([message isKindOfClass:NSDictionary.class] ? message[@"content"] : first[@"text"]);
    return answer.length ? @{@"status":@"ok", @"mode":@"assistant", @"text":answer} : plain;
}
@end
