#pragma once
#import <Foundation/Foundation.h>

void AVTrackInput(id input);
BOOL AVSameInput(id input);
void AVClearPlaceholder(BOOL inserting);
BOOL AVDeliverPhrases(id delegate, id connection, NSString *text, NSString *language);
void AVReportFailure(id delegate, id connection, BOOL recording);
