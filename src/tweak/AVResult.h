#pragma once
#import <Foundation/Foundation.h>

void AVTrackInput(id input);
BOOL AVSameInput(id input);
void AVClearPlaceholder(BOOL inserting);
void AVReleaseInput(void);
void AVReportFailure(id delegate, id connection, BOOL recording);
