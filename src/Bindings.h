#import <Cocoa/Cocoa.h>
@class GCExtendedGamepad;

typedef NS_ENUM(NSInteger, LVControl) {
    LVControlA, LVControlB, LVControlX, LVControlY, LVControlLStick, LVControlRStick,
    LVControlL, LVControlR, LVControlZL, LVControlZR, LVControlPlus, LVControlMinus,
    LVControlLeft, LVControlUp, LVControlRight, LVControlDown, LVControlHome,
    LVControlWalkLeft, LVControlWalkUp, LVControlWalkRight, LVControlWalkDown, LVControlCount,
};

typedef NS_ENUM(NSInteger, LVControlPreset) {
    LVControlPresetShooter = 0,
    LVControlPresetClassic = 1,
};

enum {
    LVControlButtonCount = LVControlHome + 1,
    LVKeyCount = 128,
    LVInputMouseLeft = 128,
    LVInputMouseRight = 129,
    LVInputMouseMiddle = 130,
    LVInputMouseSide1 = 131,
    LVInputMouseSide2 = 132,
    LVInputWheelUp = 133,
    LVInputWheelDown = 134,
    LVInputCodeCount = 135,
    LVMaxBindingsPerControl = 3,
    LVNoBinding = -1,
};

uint32_t LVPressedGamepadButtons(GCExtendedGamepad *pad);
NSString *LVControlLabel(LVControl control);
NSString *LVControlDescription(LVControl control);
NSString *LVGamepadButtonName(NSInteger button);
NSInteger LVGamepadButtonCount(void);
NSString *LVInputName(NSInteger inputCode);
NSString *LVKeyName(NSInteger keyCode);
NSInteger LVBindingKeyCode(unsigned short keyCode);
NSInteger LVBindingMouseCode(NSInteger buttonNumber);
NSEventModifierFlags LVBindingModifier(NSInteger keyCode);
BOOL LVIsMouseInput(NSInteger inputCode);

@interface LVBindings : NSObject <NSCopying>
@property(nonatomic) NSInteger mouseSensitivityPercent;
@property(nonatomic) NSInteger gamepadDeadzonePercent;
@property(nonatomic) BOOL invertMouseY;
@property(nonatomic) BOOL videoShortcutsWhileCaptured;

+ (instancetype)restore;
+ (instancetype)preset:(LVControlPreset)preset;
- (void)save;
- (void)applyPreset:(LVControlPreset)preset;

- (NSInteger)inputForControl:(LVControl)control slot:(NSInteger)slot;
- (NSArray<NSNumber *> *)boundInputsForControl:(LVControl)control;
// Assigns input to slot; if taken from another control, clears it there and returns that control (or LVNoBinding).
- (LVControl)assignInput:(NSInteger)input forControl:(LVControl)control slot:(NSInteger)slot;
- (void)clearInputSlot:(NSInteger)slot forControl:(LVControl)control;

- (NSInteger)keyForControl:(LVControl)control;
- (NSInteger)gamepadForControl:(LVControl)control;
- (void)assignKey:(NSInteger)key forControl:(LVControl)control;
- (void)assignGamepad:(NSInteger)button forControl:(LVControl)control;

- (BOOL)inputHeldForControl:(LVControl)control held:(const BOOL *)held;
- (uint32_t)activeButtonsForHeld:(const BOOL *)held;
- (uint32_t)buttonsForSingleInput:(NSInteger)input;
- (uint32_t)gamepadButtons:(uint32_t)pressed;
@end
