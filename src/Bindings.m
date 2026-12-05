#import "Bindings.h"
#import <Carbon/Carbon.h>
#import <GameController/GameController.h>
#include "../shared/InputReport.h"

static NSString *const LVBindingsKey = @"controlBindingsV1";

uint32_t LVPressedGamepadButtons(GCExtendedGamepad *pad) {
    const BOOL values[] = {
        pad.buttonA.pressed, pad.buttonB.pressed, pad.buttonX.pressed, pad.buttonY.pressed,
        pad.leftThumbstickButton.pressed, pad.rightThumbstickButton.pressed,
        pad.leftShoulder.pressed, pad.rightShoulder.pressed,
        pad.leftTrigger.value >= 0.3f, pad.rightTrigger.value >= 0.3f,
        pad.buttonMenu.pressed, pad.buttonOptions.pressed,
        pad.dpad.left.pressed, pad.dpad.up.pressed, pad.dpad.right.pressed, pad.dpad.down.pressed,
        pad.buttonHome.pressed,
    };
    _Static_assert(sizeof(values) / sizeof(values[0]) == LVControlButtonCount, "Physical buttons");
    uint32_t mask = 0;
    for (unsigned i = 0; i < LVControlButtonCount; ++i)
        if (values[i]) mask |= 1u << i;
    return mask;
}

NSString *LVGamepadButtonName(NSInteger button) {
    static NSString *const names[LVControlButtonCount] = {
        @"Нижняя · A / ×", @"Правая · B / ○", @"Левая · X / □", @"Верхняя · Y / △",
        @"Нажатие левого стика", @"Нажатие правого стика", @"Левый бампер", @"Правый бампер",
        @"Левый курок", @"Правый курок", @"Menu / Options (PS)", @"View / Create (PS)",
        @"Крестовина ←", @"Крестовина ↑", @"Крестовина →", @"Крестовина ↓", @"Home / PS",
    };
    return button < 0 || button >= LVControlButtonCount ? @"Не назначено" : names[button];
}

NSInteger LVGamepadButtonCount(void) { return LVControlButtonCount; }

NSString *LVControlLabel(LVControl control) {
    static NSString *const names[LVControlCount] = {
        @"A", @"B", @"X", @"Y", @"L3", @"R3", @"L", @"R", @"ZL", @"ZR", @"+", @"−",
        @"←", @"↑", @"→", @"↓", @"Home", @"Стик ←", @"Стик ↑", @"Стик →", @"Стик ↓",
    };
    return names[control];
}

NSString *LVMouseBindingName(LVControl control) {
    switch (control) {
        case LVControlZL: return @"ПКМ";
        case LVControlZR: return @"ЛКМ";
        case LVControlRStick: return @"Колесо";
        default: return nil;
    }
}

NSInteger LVBindingKeyCode(unsigned short code) {
    switch (code) {
        case kVK_RightShift: return kVK_Shift;
        case kVK_RightControl: return kVK_Control;
        case kVK_RightOption: return kVK_Option;
        case kVK_Escape: case kVK_Command: case kVK_RightCommand: case kVK_CapsLock: return LVNoBinding;
        default: return code < LVKeyCount ? code : LVNoBinding;
    }
}

NSEventModifierFlags LVBindingModifier(NSInteger code) {
    switch (code) {
        case kVK_Shift: return NSEventModifierFlagShift;
        case kVK_Control: return NSEventModifierFlagControl;
        case kVK_Option: return NSEventModifierFlagOption;
        default: return 0;
    }
}

NSString *LVKeyName(NSInteger code) {
    switch (code) {
        case LVNoBinding: return @"Не назначено";
        case kVK_Space: return @"Пробел";
        case kVK_Return: return @"Enter";
        case kVK_Tab: return @"Tab";
        case kVK_Shift: return @"Shift";
        case kVK_Control: return @"Ctrl";
        case kVK_Option: return @"Option";
        case kVK_Delete: return @"⌫";
        case kVK_ForwardDelete: return @"⌦";
        case kVK_LeftArrow: return @"←";
        case kVK_UpArrow: return @"↑";
        case kVK_RightArrow: return @"→";
        case kVK_DownArrow: return @"↓";
        case kVK_Home: return @"Home";
        case kVK_End: return @"End";
        case kVK_PageUp: return @"PgUp";
        case kVK_PageDown: return @"PgDn";
        case kVK_F1: return @"F1"; case kVK_F2: return @"F2"; case kVK_F3: return @"F3";
        case kVK_F4: return @"F4"; case kVK_F5: return @"F5"; case kVK_F6: return @"F6";
        case kVK_F7: return @"F7"; case kVK_F8: return @"F8"; case kVK_F9: return @"F9";
        case kVK_F10: return @"F10"; case kVK_F11: return @"F11"; case kVK_F12: return @"F12";
    }
    TISInputSourceRef layout = TISCopyCurrentASCIICapableKeyboardLayoutInputSource();
    NSString *name = nil;
    if (layout) {
        CFDataRef data = TISGetInputSourceProperty(layout, kTISPropertyUnicodeKeyLayoutData);
        if (data) {
            UniChar chars[4];
            UniCharCount length;
            UInt32 dead = 0;
            const UCKeyboardLayout *keyboard = (const UCKeyboardLayout *)CFDataGetBytePtr(data);
            if (UCKeyTranslate(keyboard, (UInt16)code, kUCKeyActionDisplay, 0, LMGetKbdType(),
                               kUCKeyTranslateNoDeadKeysMask, &dead, 4, &length, chars) == noErr && length)
                name = [NSString stringWithCharacters:chars length:length].uppercaseString;
        }
        CFRelease(layout);
    }
    return name ?: [NSString stringWithFormat:@"Клавиша %ld", (long)code];
}

static uint32_t controlBit(LVControl control) {
    return control == LVControlHome ? LVButtonHome : 1u << control;
}

static void assignBinding(int16_t *bindings, NSInteger count, NSInteger target, NSInteger code) {
    if (code != LVNoBinding) {
        for (NSInteger i = 0; i < count; ++i) {
            if (i != target && bindings[i] == code) {
                bindings[i] = bindings[target];
                break;
            }
        }
    }
    bindings[target] = (int16_t)code;
}

@implementation LVBindings {
    int16_t _keys[LVControlCount];
    int16_t _gamepad[LVControlButtonCount];
}

- (instancetype)init {
    if ((self = [super init])) {
        const int16_t keys[LVControlCount] = {
            kVK_ANSI_E, kVK_Space, kVK_ANSI_R, kVK_ANSI_F, kVK_Shift, LVNoBinding,
            kVK_ANSI_Q, kVK_ANSI_C, LVNoBinding, LVNoBinding, kVK_Return, kVK_Tab,
            kVK_LeftArrow, kVK_UpArrow, kVK_RightArrow, kVK_DownArrow, kVK_ANSI_H,
            kVK_ANSI_A, kVK_ANSI_W, kVK_ANSI_D, kVK_ANSI_S,
        };
        memcpy(_keys, keys, sizeof(_keys));
        for (NSInteger i = 0; i < LVControlButtonCount; ++i) _gamepad[i] = (int16_t)i;
        _gamepad[LVControlA] = 1; _gamepad[LVControlB] = 0;
        _gamepad[LVControlX] = 3; _gamepad[LVControlY] = 2;
    }
    return self;
}

+ (instancetype)restore {
    LVBindings *bindings = [LVBindings new];
    NSDictionary *saved = [NSUserDefaults.standardUserDefaults dictionaryForKey:LVBindingsKey];
    NSArray *keys = saved[@"keys"];
    NSArray *gamepad = saved[@"gamepad"];
    if ([keys isKindOfClass:NSArray.class] && keys.count == LVControlCount) {
        for (NSInteger i = 0; i < LVControlCount; ++i) {
            NSNumber *key = keys[i];
            if ([key isKindOfClass:NSNumber.class]) [bindings assignKey:key.integerValue forControl:i];
        }
    }
    if ([gamepad isKindOfClass:NSArray.class] && gamepad.count == LVControlButtonCount) {
        for (NSInteger i = 0; i < LVControlButtonCount; ++i) {
            NSNumber *button = gamepad[i];
            if ([button isKindOfClass:NSNumber.class]) [bindings assignGamepad:button.integerValue forControl:i];
        }
    }
    return bindings;
}

- (void)save {
    NSMutableArray *keys = [NSMutableArray arrayWithCapacity:LVControlCount];
    NSMutableArray *gamepad = [NSMutableArray arrayWithCapacity:LVControlButtonCount];
    for (NSInteger i = 0; i < LVControlCount; ++i) [keys addObject:@(_keys[i])];
    for (NSInteger i = 0; i < LVControlButtonCount; ++i) [gamepad addObject:@(_gamepad[i])];
    [NSUserDefaults.standardUserDefaults setObject:@{@"keys": keys, @"gamepad": gamepad} forKey:LVBindingsKey];
}

- (id)copyWithZone:(NSZone *)zone {
    LVBindings *copy = [[LVBindings allocWithZone:zone] init];
    memcpy(copy->_keys, _keys, sizeof(_keys));
    memcpy(copy->_gamepad, _gamepad, sizeof(_gamepad));
    return copy;
}

- (NSInteger)keyForControl:(LVControl)control { return _keys[control]; }
- (NSInteger)gamepadForControl:(LVControl)control {
    return control < LVControlButtonCount ? _gamepad[control] : LVNoBinding;
}

- (void)assignKey:(NSInteger)key forControl:(LVControl)control {
    if (key == LVNoBinding || (key >= 0 && key < LVKeyCount && LVBindingKeyCode((unsigned short)key) == key))
        assignBinding(_keys, LVControlCount, control, key);
}

- (void)assignGamepad:(NSInteger)button forControl:(LVControl)control {
    if (control < LVControlButtonCount && button >= LVNoBinding && button < LVControlButtonCount)
        assignBinding(_gamepad, LVControlButtonCount, control, button);
}

- (BOOL)keyHeldForControl:(LVControl)control keys:(const BOOL *)keys {
    NSInteger code = _keys[control];
    return code >= 0 && keys[code];
}

- (uint32_t)keyboardButtons:(const BOOL *)keys {
    uint32_t buttons = 0;
    for (NSInteger i = 0; i < LVControlButtonCount; ++i)
        if (_keys[i] >= 0 && keys[_keys[i]]) buttons |= controlBit(i);
    return buttons;
}

- (uint32_t)gamepadButtons:(uint32_t)pressed {
    uint32_t buttons = 0;
    for (NSInteger i = 0; i < LVControlButtonCount; ++i)
        if (_gamepad[i] >= 0 && (pressed & (1u << _gamepad[i]))) buttons |= controlBit(i);
    return buttons;
}
@end
