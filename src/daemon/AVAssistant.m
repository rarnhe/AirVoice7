#import "AVSpeechInternal.h"

NSDictionary *AVAssist(NSDictionary *config, NSString *prompt, NSString *key, NSURL *source,
                       NSInteger timeout, NSDictionary *plain) {
    AirVoiceTlsRequest *llm = [AirVoiceTlsRequest new];
    llm.url = Option(config, @[@"llmUrl",@"llm_url"], @"https://api.deepseek.com/chat/completions");
    // Never forward the ASR credential to another provider.
    NSString *llmKey = Option(config, @[@"llmApiKey",@"llm_api_key"], @"");
    NSURL *target = [NSURL URLWithString:llm.url];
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
