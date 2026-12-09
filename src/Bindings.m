#import "Bindings.h"
#import "L10n.h"
#import <Carbon/Carbon.h>
#import <GameController/GameController.h>
#include "../shared/InputReport.h"

static NSString *const LVBindingsV2Key = @"controlBindingsV2";
static NSString *const LVLegacyMouseSensitivityKey = @"mouseSensitivityPercent";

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
    static NSString *const namesRu[LVControlButtonCount] = {
        @"Нижняя · A / ×", @"Правая · B / ○", @"Левая · X / □", @"Верхняя · Y / △",
        @"Нажатие левого стика (L3)", @"Нажатие правого стика (R3)", @"Левый бампер (L)", @"Правый бампер (R)",
        @"Левый курок (ZL)", @"Правый курок (ZR)", @"Menu / Options (+)", @"View / Create (−)",
        @"Крестовина ←", @"Крестовина ↑", @"Крестовина →", @"Крестовина ↓", @"Home / PS",
    };
    static NSString *const namesEn[LVControlButtonCount] = {
        @"Bottom · A / ×", @"Right · B / ○", @"Left · X / □", @"Top · Y / △",
        @"Left Stick Click (L3)", @"Right Stick Click (R3)", @"Left Bumper (L)", @"Right Bumper (R)",
        @"Left Trigger (ZL)", @"Right Trigger (ZR)", @"Menu / Options (+)", @"View / Create (−)",
        @"D-Pad ←", @"D-Pad ↑", @"D-Pad →", @"D-Pad ↓", @"Home / PS",
    };
    if (button < 0 || button >= LVControlButtonCount) return LVL(@"Unassigned", @"Не назначено");
    return LVIsRussian() ? namesRu[button] : namesEn[button];
}

NSInteger LVGamepadButtonCount(void) { return LVControlButtonCount; }

NSString *LVControlLabel(LVControl control) {
    static NSString *const namesRu[LVControlCount] = {
        @"A", @"B", @"X", @"Y", @"L3", @"R3", @"L", @"R", @"ZL", @"ZR", @"+", @"−",
        @"←", @"↑", @"→", @"↓", @"Home", @"Стик ←", @"Стик ↑", @"Стик →", @"Стик ↓",
    };
    static NSString *const namesEn[LVControlCount] = {
        @"A", @"B", @"X", @"Y", @"L3", @"R3", @"L", @"R", @"ZL", @"ZR", @"+", @"−",
        @"←", @"↑", @"→", @"↓", @"Home", @"Stick ←", @"Stick ↑", @"Stick →", @"Stick ↓",
    };
    if (control < 0 || control >= LVControlCount) return @"";
    return LVIsRussian() ? namesRu[control] : namesEn[control];
}

NSString *LVControlDescription(LVControl control) {
    static NSString *const descRu[LVControlCount] = {
        @"Подтвердить / Действие",
        @"Назад / Прыжок",
        @"Меню игры / Спецдействие",
        @"Взаимодействие / Атака",
        @"Нажатие левого стика (бег)",
        @"Нажатие правого стика (камера)",
        @"Левый бампер",
        @"Правый бампер",
        @"Левый курок (прицел)",
        @"Правый курок (огонь)",
        @"Плюс · Пауза / Меню",
        @"Минус · Карта / Статус",
        @"Крестовина влево",
        @"Крестовина вверх",
        @"Крестовина вправо",
        @"Крестовина вниз",
        @"Домой (системное меню)",
        @"Движение влево",
        @"Движение вперёд",
        @"Движение вправо",
        @"Движение назад",
    };
    static NSString *const descEn[LVControlCount] = {
        @"Confirm / Action",
        @"Back / Jump",
        @"Game Menu / Special",
        @"Interact / Attack",
        @"Left Stick Click (Sprint)",
        @"Right Stick Click (Camera)",
        @"Left Bumper",
        @"Right Bumper",
        @"Left Trigger (Aim)",
        @"Right Trigger (Fire)",
        @"Plus · Pause / Menu",
        @"Minus · Map / Status",
        @"D-Pad Left",
        @"D-Pad Up",
        @"D-Pad Right",
        @"D-Pad Down",
        @"Home (System Menu)",
        @"Move Left",
        @"Move Forward",
        @"Move Right",
        @"Move Back",
    };
    if (control < 0 || control >= LVControlCount) return @"";
    return LVIsRussian() ? descRu[control] : descEn[control];
}

NSInteger LVBindingKeyCode(unsigned short code) {
    switch (code) {
        case kVK_RightShift: return kVK_Shift;
        case kVK_RightControl: return kVK_Control;
        case kVK_RightOption: return kVK_Option;
        case kVK_Escape:
        case kVK_Command:
        case kVK_RightCommand:
        case kVK_CapsLock:
        case kVK_Function:
            return LVNoBinding;
        default:
            return code < LVKeyCount ? code : LVNoBinding;
    }
}

NSInteger LVBindingMouseCode(NSInteger buttonNumber) {
    switch (buttonNumber) {
        case 0: return LVInputMouseLeft;
        case 1: return LVInputMouseRight;
        case 2: return LVInputMouseMiddle;
        case 3: return LVInputMouseSide1;
        case 4: return LVInputMouseSide2;
        default: return LVNoBinding;
    }
}

BOOL LVIsMouseInput(NSInteger inputCode) {
    return inputCode >= LVInputMouseLeft && inputCode < LVInputCodeCount;
}

NSEventModifierFlags LVBindingModifier(NSInteger code) {
    switch (code) {
        case kVK_Shift: return NSEventModifierFlagShift;
        case kVK_Control: return NSEventModifierFlagControl;
        case kVK_Option: return NSEventModifierFlagOption;
        default: return 0;
    }
}

static NSString *staticAnsiKeyName(NSInteger code) {
    switch (code) {
        case kVK_ANSI_A: return @"A"; case kVK_ANSI_B: return @"B"; case kVK_ANSI_C: return @"C";
        case kVK_ANSI_D: return @"D"; case kVK_ANSI_E: return @"E"; case kVK_ANSI_F: return @"F";
        case kVK_ANSI_G: return @"G"; case kVK_ANSI_H: return @"H"; case kVK_ANSI_I: return @"I";
        case kVK_ANSI_J: return @"J"; case kVK_ANSI_K: return @"K"; case kVK_ANSI_L: return @"L";
        case kVK_ANSI_M: return @"M"; case kVK_ANSI_N: return @"N"; case kVK_ANSI_O: return @"O";
        case kVK_ANSI_P: return @"P"; case kVK_ANSI_Q: return @"Q"; case kVK_ANSI_R: return @"R";
        case kVK_ANSI_S: return @"S"; case kVK_ANSI_T: return @"T"; case kVK_ANSI_U: return @"U";
        case kVK_ANSI_V: return @"V"; case kVK_ANSI_W: return @"W"; case kVK_ANSI_X: return @"X";
        case kVK_ANSI_Y: return @"Y"; case kVK_ANSI_Z: return @"Z";
        case kVK_ANSI_0: return @"0"; case kVK_ANSI_1: return @"1"; case kVK_ANSI_2: return @"2";
        case kVK_ANSI_3: return @"3"; case kVK_ANSI_4: return @"4"; case kVK_ANSI_5: return @"5";
        case kVK_ANSI_6: return @"6"; case kVK_ANSI_7: return @"7"; case kVK_ANSI_8: return @"8";
        case kVK_ANSI_9: return @"9";
        case kVK_ANSI_Minus: return @"-";
        case kVK_ANSI_Equal: return @"=";
        case kVK_ANSI_LeftBracket: return @"[";
        case kVK_ANSI_RightBracket: return @"]";
        case kVK_ANSI_Backslash: return @"\\";
        case kVK_ANSI_Semicolon: return @";";
        case kVK_ANSI_Quote: return @"'";
        case kVK_ANSI_Comma: return @",";
        case kVK_ANSI_Period: return @".";
        case kVK_ANSI_Slash: return @"/";
        case kVK_ANSI_Grave: return @"`";
        default: return nil;
    }
}

NSString *LVInputName(NSInteger code) {
    switch (code) {
        case LVNoBinding: return @"—";
        case kVK_Space: return LVL(@"Space", @"Пробел");
        case kVK_Return: return @"Enter";
        case kVK_ANSI_KeypadEnter: return @"Num ⏎";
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
        case LVInputMouseLeft: return LVL(@"LMB", @"ЛКМ");
        case LVInputMouseRight: return LVL(@"RMB", @"ПКМ");
        case LVInputMouseMiddle: return LVL(@"MMB", @"СКМ");
        case LVInputMouseSide1: return LVL(@"Mouse 4", @"Мышь 4");
        case LVInputMouseSide2: return LVL(@"Mouse 5", @"Мышь 5");
        case LVInputWheelUp: return LVL(@"Wheel ↑", @"Колесо ↑");
        case LVInputWheelDown: return LVL(@"Wheel ↓", @"Колесо ↓");
    }
    NSString *ansi = staticAnsiKeyName(code);
    if (ansi) return ansi;
    if (NSThread.isMainThread && code >= 0 && code < LVKeyCount) {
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
        if (name.length) return name;
    }
    return [NSString stringWithFormat:LVL(@"Key %ld", @"Клавиша %ld"), (long)code];
}

NSString *LVKeyName(NSInteger code) { return LVInputName(code); }

static uint32_t controlBit(LVControl control) {
    if (control == LVControlHome) return LVButtonHome;
    if (control >= 0 && control < LVControlHome) return 1u << control;
    return 0;
}

static BOOL isValidInputCode(NSInteger code) {
    if (code >= LVInputMouseLeft && code < LVInputCodeCount) return YES;
    return code >= 0 && code < LVKeyCount && LVBindingKeyCode((unsigned short)code) == code;
}

static void assignGamepadBinding(int16_t *bindings, NSInteger count, NSInteger target, NSInteger code) {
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
    int16_t _inputs[LVControlCount][LVMaxBindingsPerControl];
    int16_t _gamepad[LVControlButtonCount];
}

- (instancetype)init {
    if ((self = [super init])) {
        _mouseSensitivityPercent = 100;
        _gamepadDeadzonePercent = 15;
        _invertMouseY = NO;
        _videoShortcutsWhileCaptured = YES;
        [self applyPreset:LVControlPresetShooter];
        for (NSInteger i = 0; i < LVControlButtonCount; ++i) _gamepad[i] = (int16_t)i;
        _gamepad[LVControlA] = 1; _gamepad[LVControlB] = 0;
        _gamepad[LVControlX] = 3; _gamepad[LVControlY] = 2;
    }
    return self;
}

+ (instancetype)preset:(LVControlPreset)preset {
    LVBindings *bindings = [LVBindings new];
    [bindings applyPreset:preset];
    return bindings;
}

- (void)applyPreset:(LVControlPreset)preset {
    for (NSInteger c = 0; c < LVControlCount; ++c) {
        for (NSInteger s = 0; s < LVMaxBindingsPerControl; ++s) {
            _inputs[c][s] = LVNoBinding;
        }
    }
    if (preset == LVControlPresetClassic) {
        _inputs[LVControlA][0] = kVK_Return;
        _inputs[LVControlA][1] = kVK_ANSI_X;
        _inputs[LVControlA][2] = kVK_ANSI_KeypadEnter;
        _inputs[LVControlB][0] = kVK_Space;
        _inputs[LVControlB][1] = kVK_ANSI_Z;
        _inputs[LVControlB][2] = kVK_Delete;
        _inputs[LVControlX][0] = kVK_ANSI_S;
        _inputs[LVControlY][0] = kVK_ANSI_A;
        _inputs[LVControlL][0] = kVK_ANSI_Q;
        _inputs[LVControlR][0] = kVK_ANSI_W;
        _inputs[LVControlZL][0] = kVK_ANSI_E;
        _inputs[LVControlZR][0] = kVK_ANSI_R;
        _inputs[LVControlLStick][0] = kVK_Shift;
        _inputs[LVControlRStick][0] = kVK_ANSI_C;
        _inputs[LVControlPlus][0] = kVK_Tab;
        _inputs[LVControlPlus][1] = kVK_ANSI_Equal;
        _inputs[LVControlMinus][0] = kVK_ANSI_M;
        _inputs[LVControlMinus][1] = kVK_ANSI_Minus;
        _inputs[LVControlHome][0] = kVK_ANSI_H;
        _inputs[LVControlWalkUp][0] = kVK_UpArrow;
        _inputs[LVControlWalkDown][0] = kVK_DownArrow;
        _inputs[LVControlWalkLeft][0] = kVK_LeftArrow;
        _inputs[LVControlWalkRight][0] = kVK_RightArrow;
        return;
    }

    // Default PC Shooter / Universal preset: Enter + E + NumEnter all trigger A
    _inputs[LVControlA][0] = kVK_Return;
    _inputs[LVControlA][1] = kVK_ANSI_E;
    _inputs[LVControlA][2] = kVK_ANSI_KeypadEnter;
    _inputs[LVControlB][0] = kVK_Space;
    _inputs[LVControlB][1] = kVK_Delete;
    _inputs[LVControlX][0] = kVK_ANSI_R;
    _inputs[LVControlY][0] = kVK_ANSI_F;
    _inputs[LVControlLStick][0] = kVK_Shift;
    _inputs[LVControlRStick][0] = LVInputMouseMiddle;
    _inputs[LVControlRStick][1] = kVK_ANSI_V;
    _inputs[LVControlL][0] = kVK_ANSI_Q;
    _inputs[LVControlL][1] = LVInputMouseSide1;
    _inputs[LVControlR][0] = kVK_ANSI_C;
    _inputs[LVControlR][1] = LVInputMouseSide2;
    _inputs[LVControlZL][0] = LVInputMouseRight;
    _inputs[LVControlZR][0] = LVInputMouseLeft;
    _inputs[LVControlPlus][0] = kVK_Tab;
    _inputs[LVControlPlus][1] = kVK_ANSI_Equal;
    _inputs[LVControlMinus][0] = kVK_ANSI_M;
    _inputs[LVControlMinus][1] = kVK_ANSI_Minus;
    _inputs[LVControlLeft][0] = kVK_LeftArrow;
    _inputs[LVControlUp][0] = kVK_UpArrow;
    _inputs[LVControlRight][0] = kVK_RightArrow;
    _inputs[LVControlDown][0] = kVK_DownArrow;
    _inputs[LVControlHome][0] = kVK_ANSI_H;
    _inputs[LVControlWalkLeft][0] = kVK_ANSI_A;
    _inputs[LVControlWalkUp][0] = kVK_ANSI_W;
    _inputs[LVControlWalkRight][0] = kVK_ANSI_D;
    _inputs[LVControlWalkDown][0] = kVK_ANSI_S;
}

+ (instancetype)restore {
    LVBindings *bindings = [LVBindings new];
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSInteger legacySens = [ud integerForKey:LVLegacyMouseSensitivityKey];
    if (legacySens >= 50 && legacySens <= 400) bindings.mouseSensitivityPercent = legacySens;

    NSDictionary *saved = [ud dictionaryForKey:LVBindingsV2Key];
    if (![saved isKindOfClass:NSDictionary.class]) return bindings;

    NSNumber *sens = saved[@"mouseSensitivityPercent"];
    if ([sens isKindOfClass:NSNumber.class]) {
        NSInteger val = sens.integerValue;
        bindings.mouseSensitivityPercent = MIN(MAX(val, 50), 400);
    }
    NSNumber *dz = saved[@"gamepadDeadzonePercent"];
    if ([dz isKindOfClass:NSDictionary.class] == NO && [dz isKindOfClass:NSNumber.class]) {
        NSInteger val = dz.integerValue;
        bindings.gamepadDeadzonePercent = MIN(MAX(val, 5), 30);
    }
    NSNumber *invY = saved[@"invertMouseY"];
    if ([invY isKindOfClass:NSNumber.class]) bindings.invertMouseY = invY.boolValue;

    NSNumber *shortcuts = saved[@"videoShortcutsWhileCaptured"];
    if ([shortcuts isKindOfClass:NSNumber.class]) bindings.videoShortcutsWhileCaptured = shortcuts.boolValue;

    NSArray *inputs = saved[@"inputs"];
    if ([inputs isKindOfClass:NSArray.class] && inputs.count == LVControlCount) {
        for (NSInteger c = 0; c < LVControlCount; ++c) {
            for (NSInteger s = 0; s < LVMaxBindingsPerControl; ++s) bindings->_inputs[c][s] = LVNoBinding;
            NSArray *slots = inputs[c];
            if (![slots isKindOfClass:NSArray.class]) continue;
            NSInteger count = MIN((NSInteger)slots.count, LVMaxBindingsPerControl);
            for (NSInteger s = 0; s < count; ++s) {
                NSNumber *n = slots[s];
                if ([n isKindOfClass:NSNumber.class] && n.integerValue != LVNoBinding) {
                    [bindings assignInput:n.integerValue forControl:c slot:s];
                }
            }
        }
    }

    NSArray *gamepad = saved[@"gamepad"];
    if ([gamepad isKindOfClass:NSArray.class] && gamepad.count == LVControlButtonCount) {
        for (NSInteger i = 0; i < LVControlButtonCount; ++i) {
            NSNumber *button = gamepad[i];
            if ([button isKindOfClass:NSNumber.class]) [bindings assignGamepad:button.integerValue forControl:i];
        }
    }
    return bindings;
}

- (void)save {
    NSMutableArray *inputs = [NSMutableArray arrayWithCapacity:LVControlCount];
    for (NSInteger c = 0; c < LVControlCount; ++c) {
        NSMutableArray *slots = [NSMutableArray arrayWithCapacity:LVMaxBindingsPerControl];
        for (NSInteger s = 0; s < LVMaxBindingsPerControl; ++s) [slots addObject:@(_inputs[c][s])];
        [inputs addObject:slots];
    }
    NSMutableArray *gamepad = [NSMutableArray arrayWithCapacity:LVControlButtonCount];
    for (NSInteger i = 0; i < LVControlButtonCount; ++i) [gamepad addObject:@(_gamepad[i])];

    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setInteger:self.mouseSensitivityPercent forKey:LVLegacyMouseSensitivityKey];
    [ud setObject:@{
        @"inputs": inputs,
        @"gamepad": gamepad,
        @"mouseSensitivityPercent": @(self.mouseSensitivityPercent),
        @"gamepadDeadzonePercent": @(self.gamepadDeadzonePercent),
        @"invertMouseY": @(self.invertMouseY),
        @"videoShortcutsWhileCaptured": @(self.videoShortcutsWhileCaptured),
    } forKey:LVBindingsV2Key];
}

- (id)copyWithZone:(NSZone *)zone {
    LVBindings *copy = [[LVBindings allocWithZone:zone] init];
    memcpy(copy->_inputs, _inputs, sizeof(_inputs));
    memcpy(copy->_gamepad, _gamepad, sizeof(_gamepad));
    copy->_mouseSensitivityPercent = _mouseSensitivityPercent;
    copy->_gamepadDeadzonePercent = _gamepadDeadzonePercent;
    copy->_invertMouseY = _invertMouseY;
    copy->_videoShortcutsWhileCaptured = _videoShortcutsWhileCaptured;
    return copy;
}

- (NSInteger)inputForControl:(LVControl)control slot:(NSInteger)slot {
    if (control < 0 || control >= LVControlCount || slot < 0 || slot >= LVMaxBindingsPerControl) return LVNoBinding;
    return _inputs[control][slot];
}

- (NSArray<NSNumber *> *)boundInputsForControl:(LVControl)control {
    if (control < 0 || control >= LVControlCount) return @[];
    NSMutableArray<NSNumber *> *res = [NSMutableArray arrayWithCapacity:LVMaxBindingsPerControl];
    for (NSInteger s = 0; s < LVMaxBindingsPerControl; ++s) {
        if (_inputs[control][s] >= 0) [res addObject:@(_inputs[control][s])];
    }
    return res;
}

- (LVControl)assignInput:(NSInteger)input forControl:(LVControl)control slot:(NSInteger)slot {
    if (control < 0 || control >= LVControlCount || slot < 0 || slot >= LVMaxBindingsPerControl) return LVNoBinding;
    if (input == LVNoBinding) {
        [self clearInputSlot:slot forControl:control];
        return LVNoBinding;
    }
    if (!isValidInputCode(input)) return LVNoBinding;

    LVControl stolenFrom = LVNoBinding;
    for (NSInteger s = 0; s < LVMaxBindingsPerControl; ++s) {
        if (s != slot && _inputs[control][s] == input) {
            _inputs[control][s] = _inputs[control][slot];
        }
    }
    for (NSInteger c = 0; c < LVControlCount; ++c) {
        if (c == control) continue;
        for (NSInteger s = 0; s < LVMaxBindingsPerControl; ++s) {
            if (_inputs[c][s] == input) {
                _inputs[c][s] = LVNoBinding;
                stolenFrom = (LVControl)c;
            }
        }
    }
    _inputs[control][slot] = (int16_t)input;
    return stolenFrom;
}

- (void)clearInputSlot:(NSInteger)slot forControl:(LVControl)control {
    if (control < 0 || control >= LVControlCount || slot < 0 || slot >= LVMaxBindingsPerControl) return;
    _inputs[control][slot] = LVNoBinding;
}

- (NSInteger)keyForControl:(LVControl)control {
    return [self inputForControl:control slot:0];
}

- (NSInteger)gamepadForControl:(LVControl)control {
    return (control >= 0 && control < LVControlButtonCount) ? _gamepad[control] : LVNoBinding;
}

- (void)assignKey:(NSInteger)key forControl:(LVControl)control {
    [self assignInput:key forControl:control slot:0];
}

- (void)assignGamepad:(NSInteger)button forControl:(LVControl)control {
    if (control >= 0 && control < LVControlButtonCount && button >= LVNoBinding && button < LVControlButtonCount)
        assignGamepadBinding(_gamepad, LVControlButtonCount, control, button);
}

- (BOOL)inputHeldForControl:(LVControl)control held:(const BOOL *)held {
    if (control < 0 || control >= LVControlCount || !held) return NO;
    for (NSInteger s = 0; s < LVMaxBindingsPerControl; ++s) {
        NSInteger code = _inputs[control][s];
        if (code >= 0 && code < LVInputCodeCount && held[code]) return YES;
    }
    return NO;
}

- (uint32_t)activeButtonsForHeld:(const BOOL *)held {
    if (!held) return 0;
    uint32_t buttons = 0;
    for (NSInteger c = 0; c < LVControlButtonCount; ++c) {
        if ([self inputHeldForControl:(LVControl)c held:held]) buttons |= controlBit((LVControl)c);
    }
    return buttons;
}

- (uint32_t)buttonsForSingleInput:(NSInteger)input {
    if (input < 0 || input >= LVInputCodeCount) return 0;
    uint32_t buttons = 0;
    for (NSInteger c = 0; c < LVControlButtonCount; ++c) {
        for (NSInteger s = 0; s < LVMaxBindingsPerControl; ++s) {
            if (_inputs[c][s] == input) {
                buttons |= controlBit((LVControl)c);
                break;
            }
        }
    }
    return buttons;
}

- (uint32_t)gamepadButtons:(uint32_t)pressed {
    uint32_t buttons = 0;
    for (NSInteger i = 0; i < LVControlButtonCount; ++i)
        if (_gamepad[i] >= 0 && (pressed & (1u << _gamepad[i]))) buttons |= controlBit((LVControl)i);
    return buttons;
}
@end
