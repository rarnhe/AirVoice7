#pragma once
#import <Foundation/Foundation.h>
#define AW_ORIGIN @"http://127.0.0.1:8080"
NSString *AWRoute(NSURL *url);
NSURL *AWTarget(NSString *path);
NSString *AWReader(NSData *data, NSURL *base);
BOOL AWLANAllowed(NSURL *url);
NSData *AWLoad(NSURL *url, BOOL local, NSString **mime);
NSData *AWChat(NSData *input);
void AWHandleClient(int fd, BOOL local, NSString *host, NSString *session, NSString **command);
