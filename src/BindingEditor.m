#import "BindingEditor.h"
#import <Carbon/Carbon.h>
#import <GameController/GameController.h>

static NSTextField *label(NSString *text, NSRect frame, CGFloat size, NSFontWeight weight) {
    NSTextField *field = [NSTextField labelWithString:text];
    field.frame = frame;
    field.font = [NSFont systemFontOfSize:size weight:weight];
    return field;
}

@interface LVControlDiagram : NSView
@property(nonatomic) BOOL keyboard;
@end

@implementation LVControlDiagram
- (void)drawRect:(NSRect)dirtyRect {
    [NSColor.controlBackgroundColor setFill];
    [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:15 yRadius:15] fill];
    if (self.keyboard) return;

    NSBezierPath *body = [NSBezierPath bezierPath];
    [body moveToPoint:NSMakePoint(90, 253)];
    [body curveToPoint:NSMakePoint(365, 253) controlPoint1:NSMakePoint(138, 281) controlPoint2:NSMakePoint(318, 281)];
    [body curveToPoint:NSMakePoint(423, 91) controlPoint1:NSMakePoint(403, 232) controlPoint2:NSMakePoint(413, 153)];
    [body curveToPoint:NSMakePoint(350, 50) controlPoint1:NSMakePoint(432, 40) controlPoint2:NSMakePoint(394, 26)];
    [body curveToPoint:NSMakePoint(277, 82) controlPoint1:NSMakePoint(320, 71) controlPoint2:NSMakePoint(304, 82)];
    [body lineToPoint:NSMakePoint(179, 82)];
    [body curveToPoint:NSMakePoint(105, 50) controlPoint1:NSMakePoint(151, 82) controlPoint2:NSMakePoint(134, 71)];
    [body curveToPoint:NSMakePoint(34, 91) controlPoint1:NSMakePoint(63, 26) controlPoint2:NSMakePoint(25, 40)];
    [body curveToPoint:NSMakePoint(90, 253) controlPoint1:NSMakePoint(44, 153) controlPoint2:NSMakePoint(56, 232)];
    [body closePath];
    [NSColor.underPageBackgroundColor setFill];
    [body fill];
    [NSColor.separatorColor setStroke];
    body.lineWidth = 2;
    [body stroke];
}
@end

@implementation LVBindingEditor {
    LVBindings *_draft;
    NSPanel *_panel;
    LVControlDiagram *_diagram;
    NSSegmentedControl *_pages;
    NSPopUpButton *_controls, *_gamepad;
    NSButton *_bind, *_clear;
    NSTextField *_selectedTitle, *_assignment, *_hint, *_footer;
    NSMutableArray<NSButton *> *_diagramButtons;
    id _keyMonitor;
    NSTimer *_padTimer;
    LVControl _selected;
    BOOL _keyboard, _listening;
    uint32_t _previousPadButtons;
}

- (instancetype)initWithBindings:(LVBindings *)bindings {
    if ((self = [super init])) {
        _draft = [bindings copy];
        _selected = LVControlA;
    }
    return self;
}

- (NSButton *)button:(NSString *)title frame:(NSRect)frame action:(SEL)action on:(NSView *)view {
    NSButton *button = [NSButton buttonWithTitle:title target:self action:action];
    button.bezelStyle = NSBezelStyleRounded;
    button.frame = frame;
    [view addSubview:button];
    return button;
}

- (void)presentForWindow:(NSWindow *)window completion:(void (^)(LVBindings *))completion {
    _panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 758, 452)
                                       styleMask:NSWindowStyleMaskTitled
                                         backing:NSBackingStoreBuffered defer:NO];
    _panel.title = @"Настройка управления";
    NSView *root = _panel.contentView;
    _diagramButtons = [NSMutableArray array];
    _pages = [NSSegmentedControl segmentedControlWithLabels:@[@"Геймпад", @"Клавиатура"]
                                               trackingMode:NSSegmentSwitchTrackingSelectOne
                                                     target:self action:@selector(changePage:)];
    _pages.frame = NSMakeRect(20, 407, 230, 27);
    _pages.selectedSegment = 0;
    [root addSubview:_pages];

    _diagram = [[LVControlDiagram alloc] initWithFrame:NSMakeRect(20, 81, 470, 310)];
    [root addSubview:_diagram];
    _footer = label(@"", NSMakeRect(24, 55, 460, 19), 12, NSFontWeightRegular);
    _footer.textColor = NSColor.secondaryLabelColor;
    [root addSubview:_footer];
    NSBox *divider = [[NSBox alloc] initWithFrame:NSMakeRect(505, 82, 1, 306)];
    divider.boxType = NSBoxSeparator;
    [root addSubview:divider];

    _controls = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(522, 351, 210, 26) pullsDown:NO];
    _controls.target = self;
    _controls.action = @selector(selectFromPopup:);
    [_controls setAccessibilityLabel:@"Действие на Switch"];
    [root addSubview:_controls];
    _selectedTitle = label(@"", NSMakeRect(523, 284, 208, 38), 30, NSFontWeightSemibold);
    [root addSubview:_selectedTitle];
    _assignment = label(@"", NSMakeRect(523, 247, 210, 24), 14, NSFontWeightMedium);
    _assignment.textColor = NSColor.secondaryLabelColor;
    [root addSubview:_assignment];
    _gamepad = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(522, 198, 211, 27) pullsDown:NO];
    _gamepad.target = self;
    _gamepad.action = @selector(selectGamepadButton:);
    [_gamepad setAccessibilityLabel:@"Кнопка геймпада"];
    [_gamepad addItemWithTitle:LVGamepadButtonName(LVNoBinding)];
    _gamepad.lastItem.tag = LVNoBinding;
    for (NSInteger i = 0; i < LVGamepadButtonCount(); ++i) {
        [_gamepad addItemWithTitle:LVGamepadButtonName(i)];
        _gamepad.lastItem.tag = i;
    }
    [root addSubview:_gamepad];
    _bind = [self button:@"" frame:NSMakeRect(522, 153, 212, 34) action:@selector(startBinding:) on:root];
    _clear = [self button:@"Снять клавишу" frame:NSMakeRect(522, 198, 212, 27) action:@selector(clearKey:) on:root];
    _hint = [NSTextField wrappingLabelWithString:@""];
    _hint.frame = NSMakeRect(523, 87, 208, 51);
    _hint.textColor = NSColor.secondaryLabelColor;
    _hint.font = [NSFont systemFontOfSize:12];
    [root addSubview:_hint];

    [self button:@"Сбросить раскладку" frame:NSMakeRect(20, 15, 151, 31) action:@selector(resetPage:) on:root];
    NSButton *cancel = [self button:@"Отмена" frame:NSMakeRect(530, 15, 92, 31)
                             action:@selector(cancel:) on:root];
    cancel.keyEquivalent = @"\e";
    NSButton *save = [self button:@"Сохранить" frame:NSMakeRect(628, 15, 106, 31)
                           action:@selector(save:) on:root];
    save.keyEquivalent = @"\r";

    [self updatePage];
    __weak typeof(self) weakSelf = self;
    _keyMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown | NSEventMaskFlagsChanged
                                                      handler:^NSEvent *(NSEvent *event) {
        return [weakSelf captureEvent:event] ? nil : event;
    }];
    [window beginSheet:_panel completionHandler:^(NSModalResponse result) {
        LVBindingEditor *strong = weakSelf;
        if (!strong) return;
        if (strong->_keyMonitor) {
            [NSEvent removeMonitor:strong->_keyMonitor];
            strong->_keyMonitor = nil;
        }
        [strong->_padTimer invalidate];
        completion(result == NSModalResponseOK ? strong->_draft : nil);
    }];
}

- (void)changePage:(NSSegmentedControl *)sender {
    _keyboard = sender.selectedSegment == 1;
    [self stopBinding];
    if (!_keyboard && _selected >= LVControlButtonCount) _selected = LVControlA;
    [self updatePage];
}

- (void)selectFromPopup:(NSPopUpButton *)sender {
    [self stopBinding];
    _selected = sender.selectedItem.tag;
    [self refresh];
}

- (void)chooseFromDiagram:(NSButton *)sender {
    [self stopBinding];
    LVControl target = sender.tag;
    if (_keyboard) {
        target = LVNoBinding;
        for (NSInteger i = 0; i < LVControlCount; ++i) {
            if ([_draft keyForControl:i] == sender.tag) { target = i; break; }
        }
        if (target == LVNoBinding) {
            [_draft assignKey:sender.tag forControl:_selected];
            target = _selected;
        }
    }
    _selected = target;
    [self refresh];
}

- (void)addDiagramButton:(NSString *)title value:(NSInteger)value frame:(NSRect)frame {
    NSButton *button = [self button:title frame:frame action:@selector(chooseFromDiagram:) on:_diagram];
    button.tag = value;
    [button setButtonType:NSButtonTypePushOnPushOff];
    [_diagramButtons addObject:button];
}

- (void)drawKeyboard {
    const unsigned short rows[][14] = {
        {kVK_F1,kVK_F2,kVK_F3,kVK_F4,kVK_F5,kVK_F6,kVK_F7,kVK_F8,kVK_F9,kVK_F10,kVK_F11,kVK_F12,0xff},
        {kVK_ANSI_1,kVK_ANSI_2,kVK_ANSI_3,kVK_ANSI_4,kVK_ANSI_5,kVK_ANSI_6,kVK_ANSI_7,kVK_ANSI_8,kVK_ANSI_9,kVK_ANSI_0,kVK_ANSI_Minus,kVK_ANSI_Equal,kVK_Delete,0xff},
        {kVK_Tab,kVK_ANSI_Q,kVK_ANSI_W,kVK_ANSI_E,kVK_ANSI_R,kVK_ANSI_T,kVK_ANSI_Y,kVK_ANSI_U,kVK_ANSI_I,kVK_ANSI_O,kVK_ANSI_P,kVK_ANSI_LeftBracket,kVK_ANSI_RightBracket,0xff},
        {kVK_ANSI_A,kVK_ANSI_S,kVK_ANSI_D,kVK_ANSI_F,kVK_ANSI_G,kVK_ANSI_H,kVK_ANSI_J,kVK_ANSI_K,kVK_ANSI_L,kVK_ANSI_Semicolon,kVK_ANSI_Quote,kVK_Return,0xff},
        {kVK_Shift,kVK_ANSI_Z,kVK_ANSI_X,kVK_ANSI_C,kVK_ANSI_V,kVK_ANSI_B,kVK_ANSI_N,kVK_ANSI_M,kVK_ANSI_Comma,kVK_ANSI_Period,kVK_ANSI_Slash,kVK_UpArrow,0xff},
        {kVK_Control,kVK_Option,kVK_Space,kVK_LeftArrow,kVK_DownArrow,kVK_RightArrow,0xff},
    };
    const CGFloat offsets[] = {13, 13, 13, 29, 13, 13};
    for (unsigned row = 0; row < sizeof(rows) / sizeof(rows[0]); ++row) {
        CGFloat x = offsets[row], y = 257 - row * 46;
        for (unsigned i = 0; rows[row][i] != 0xff; ++i) {
            const NSInteger code = rows[row][i];
            CGFloat width = 34;
            if (code == kVK_Space) width = 176;
            else if (LVBindingModifier(code) || code == kVK_Return) width = 55;
            [self addDiagramButton:LVKeyName(code) value:code frame:NSMakeRect(x, y, width, 34)];
            x += width;
        }
    }
}

- (void)drawGamepad {
    static const struct { LVControl control; CGFloat x, y, width; } buttons[] = {
        {LVControlZL,105,279,53}, {LVControlZR,305,279,53},
        {LVControlL,90,246,53}, {LVControlR,320,246,53},
        {LVControlLStick,102,192,50}, {LVControlRStick,274,101,50},
        {LVControlMinus,166,212,37}, {LVControlPlus,246,212,37}, {LVControlHome,196,141,64},
        {LVControlUp,134,144,36}, {LVControlDown,134,80,36},
        {LVControlLeft,102,112,36}, {LVControlRight,166,112,36},
        {LVControlX,326,204,36}, {LVControlB,326,140,36},
        {LVControlY,294,172,36}, {LVControlA,358,172,36},
    };
    for (unsigned i = 0; i < sizeof(buttons) / sizeof(buttons[0]); ++i)
        [self addDiagramButton:LVControlLabel(buttons[i].control)
                         value:buttons[i].control
                         frame:NSMakeRect(buttons[i].x, buttons[i].y, buttons[i].width, 33)];
}

- (void)updatePage {
    for (NSButton *button in _diagramButtons) [button removeFromSuperview];
    [_diagramButtons removeAllObjects];
    _diagram.keyboard = _keyboard;
    [_diagram setNeedsDisplay:YES];
    [_controls removeAllItems];
    for (NSInteger i = 0; i < (_keyboard ? LVControlCount : LVControlButtonCount); ++i) {
        [_controls addItemWithTitle:LVControlLabel(i)];
        _controls.lastItem.tag = i;
    }
    if (_keyboard) [self drawKeyboard];
    else [self drawGamepad];
    _clear.hidden = !_keyboard;
    _gamepad.hidden = _keyboard;
    [self refresh];
}

- (void)refresh {
    [_controls selectItemWithTag:_selected];
    _selectedTitle.stringValue = LVControlLabel(_selected);
    if (_keyboard) {
        const NSInteger key = [_draft keyForControl:_selected];
        _assignment.stringValue = key >= 0 ? LVKeyName(key) : (LVMouseBindingName(_selected) ?: @"Не назначено");
        _clear.enabled = key >= 0;
        _footer.stringValue = @"Подсвеченные клавиши уже назначены";
        for (NSButton *button in _diagramButtons) {
            const NSInteger code = button.tag;
            NSInteger target = LVNoBinding;
            for (NSInteger i = 0; i < LVControlCount; ++i) {
                if ([_draft keyForControl:i] == code) { target = i; break; }
            }
            NSString *key = LVKeyName(code);
            NSString *action = target >= 0 ? LVControlLabel(target) : nil;
            if (target == LVControlHome) action = @"⌂";
            if (target >= LVControlWalkLeft) action = [action substringFromIndex:action.length - 1];
            button.title = action ? [NSString stringWithFormat:@"%@·%@", key, action] : key;
            button.font = [NSFont monospacedSystemFontOfSize:button.title.length > 4 ? 9 : 11 weight:NSFontWeightMedium];
            button.state = target >= 0 ? NSControlStateValueOn : NSControlStateValueOff;
            button.toolTip = target >= 0 ? [NSString stringWithFormat:@"%@ → %@", key, LVControlLabel(target)] : key;
            [button setAccessibilityLabel:button.toolTip];
        }
    } else {
        _assignment.stringValue = @"Кнопка на геймпаде Mac";
        [_gamepad selectItemWithTag:[_draft gamepadForControl:_selected]];
        _footer.stringValue = @"Выбери действие на схеме Switch";
        for (NSButton *button in _diagramButtons) {
            button.state = button.tag == _selected ? NSControlStateValueOn : NSControlStateValueOff;
            button.toolTip = LVGamepadButtonName([_draft gamepadForControl:button.tag]);
        }
    }
    _bind.title = _listening ? (_keyboard ? @"Жду клавишу…" : @"Жду кнопку…")
                             : (_keyboard ? @"Назначить клавишу" : @"Назначить нажатием");
    _hint.stringValue = _listening ? @"Esc отменяет назначение."
                                  : (_keyboard ? @"Выбери действие и нажми нужную клавишу."
                                               : @"Выбери кнопку из списка или нажми её на геймпаде.");
}

- (void)stopBinding {
    _listening = NO;
    [_padTimer invalidate];
    _padTimer = nil;
}

- (uint32_t)allPressedButtons {
    uint32_t pressed = 0;
    for (GCController *controller in GCController.controllers)
        if (controller.extendedGamepad) pressed |= LVPressedGamepadButtons(controller.extendedGamepad);
    return pressed;
}

- (void)startBinding:(id)sender {
    [self stopBinding];
    _listening = YES;
    if (!_keyboard) {
        _previousPadButtons = [self allPressedButtons];
        __weak typeof(self) weakSelf = self;
        _padTimer = [NSTimer scheduledTimerWithTimeInterval:0.02 repeats:YES block:^(NSTimer *timer) {
            [weakSelf sampleBinding];
        }];
    }
    [self refresh];
}

- (void)sampleBinding {
    const uint32_t current = [self allPressedButtons];
    const uint32_t justPressed = current & ~_previousPadButtons;
    _previousPadButtons = current;
    if (justPressed) {
        [_draft assignGamepad:__builtin_ctz(justPressed) forControl:_selected];
        [self stopBinding];
        [self refresh];
    }
}

- (BOOL)captureEvent:(NSEvent *)event {
    if (!_listening || event.window != _panel) return NO;
    if (event.type == NSEventTypeKeyDown && event.keyCode == kVK_Escape) {
        [self stopBinding];
        [self refresh];
        return YES;
    }
    if (!_keyboard) return NO;
    const NSInteger code = LVBindingKeyCode(event.keyCode);
    const NSEventModifierFlags flag = LVBindingModifier(code);
    if (code >= 0 && (event.type == NSEventTypeKeyDown || (flag && (event.modifierFlags & flag)))) {
        [_draft assignKey:code forControl:_selected];
        [self stopBinding];
        [self refresh];
    }
    return event.type == NSEventTypeKeyDown;
}

- (void)clearKey:(id)sender {
    [self stopBinding];
    [_draft assignKey:LVNoBinding forControl:_selected];
    [self refresh];
}

- (void)selectGamepadButton:(NSPopUpButton *)sender {
    [self stopBinding];
    [_draft assignGamepad:sender.selectedItem.tag forControl:_selected];
    [self refresh];
}

- (void)resetPage:(id)sender {
    [self stopBinding];
    LVBindings *defaults = [LVBindings new];
    if (_keyboard) {
        for (NSInteger i = 0; i < LVControlCount; ++i)
            [_draft assignKey:[defaults keyForControl:i] forControl:i];
    } else {
        for (NSInteger i = 0; i < LVControlButtonCount; ++i)
            [_draft assignGamepad:[defaults gamepadForControl:i] forControl:i];
    }
    [self refresh];
}

- (void)cancel:(id)sender {
    [self stopBinding];
    [_panel.sheetParent endSheet:_panel returnCode:NSModalResponseCancel];
}

- (void)save:(id)sender {
    [self stopBinding];
    [_panel.sheetParent endSheet:_panel returnCode:NSModalResponseOK];
}
@end
