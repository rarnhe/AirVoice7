#import <Foundation/Foundation.h>

extern NSString * const AirVoiceAudioRecorderErrorDomain;

@interface AirVoiceAudioRecorder : NSObject
+ (instancetype)sharedRecorder;
@property (nonatomic, readonly, getter=isRecording) BOOL recording;
- (BOOL)startRecording:(NSError **)outError;
- (NSData *)stopRecordingWithDurationMs:(NSUInteger *)outDurationMs error:(NSError **)outError;
- (void)cancelRecording;
// 纯内存 RIFF/WAV 封装辅助函数（便于单元测试校验 44 字节 WAV 头）
+ (NSData *)buildWavDataFromPcmBytes:(const void *)pcmBytes length:(NSUInteger)pcmLength sampleRate:(uint32_t)sampleRate;
@end
