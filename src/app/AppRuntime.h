#ifndef APP_RUNTIME_H
#define APP_RUNTIME_H

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
static inline void AppInvokeVoid0(id target, NSString *selectorName) {
    if (!target || !selectorName) return;
    SEL sel = NSSelectorFromString(selectorName);
    if (![target respondsToSelector:sel]) return;
    IMP imp = [target methodForSelector:sel];
    void (*fn)(id, SEL) = (void (*)(id, SEL))imp;
    fn(target, sel);
}

#endif
