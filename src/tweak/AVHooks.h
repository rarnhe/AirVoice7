#pragma once
#import <UIKit/UIKit.h>
#import "AVProtocol.h"
@interface NSObject (AirVoicePrivateUIKitAndSB)
+ (instancetype)sharedInstance;
+ (instancetype)activeInstance;
- (id)model;
- (BOOL)isEditing;
- (id)icon;
- (void)setHighlighted:(BOOL)highlighted;
- (id)expectedIconForDisplayIdentifier:(NSString *)identifier;
- (NSString *)applicationBundleID;
- (NSString *)leafIdentifier;
- (void)reloadIconImagePurgingImageCache:(BOOL)purge;
- (void)insertText:(NSString *)text;
- (void)returnToKeyboard;
- (void)finishReturnToKeyboard;
- (id)delegate;
- (void)dictationConnectionSpeechRecordingWillBegin:(id)connection;
- (void)dictationConnectionSpeechRecordingDidBegin:(id)connection;
- (void)dictationConnectionSpeechRecordingDidEnd:(id)connection;
- (void)dictationConnectionSpeechRecordingDidCancel:(id)connection;
@end

dispatch_queue_t AirVoiceNetQueue(void);
void SyncNotifyStates(uint64_t val);
BOOL IsAirVoiceEnabled(void);
BOOL ReadDiskState(void);
BOOL IsTargetIcon(__unsafe_unretained id icon);
void RefreshSpringBoardIcon(void);
void ToggleInPlace(void);
void PlayDictationSound(int idx);
BOOL IsRecordingActive(void);
BOOL HandleAFStartSpeech(id conn, BOOL controlsReady);
void CancelBackgroundRecordingOnly(void);
BOOL AVHandleControl(id conn, unsigned tag);
