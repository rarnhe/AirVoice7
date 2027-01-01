#include <string.h>
#include <TargetConditionals.h>
#import "AVResult.h"
#import <objc/runtime.h>
#if TARGET_OS_IPHONE
#import <substrate.h>
#else
extern void MSHookMessageEx(Class, SEL, IMP, IMP *);
#endif

// iOS 7 private methods can vary by build. Validate the whole object ABI
// before calling any implementation, not just the selector spelling.
static BOOL Matches(Method m, char result, const char *args) {
    if (!m || method_getNumberOfArguments(m) != strlen(args) + 2) return NO;
    char type[32];
    method_getReturnType(m, type, sizeof(type));
    if (*type != result) return NO;
    for (unsigned i = 0; args[i]; ++i) {
        method_getArgumentType(m, i + 2, type, sizeof(type));
        if (args[i] == 'B' ? (*type != 'B' && *type != 'c') : *type != args[i]) return NO;
    }
    return YES;
}

static IMP Checked(id target, SEL sel, const char *args) {
    Method m = class_getInstanceMethod(object_getClass(target), sel);
    if (target) NSLog(@"[AVT] runtime %s %s %s", object_getClassName(target), sel_getName(sel),
                      m ? method_getTypeEncoding(m) : "missing");
    if (!Matches(m, 'v', args)) return NULL;
    return method_getImplementation(m);
}

void AVReportFailure(id delegate, id connection, BOOL recording) {
    SEL sel = NSSelectorFromString(recording ? @"dictationConnection:speechRecordingDidFail:" :
                                  @"dictationConnection:speechRecognitionDidFail:");
    IMP callback = Checked(delegate, sel, "@@");
    if (!callback) {
        sel = NSSelectorFromString(@"dictationConnection:didFailWithError:");
        callback = Checked(delegate, sel, "@@");
    }
    if (callback) ((void (*)(id, SEL, id, id))callback)(delegate, sel, connection,
        [NSError errorWithDomain:@"AirVoice7" code:1 userInfo:nil]);
}

// Observe the optional UITextInput pair only on the selected editor class.
// Never create a placeholder ourselves or remove another client's token.
static __weak id editor;
static BOOL hadEditor;
static BOOL tracking;
static __weak id removedOwner;
static __weak id removedToken;
static id placeholder;
static char installed;

BOOL AVSameInput(id input) {
    return tracking && (hadEditor ? input && editor == input : !input);
}

void AVTrackInput(id input) {
    editor = input;
    hadEditor = input != nil;
    tracking = YES;
    placeholder = nil;
    Class cls = object_getClass(input);
    if (!cls || objc_getAssociatedObject(cls, &installed)) return;
    SEL add = NSSelectorFromString(@"insertDictationResultPlaceholder");
    SEL remove = NSSelectorFromString(@"removeDictationResultPlaceholder:willInsertResult:");
    if (!Matches(class_getInstanceMethod(cls, add), '@', "") ||
        !Matches(class_getInstanceMethod(cls, remove), 'v', "@B")) return;

    __block IMP originalAdd = NULL, originalRemove = NULL;
    IMP observeAdd = imp_implementationWithBlock(^id(id owner) {
        id token = ((id (*)(id, SEL))originalAdd)(owner, add);
        if ([NSThread isMainThread]) {
            if (owner == removedOwner && token == removedToken) removedToken = nil;
            if (tracking && owner == editor) placeholder = token;
        }
        return token;
    });
    IMP observeRemove = imp_implementationWithBlock(^(id owner, id token, BOOL inserting) {
        if ([NSThread isMainThread] && token) {
            if (owner == removedOwner && token == removedToken) return;
            if (tracking && owner == editor && token == placeholder) {
                // Claim the token before UIKit can synchronously re-enter.
                removedOwner = owner;
                removedToken = token;
                placeholder = nil;
            }
        }
        ((void (*)(id, SEL, id, BOOL))originalRemove)(owner, remove, token, inserting);
    });
    MSHookMessageEx(cls, remove, observeRemove, &originalRemove);
    MSHookMessageEx(cls, add, observeAdd, &originalAdd);
    objc_setAssociatedObject(cls, &installed, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void AVClearPlaceholder(BOOL inserting) {
    id owner = editor;
    id token = placeholder;
    if (!token || !owner) return;
    SEL sel = NSSelectorFromString(@"removeDictationResultPlaceholder:willInsertResult:");
    IMP remove = Checked(owner, sel, "@B");
    if (remove) ((void (*)(id, SEL, id, BOOL))remove)(owner, sel, token, inserting);
}

void AVReleaseInput(void) {
    tracking = NO;
    placeholder = nil;
    editor = nil;
    hadEditor = NO;
}
