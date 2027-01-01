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

// The daemon has already finished. Close only UIKit's outstanding request:
// insertText: supplies plain text, never a native recognition result.
static int Running(Class cls) {
    SEL sel = NSSelectorFromString(@"isRunning");
    Method m = class_getClassMethod(cls, sel);
    if (!Matches(m, 'B', "") && !Matches(m, 'c', "")) return -1;
    return ((BOOL (*)(id, SEL))method_getImplementation(m))(cls, sel) ? 1 : 0;
}

static id ReadObject(id target, NSString *name) {
    SEL sel = NSSelectorFromString(name);
    Method m = class_getInstanceMethod(object_getClass(target), sel);
    if (!Matches(m, '@', "")) return nil;
    return ((id (*)(id, SEL))method_getImplementation(m))(target, sel);
}

void AVEndNativeWait(id delegate, id connection, unsigned long long epoch) {
    Class cls = NSClassFromString(@"UIDictationController");
    id bound = [delegate isKindOfClass:cls] ? ReadObject(delegate, @"connection") : nil;
    if (bound && bound != connection) {
        NSLog(@"[AVT] NATIVE_WAIT_SKIP session=%llu reason=connection_changed", epoch);
        return;
    }
    SEL done = NSSelectorFromString(@"dictationConnectionSpeechRecordingDidCancel:");
    IMP notify = Checked(delegate, done, "@");
    if (notify) ((void (*)(id, SEL, id))notify)(delegate, done, connection);

    // Some builds distinguish cancellation during recording from cancellation
    // during recognition. Never dismiss a different controller or connection.
    int running = Running(cls);
    BOOL fallback = NO;
    if (running != 0 && delegate && ReadObject(cls, @"activeInstance") == delegate &&
        ReadObject(delegate, @"connection") == connection) {
        SEL cancel = NSSelectorFromString(@"cancelDictation");
        IMP stop = Checked(delegate, cancel, "");
        if (stop) {
            fallback = YES;
            ((void (*)(id, SEL))stop)(delegate, cancel);
            running = Running(cls);
        }
    }
    NSLog(@"[AVT] NATIVE_WAIT_END session=%llu notified=%d fallback=%d running=%d",
          epoch, notify != NULL, fallback, running);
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

void AVClearPlaceholder(void) {
    id owner = editor;
    id token = placeholder;
    if (!token || !owner) return;
    SEL sel = NSSelectorFromString(@"removeDictationResultPlaceholder:willInsertResult:");
    IMP remove = Checked(owner, sel, "@B");
    if (remove) ((void (*)(id, SEL, id, BOOL))remove)(owner, sel, token, NO);
}

void AVReleaseInput(void) {
    tracking = NO;
    placeholder = nil;
    editor = nil;
    hadEditor = NO;
}
