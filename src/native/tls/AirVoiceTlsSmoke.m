#import <Foundation/Foundation.h>
#import "AirVoiceTlsClient.h"

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSString *url = argc > 1 ? [NSString stringWithUTF8String:argv[1]] : @"https://api.deepseek.com/models";
        NSString *caPath = argc > 2 ? [NSString stringWithUTF8String:argv[2]] : nil;

        AirVoiceTlsRequest *req = [[AirVoiceTlsRequest alloc] init];
        req.method = @"GET";
        req.url = url;
        req.caCertPath = caPath;
        req.timeoutMs = 15000;

        AirVoiceTlsResponse *resp = [AirVoiceTlsClient executeRequest:req];
        fprintf(stdout, "ok=%d status=%ld error=%s\n",
                resp.ok ? 1 : 0,
                (long)resp.status,
                resp.errorMessage ? [resp.errorMessage UTF8String] : "(none)");
        if (resp.bodyText.length > 0) {
            fprintf(stdout, "body=%s\n", [resp.bodyText UTF8String]);
        }
        return resp.errorMessage == nil ? 0 : 1;
    }
}
