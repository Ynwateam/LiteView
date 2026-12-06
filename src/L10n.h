#pragma once
#import <Foundation/Foundation.h>

static inline BOOL LVIsRussian(void) {
    static BOOL isRu = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *lang = [NSLocale preferredLanguages].firstObject ?: @"en";
        isRu = [lang hasPrefix:@"ru"];
    });
    return isRu;
}

#define LVL(en, ru) (LVIsRussian() ? (ru) : (en))
