#pragma once
#import <Foundation/Foundation.h>

void AVTrackInput(id input);
BOOL AVSameInput(id input);
void AVClearPlaceholder(void);
void AVEndNativeWait(id delegate, id connection, unsigned long long epoch);
void AVReleaseInput(void);
void AVReportFailure(id delegate, id connection, BOOL recording);
