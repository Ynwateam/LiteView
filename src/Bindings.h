#import <Cocoa/Cocoa.h>
@class GCExtendedGamepad;

typedef NS_ENUM(NSInteger, LVControl) {
    LVControlA, LVControlB, LVControlX, LVControlY, LVControlLStick, LVControlRStick,
    LVControlL, LVControlR, LVControlZL, LVControlZR, LVControlPlus, LVControlMinus,
    LVControlLeft, LVControlUp, LVControlRight, LVControlDown, LVControlHome,
    LVControlWalkLeft, LVControlWalkUp, LVControlWalkRight, LVControlWalkDown, LVControlCount,
};

enum { LVControlButtonCount = LVControlHome + 1, LVKeyCount = 128, LVNoBinding = -1 };

uint32_t LVPressedGamepadButtons(GCExtendedGamepad *pad);
NSString *LVControlLabel(LVControl control);
NSString *LVGamepadButtonName(NSInteger button);
NSInteger LVGamepadButtonCount(void);
NSString *LVKeyName(NSInteger keyCode);
NSString *LVMouseBindingName(LVControl control);
NSInteger LVBindingKeyCode(unsigned short keyCode);
NSEventModifierFlags LVBindingModifier(NSInteger keyCode);

@interface LVBindings : NSObject <NSCopying>
+ (instancetype)restore;
- (void)save;
- (NSInteger)keyForControl:(LVControl)control;
- (NSInteger)gamepadForControl:(LVControl)control;
- (void)assignKey:(NSInteger)key forControl:(LVControl)control;
- (void)assignGamepad:(NSInteger)button forControl:(LVControl)control;
- (BOOL)keyHeldForControl:(LVControl)control keys:(const BOOL *)keys;
- (uint32_t)keyboardButtons:(const BOOL *)keys;
- (uint32_t)gamepadButtons:(uint32_t)pressed;
@end
