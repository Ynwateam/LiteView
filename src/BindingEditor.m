#import "BindingEditor.h"
#import "L10n.h"
#import <Carbon/Carbon.h>
#import <GameController/GameController.h>
#import <QuartzCore/QuartzCore.h>
#include <math.h>

static NSColor *badgeColorForControl(LVControl c) {
    switch (c) {
        case LVControlA: return [NSColor colorWithSRGBRed:0.13 green:0.77 blue:0.47 alpha:1.0];
        case LVControlB: return [NSColor colorWithSRGBRed:0.95 green:0.32 blue:0.42 alpha:1.0];
        case LVControlX: return [NSColor colorWithSRGBRed:0.25 green:0.68 blue:0.98 alpha:1.0];
        case LVControlY: return [NSColor colorWithSRGBRed:0.96 green:0.66 blue:0.16 alpha:1.0];
        case LVControlL:
        case LVControlR:
        case LVControlZL:
        case LVControlZR: return [NSColor colorWithSRGBRed:0.51 green:0.55 blue:0.97 alpha:1.0];
        case LVControlLStick:
        case LVControlRStick:
        case LVControlWalkLeft:
        case LVControlWalkUp:
        case LVControlWalkRight:
        case LVControlWalkDown: return [NSColor colorWithSRGBRed:0.13 green:0.75 blue:0.84 alpha:1.0];
        case LVControlPlus:
        case LVControlMinus: return [NSColor colorWithSRGBRed:0.58 green:0.64 blue:0.72 alpha:1.0];
        case LVControlHome: return [NSColor colorWithSRGBRed:0.92 green:0.48 blue:0.24 alpha:1.0];
        default: return [NSColor colorWithSRGBRed:0.48 green:0.53 blue:0.63 alpha:1.0];
    }
}

@interface LVFlippedView : NSView
@end
@implementation LVFlippedView
- (BOOL)isFlipped { return YES; }
@end

@interface LVKeySlotView : NSView
@property(nonatomic) LVControl control;
@property(nonatomic) NSInteger slot;
@property(nonatomic) NSInteger inputCode;
@property(nonatomic) BOOL listening;
@property(nonatomic) BOOL compact;
@property(nonatomic, copy) void (^onPick)(LVControl control, NSInteger slot);
@property(nonatomic, copy) void (^onClear)(LVControl control, NSInteger slot);
@end

@implementation LVKeySlotView {
    NSTextField *_title;
    NSButton *_clearBtn;
    NSTrackingArea *_track;
    BOOL _hovered;
}

- (instancetype)initWithControl:(LVControl)control slot:(NSInteger)slot compact:(BOOL)compact {
    if ((self = [super initWithFrame:NSZeroRect])) {
        _control = control;
        _slot = slot;
        _inputCode = LVNoBinding;
        _compact = compact;
        self.translatesAutoresizingMaskIntoConstraints = NO;
        self.wantsLayer = YES;
        self.layer.cornerRadius = 8.0;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.layer.borderWidth = 1.0;

        _title = [NSTextField labelWithString:@"—"];
        _title.translatesAutoresizingMaskIntoConstraints = NO;
        _title.alignment = NSTextAlignmentCenter;
        _title.lineBreakMode = NSLineBreakByTruncatingTail;
        _title.font = [NSFont monospacedSystemFontOfSize:11.5 weight:NSFontWeightSemibold];
        [self addSubview:_title];

        _clearBtn = [NSButton buttonWithTitle:@"×" target:self action:@selector(clearClicked:)];
        _clearBtn.translatesAutoresizingMaskIntoConstraints = NO;
        _clearBtn.bordered = NO;
        _clearBtn.font = [NSFont systemFontOfSize:12 weight:NSFontWeightBold];
        _clearBtn.contentTintColor = [NSColor colorWithWhite:1.0 alpha:0.65];
        _clearBtn.toolTip = LVL(@"Clear slot", @"Очистить слот");
        [self addSubview:_clearBtn];

        [NSLayoutConstraint activateConstraints:@[
            [_title.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:8],
            [_title.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_clearBtn.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-4],
            [_clearBtn.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_clearBtn.widthAnchor constraintEqualToConstant:16],
            [_clearBtn.heightAnchor constraintEqualToConstant:16],
            [_title.trailingAnchor constraintEqualToAnchor:_clearBtn.leadingAnchor constant:-2],
        ]];
        [self refreshAppearance];
    }
    return self;
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_track) [self removeTrackingArea:_track];
    _track = [[NSTrackingArea alloc] initWithRect:self.bounds
                                          options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInActiveApp | NSTrackingInVisibleRect
                                            owner:self
                                         userInfo:nil];
    [self addTrackingArea:_track];
}

- (void)mouseEntered:(NSEvent *)event { (void)event; _hovered = YES; [self refreshAppearance]; }
- (void)mouseExited:(NSEvent *)event { (void)event; _hovered = NO; [self refreshAppearance]; }

- (void)mouseDown:(NSEvent *)event {
    (void)event;
    if (self.onPick) self.onPick(_control, _slot);
}

- (void)rightMouseDown:(NSEvent *)event {
    (void)event;
    if (_inputCode >= 0 && self.onClear) self.onClear(_control, _slot);
}

- (void)clearClicked:(id)sender {
    (void)sender;
    if (self.onClear) self.onClear(_control, _slot);
}

- (void)setInputCode:(NSInteger)inputCode {
    _inputCode = inputCode;
    [self refreshAppearance];
}

- (void)setListening:(BOOL)listening {
    _listening = listening;
    [self refreshAppearance];
}

- (void)refreshAppearance {
    if (_listening) {
        _title.stringValue = LVL(@"Press input…", @"Нажми ввод…");
        _title.textColor = [NSColor colorWithWhite:1.0 alpha:0.98];
        _clearBtn.hidden = YES;
        self.layer.backgroundColor = [NSColor colorWithSRGBRed:0.04 green:0.52 blue:1.0 alpha:0.32].CGColor;
        self.layer.borderColor = [NSColor colorWithSRGBRed:0.25 green:0.75 blue:1.0 alpha:0.95].CGColor;
        self.layer.borderWidth = 1.5;
        return;
    }
    self.layer.borderWidth = 1.0;
    if (_inputCode >= 0) {
        _title.stringValue = LVInputName(_inputCode);
        _title.textColor = [NSColor colorWithWhite:1.0 alpha:0.95];
        _clearBtn.hidden = NO;
        BOOL isMouse = LVIsMouseInput(_inputCode);
        if (isMouse) {
            self.layer.backgroundColor = [NSColor colorWithSRGBRed:0.22 green:0.46 blue:0.88 alpha:(_hovered ? 0.36 : 0.24)].CGColor;
            self.layer.borderColor = [NSColor colorWithSRGBRed:0.40 green:0.68 blue:1.0 alpha:0.42].CGColor;
        } else {
            self.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:(_hovered ? 0.16 : 0.10)].CGColor;
            self.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:(_hovered ? 0.28 : 0.17)].CGColor;
        }
    } else {
        _title.stringValue = _compact ? @"+" : LVL(@"+ Bind", @"+ Назначить");
        _title.textColor = [NSColor colorWithWhite:1.0 alpha:(_hovered ? 0.72 : 0.36)];
        _clearBtn.hidden = YES;
        self.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:(_hovered ? 0.08 : 0.03)].CGColor;
        self.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:(_hovered ? 0.20 : 0.08)].CGColor;
    }
}
@end

@interface LVGamepadDiagramView : NSView
@property(nonatomic) LVControl selectedControl;
@property(nonatomic) uint32_t livePressedMask;
@property(nonatomic, copy) void (^onSelectControl)(LVControl control);
@end

@implementation LVGamepadDiagramView {
    NSMutableArray<NSButton *> *_buttons;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.layer.cornerRadius = 14.0;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:0.04].CGColor;
        self.layer.borderWidth = 1.0;
        self.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.08].CGColor;
        _buttons = [NSMutableArray array];
        [self buildButtons];
    }
    return self;
}

- (void)buildButtons {
    static const struct { LVControl control; CGFloat x, y, w, h; } layout[] = {
        {LVControlZL,     84, 152, 54, 24}, {LVControlZR,   322, 152, 54, 24},
        {LVControlL,      70, 124, 54, 24}, {LVControlR,    336, 124, 54, 24},
        {LVControlLStick, 82,  82, 46, 30}, {LVControlRStick,256, 36, 46, 30},
        {LVControlMinus, 154, 108, 34, 24}, {LVControlPlus, 272, 108, 34, 24},
        {LVControlHome,  204,  76, 52, 24},
        {LVControlUp,    150,  58, 28, 22}, {LVControlDown, 150, 12, 28, 22},
        {LVControlLeft,  122,  35, 28, 22}, {LVControlRight,178, 35, 28, 22},
        {LVControlX,     342, 100, 30, 26}, {LVControlB,    342, 46, 30, 26},
        {LVControlY,     310,  73, 30, 26}, {LVControlA,    374, 73, 30, 26},
    };
    for (unsigned i = 0; i < sizeof(layout) / sizeof(layout[0]); ++i) {
        LVControl c = layout[i].control;
        NSButton *btn = [NSButton buttonWithTitle:LVControlLabel(c) target:self action:@selector(clicked:)];
        btn.frame = NSMakeRect(layout[i].x, layout[i].y, layout[i].w, layout[i].h);
        btn.tag = c;
        btn.bordered = NO;
        btn.wantsLayer = YES;
        btn.layer.cornerRadius = 7.0;
        btn.layer.cornerCurve = kCACornerCurveContinuous;
        btn.layer.borderWidth = 1.0;
        btn.font = [NSFont systemFontOfSize:10.5 weight:NSFontWeightSemibold];
        [self addSubview:btn];
        [_buttons addObject:btn];
    }
    [self refresh];
}

- (void)clicked:(NSButton *)sender {
    if (self.onSelectControl) self.onSelectControl((LVControl)sender.tag);
}

- (void)setSelectedControl:(LVControl)selectedControl {
    _selectedControl = selectedControl;
    [self refresh];
}

- (void)setLivePressedMask:(uint32_t)livePressedMask {
    if (_livePressedMask == livePressedMask) return;
    _livePressedMask = livePressedMask;
    [self refresh];
}

- (void)refresh {
    for (NSButton *btn in _buttons) {
        LVControl c = (LVControl)btn.tag;
        uint32_t bit = (c == LVControlHome) ? (1u << LVControlHome) : (1u << c);
        BOOL live = (_livePressedMask & bit) != 0;
        BOOL sel = (c == _selectedControl);
        NSColor *accent = badgeColorForControl(c);
        if (live) {
            btn.layer.backgroundColor = [accent colorWithAlphaComponent:0.85].CGColor;
            btn.layer.borderColor = [NSColor whiteColor].CGColor;
            btn.contentTintColor = [NSColor whiteColor];
        } else if (sel) {
            btn.layer.backgroundColor = [accent colorWithAlphaComponent:0.28].CGColor;
            btn.layer.borderColor = accent.CGColor;
            btn.contentTintColor = [NSColor whiteColor];
        } else {
            btn.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:0.08].CGColor;
            btn.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.15].CGColor;
            btn.contentTintColor = [NSColor colorWithWhite:1.0 alpha:0.82];
        }
    }
}

- (void)drawRect:(NSRect)dirtyRect {
    [super drawRect:dirtyRect];
    NSBezierPath *body = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(42, 6, 376, 152) xRadius:44 yRadius:44];
    [[NSColor colorWithWhite:1.0 alpha:0.03] setFill];
    [body fill];
    [[NSColor colorWithWhite:1.0 alpha:0.10] setStroke];
    body.lineWidth = 1.25;
    [body stroke];
}
@end

@implementation LVBindingEditor {
    LVBindings *_draft;
    NSPanel *_panel;
    NSSegmentedControl *_tabs;
    NSPopUpButton *_presetMenu;
    NSTextField *_devicePill;

    // Mouse tuning strip
    NSView *_mouseStrip;
    NSSlider *_sensSlider;
    NSTextField *_sensValueLabel;
    NSButton *_invertYCheck;
    NSButton *_videoShortcutCheck;

    // Gamepad preview card
    NSView *_gamepadHeader;
    LVGamepadDiagramView *_gamepadDiagram;
    NSTextField *_gamepadActiveLabel;
    NSSlider *_deadzoneSlider;
    NSTextField *_deadzoneValueLabel;

    NSScrollView *_scrollView;
    LVFlippedView *_listDoc;
    NSTextField *_statusLabel;
    NSButton *_cancelBtn;
    NSButton *_saveBtn;

    NSMutableArray<LVKeySlotView *> *_slotViews;
    NSMutableDictionary<NSNumber *, NSButton *> *_gamepadListenButtons;
    NSMutableDictionary<NSNumber *, NSPopUpButton *> *_gamepadPopups;
    NSMutableDictionary<NSNumber *, NSView *> *_gamepadRowViews;

    id _eventMonitor;
    NSTimer *_padTimer;
    BOOL _gamepadTab;
    BOOL _listening;
    LVControl _listenControl;
    NSInteger _listenSlot;
    uint32_t _previousPadButtons;
}

- (instancetype)initWithBindings:(LVBindings *)bindings {
    if ((self = [super init])) {
        _draft = [bindings copy];
        _listenControl = (LVControl)LVNoBinding;
        _listenSlot = LVNoBinding;
    }
    return self;
}

- (void)presentForWindow:(NSWindow *)window completion:(void (^)(LVBindings *))completion {
    _panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 860, 620)
                                       styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskResizable
                                         backing:NSBackingStoreBuffered defer:NO];
    _panel.title = LVL(@"Controls Settings", @"Настройка управления");
    _panel.minSize = NSMakeSize(760, 520);
    _panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameVibrantDark];

    NSVisualEffectView *root = [[NSVisualEffectView alloc] initWithFrame:_panel.contentView.bounds];
    root.material = NSVisualEffectMaterialHUDWindow;
    root.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    root.state = NSVisualEffectStateActive;
    root.appearance = [NSAppearance appearanceNamed:NSAppearanceNameVibrantDark];
    _panel.contentView = root;

    _slotViews = [NSMutableArray array];
    _gamepadListenButtons = [NSMutableDictionary dictionary];
    _gamepadPopups = [NSMutableDictionary dictionary];
    _gamepadRowViews = [NSMutableDictionary dictionary];

    [self buildHeaderIn:root];
    [self buildMouseStripIn:root];
    [self buildGamepadHeaderIn:root];
    [self buildScrollListIn:root];
    [self buildFooterIn:root];
    [self layoutChromeIn:root];
    [self reloadTabContent];

    __weak typeof(self) weakSelf = self;
    NSEventMask mask = NSEventMaskKeyDown | NSEventMaskFlagsChanged |
                       NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown |
                       NSEventMaskOtherMouseDown | NSEventMaskScrollWheel;
    _eventMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:mask handler:^NSEvent *(NSEvent *event) {
        return [weakSelf captureEvent:event] ? nil : event;
    }];

    [window beginSheet:_panel completionHandler:^(NSModalResponse result) {
        LVBindingEditor *strong = weakSelf;
        if (!strong) return;
        if (strong->_eventMonitor) {
            [NSEvent removeMonitor:strong->_eventMonitor];
            strong->_eventMonitor = nil;
        }
        [strong->_padTimer invalidate];
        strong->_padTimer = nil;
        completion(result == NSModalResponseOK ? strong->_draft : nil);
    }];
}

- (void)buildHeaderIn:(NSView *)root {
    NSTextField *title = [NSTextField labelWithString:LVL(@"Controls", @"Управление")];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.font = [NSFont systemFontOfSize:20 weight:NSFontWeightBold];
    title.textColor = [NSColor colorWithWhite:1.0 alpha:0.96];
    title.tag = 1001;
    [root addSubview:title];

    _devicePill = [NSTextField labelWithString:[self deviceSummaryText]];
    _devicePill.translatesAutoresizingMaskIntoConstraints = NO;
    _devicePill.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    _devicePill.textColor = [NSColor colorWithWhite:1.0 alpha:0.62];
    [root addSubview:_devicePill];

    _tabs = [NSSegmentedControl segmentedControlWithLabels:@[LVL(@"Keyboard & Mouse", @"Клавиатура и мышь"), LVL(@"Gamepad", @"Геймпад")]
                                              trackingMode:NSSegmentSwitchTrackingSelectOne
                                                    target:self action:@selector(changeTab:)];
    _tabs.translatesAutoresizingMaskIntoConstraints = NO;
    _tabs.selectedSegment = 0;
    [root addSubview:_tabs];

    _presetMenu = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:YES];
    _presetMenu.translatesAutoresizingMaskIntoConstraints = NO;
    [_presetMenu addItemWithTitle:LVL(@"Layout Preset ▾", @"Пресет раскладки ▾")];
    [_presetMenu addItemWithTitle:LVL(@"PC & Mouse (Enter / E → A, WASD)", @"ПК и мышь (Enter / E → A, WASD)")];
    _presetMenu.lastItem.tag = LVControlPresetShooter;
    [_presetMenu addItemWithTitle:LVL(@"Classic / Platformer (Enter / X → A, Arrows)", @"Классика / Платформер (Enter / X → A, Стрелки)")];
    _presetMenu.lastItem.tag = LVControlPresetClassic;
    _presetMenu.target = self;
    _presetMenu.action = @selector(applyPresetFromMenu:);
    [root addSubview:_presetMenu];
}

- (NSString *)deviceSummaryText {
    NSArray<GCController *> *pads = GCController.controllers;
    if (pads.count > 0) {
        NSString *name = pads.firstObject.vendorName.length ? pads.firstObject.vendorName : LVL(@"Mac Gamepad", @"Геймпад Mac");
        return [NSString stringWithFormat:LVL(@"Keyboard & Mouse · %@", @"Клавиатура и мышь · %@"), name];
    }
    return LVL(@"Keyboard & Mouse · no gamepad connected", @"Клавиатура и мышь · геймпад не подключён");
}

- (void)buildMouseStripIn:(NSView *)root {
    _mouseStrip = [NSView new];
    _mouseStrip.translatesAutoresizingMaskIntoConstraints = NO;
    _mouseStrip.wantsLayer = YES;
    _mouseStrip.layer.cornerRadius = 11.0;
    _mouseStrip.layer.cornerCurve = kCACornerCurveContinuous;
    _mouseStrip.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:0.05].CGColor;
    _mouseStrip.layer.borderWidth = 1.0;
    _mouseStrip.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.09].CGColor;
    [root addSubview:_mouseStrip];

    NSTextField *lbl = [NSTextField labelWithString:LVL(@"Mouse Sensitivity", @"Чувствительность мыши")];
    lbl.translatesAutoresizingMaskIntoConstraints = NO;
    lbl.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightSemibold];
    lbl.textColor = [NSColor colorWithWhite:1.0 alpha:0.9];
    [_mouseStrip addSubview:lbl];

    _sensSlider = [NSSlider sliderWithValue:_draft.mouseSensitivityPercent minValue:50 maxValue:400 target:self action:@selector(sensitivityChanged:)];
    _sensSlider.translatesAutoresizingMaskIntoConstraints = NO;
    _sensSlider.continuous = YES;
    [_mouseStrip addSubview:_sensSlider];

    _sensValueLabel = [NSTextField labelWithString:[NSString stringWithFormat:@"%ld%%", (long)_draft.mouseSensitivityPercent]];
    _sensValueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _sensValueLabel.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightSemibold];
    _sensValueLabel.textColor = [NSColor colorWithSRGBRed:0.42 green:0.78 blue:1.0 alpha:1.0];
    _sensValueLabel.alignment = NSTextAlignmentRight;
    [_mouseStrip addSubview:_sensValueLabel];

    _invertYCheck = [NSButton checkboxWithTitle:LVL(@"Invert Y", @"Инверсия Y") target:self action:@selector(invertYChanged:)];
    _invertYCheck.translatesAutoresizingMaskIntoConstraints = NO;
    _invertYCheck.state = _draft.invertMouseY ? NSControlStateValueOn : NSControlStateValueOff;
    [_mouseStrip addSubview:_invertYCheck];

    _videoShortcutCheck = [NSButton checkboxWithTitle:LVL(@"Keys 0–5 for video", @"Клавиши 0–5 для видео") target:self action:@selector(videoShortcutsChanged:)];
    _videoShortcutCheck.translatesAutoresizingMaskIntoConstraints = NO;
    _videoShortcutCheck.toolTip = LVL(@"When keyboard is captured, 0–5 control LiteView video modes. Disable to pass those keys to the game.", @"При захвате клавиатуры 0–5 управляют режимами LiteView. Отключите, чтобы передавать эти клавиши в игру.");
    [_mouseStrip addSubview:_videoShortcutCheck];

    NSTextField *colHdr = [NSTextField labelWithString:LVL(@"Primary   ·   Alt   ·   3rd Key", @"Основная   ·   Доп.   ·   3-я клавиша")];
    colHdr.translatesAutoresizingMaskIntoConstraints = NO;
    colHdr.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    colHdr.textColor = [NSColor colorWithWhite:1.0 alpha:0.48];
    [_mouseStrip addSubview:colHdr];

    [NSLayoutConstraint activateConstraints:@[
        [lbl.leadingAnchor constraintEqualToAnchor:_mouseStrip.leadingAnchor constant:14],
        [lbl.centerYAnchor constraintEqualToAnchor:_mouseStrip.centerYAnchor],
        [_sensSlider.leadingAnchor constraintEqualToAnchor:lbl.trailingAnchor constant:10],
        [_sensSlider.centerYAnchor constraintEqualToAnchor:_mouseStrip.centerYAnchor],
        [_sensSlider.widthAnchor constraintEqualToConstant:160],
        [_sensValueLabel.leadingAnchor constraintEqualToAnchor:_sensSlider.trailingAnchor constant:8],
        [_sensValueLabel.centerYAnchor constraintEqualToAnchor:_mouseStrip.centerYAnchor],
        [_sensValueLabel.widthAnchor constraintEqualToConstant:44],
        [_invertYCheck.leadingAnchor constraintEqualToAnchor:_sensValueLabel.trailingAnchor constant:14],
        [_invertYCheck.centerYAnchor constraintEqualToAnchor:_mouseStrip.centerYAnchor],
        [_videoShortcutCheck.leadingAnchor constraintEqualToAnchor:_invertYCheck.trailingAnchor constant:14],
        [_videoShortcutCheck.centerYAnchor constraintEqualToAnchor:_mouseStrip.centerYAnchor],
        [colHdr.leadingAnchor constraintGreaterThanOrEqualToAnchor:_videoShortcutCheck.trailingAnchor constant:8],
        [colHdr.trailingAnchor constraintEqualToAnchor:_mouseStrip.trailingAnchor constant:-14],
        [colHdr.centerYAnchor constraintEqualToAnchor:_mouseStrip.centerYAnchor],
    ]];
}

- (void)buildGamepadHeaderIn:(NSView *)root {
    _gamepadHeader = [NSView new];
    _gamepadHeader.translatesAutoresizingMaskIntoConstraints = NO;
    _gamepadHeader.hidden = YES;
    [root addSubview:_gamepadHeader];

    _gamepadDiagram = [[LVGamepadDiagramView alloc] initWithFrame:NSMakeRect(0, 0, 460, 184)];
    _gamepadDiagram.translatesAutoresizingMaskIntoConstraints = NO;
    __weak typeof(self) weakSelf = self;
    _gamepadDiagram.onSelectControl = ^(LVControl c) {
        [weakSelf startGamepadListenForControl:c];
    };
    [_gamepadHeader addSubview:_gamepadDiagram];

    NSTextField *infoTitle = [NSTextField labelWithString:LVL(@"Switch Pro Layout", @"Схема Switch Pro")];
    infoTitle.translatesAutoresizingMaskIntoConstraints = NO;
    infoTitle.font = [NSFont systemFontOfSize:14 weight:NSFontWeightSemibold];
    infoTitle.textColor = [NSColor colorWithWhite:1.0 alpha:0.94];
    [_gamepadHeader addSubview:infoTitle];

    _gamepadActiveLabel = [NSTextField wrappingLabelWithString:LVL(@"Click a button on the diagram or list below, then press a button on your Mac gamepad (or pick from the menu).", @"Нажми кнопку на схеме или в списке ниже, затем нажми кнопку на геймпаде Mac (или выбери из меню).")];
    _gamepadActiveLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _gamepadActiveLabel.font = [NSFont systemFontOfSize:12];
    _gamepadActiveLabel.textColor = [NSColor colorWithWhite:1.0 alpha:0.65];
    [_gamepadHeader addSubview:_gamepadActiveLabel];

    NSTextField *dzLabel = [NSTextField labelWithString:LVL(@"Stick Deadzone", @"Мёртвая зона стиков")];
    dzLabel.translatesAutoresizingMaskIntoConstraints = NO;
    dzLabel.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    dzLabel.textColor = [NSColor colorWithWhite:1.0 alpha:0.85];
    [_gamepadHeader addSubview:dzLabel];

    _deadzoneSlider = [NSSlider sliderWithValue:15 minValue:5 maxValue:30 target:self action:@selector(deadzoneChanged:)];
    _deadzoneSlider.translatesAutoresizingMaskIntoConstraints = NO;
    _deadzoneSlider.continuous = YES;
    _deadzoneSlider.toolTip = LVL(@"Increase deadzone if your gamepad drifts or characters move on their own", @"Увеличьте, если стики дрифтят или персонаж двигается сам");
    [_gamepadHeader addSubview:_deadzoneSlider];

    _deadzoneValueLabel = [NSTextField labelWithString:@"15%"];
    _deadzoneValueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _deadzoneValueLabel.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightSemibold];
    _deadzoneValueLabel.textColor = [NSColor colorWithWhite:1.0 alpha:0.9];
    _deadzoneValueLabel.alignment = NSTextAlignmentRight;
    [_gamepadHeader addSubview:_deadzoneValueLabel];

    [NSLayoutConstraint activateConstraints:@[
        [_gamepadDiagram.leadingAnchor constraintEqualToAnchor:_gamepadHeader.leadingAnchor],
        [_gamepadDiagram.topAnchor constraintEqualToAnchor:_gamepadHeader.topAnchor],
        [_gamepadDiagram.bottomAnchor constraintEqualToAnchor:_gamepadHeader.bottomAnchor],
        [_gamepadDiagram.widthAnchor constraintEqualToConstant:460],
        [_gamepadDiagram.heightAnchor constraintEqualToConstant:184],

        [infoTitle.leadingAnchor constraintEqualToAnchor:_gamepadDiagram.trailingAnchor constant:16],
        [infoTitle.topAnchor constraintEqualToAnchor:_gamepadHeader.topAnchor constant:14],
        [infoTitle.trailingAnchor constraintEqualToAnchor:_gamepadHeader.trailingAnchor],

        [_gamepadActiveLabel.leadingAnchor constraintEqualToAnchor:infoTitle.leadingAnchor],
        [_gamepadActiveLabel.topAnchor constraintEqualToAnchor:infoTitle.bottomAnchor constant:6],
        [_gamepadActiveLabel.trailingAnchor constraintEqualToAnchor:_gamepadHeader.trailingAnchor],

        [dzLabel.leadingAnchor constraintEqualToAnchor:infoTitle.leadingAnchor],
        [dzLabel.topAnchor constraintEqualToAnchor:_gamepadActiveLabel.bottomAnchor constant:12],

        [_deadzoneValueLabel.trailingAnchor constraintEqualToAnchor:_gamepadHeader.trailingAnchor constant:-4],
        [_deadzoneValueLabel.centerYAnchor constraintEqualToAnchor:dzLabel.centerYAnchor],
        [_deadzoneValueLabel.widthAnchor constraintEqualToConstant:38],

        [_deadzoneSlider.leadingAnchor constraintEqualToAnchor:infoTitle.leadingAnchor],
        [_deadzoneSlider.trailingAnchor constraintEqualToAnchor:_gamepadHeader.trailingAnchor],
        [_deadzoneSlider.topAnchor constraintEqualToAnchor:dzLabel.bottomAnchor constant:4],
    ]];
}

- (void)buildScrollListIn:(NSView *)root {
    _scrollView = [NSScrollView new];
    _scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    _scrollView.drawsBackground = NO;
    _scrollView.hasVerticalScroller = YES;
    _scrollView.autohidesScrollers = YES;
    _scrollView.borderType = NSNoBorder;
    [root addSubview:_scrollView];

    _listDoc = [LVFlippedView new];
    _listDoc.translatesAutoresizingMaskIntoConstraints = NO;
    _scrollView.documentView = _listDoc;

    [NSLayoutConstraint activateConstraints:@[
        [_listDoc.leadingAnchor constraintEqualToAnchor:_scrollView.contentView.leadingAnchor],
        [_listDoc.trailingAnchor constraintEqualToAnchor:_scrollView.contentView.trailingAnchor],
        [_listDoc.topAnchor constraintEqualToAnchor:_scrollView.contentView.topAnchor],
    ]];
}

- (void)buildFooterIn:(NSView *)root {
    NSButton *resetBtn = [NSButton buttonWithTitle:LVL(@"Reset Preset", @"Сбросить пресет") target:self action:@selector(resetCurrentTab:)];
    resetBtn.translatesAutoresizingMaskIntoConstraints = NO;
    resetBtn.bezelStyle = NSBezelStyleRounded;
    resetBtn.tag = 1002;
    [root addSubview:resetBtn];

    _statusLabel = [NSTextField labelWithString:LVL(@"Click any slot and press a key, mouse button, or scroll wheel", @"Кликни по любому слоту и нажми клавишу, кнопку мыши или колесо")];
    _statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _statusLabel.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    _statusLabel.textColor = [NSColor colorWithWhite:1.0 alpha:0.64];
    _statusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [root addSubview:_statusLabel];

    _cancelBtn = [NSButton buttonWithTitle:LVL(@"Cancel", @"Отмена") target:self action:@selector(cancel:)];
    _cancelBtn.translatesAutoresizingMaskIntoConstraints = NO;
    _cancelBtn.bezelStyle = NSBezelStyleRounded;
    _cancelBtn.keyEquivalent = @"\e";
    [root addSubview:_cancelBtn];

    _saveBtn = [NSButton buttonWithTitle:LVL(@"Save", @"Сохранить") target:self action:@selector(save:)];
    _saveBtn.translatesAutoresizingMaskIntoConstraints = NO;
    _saveBtn.bezelStyle = NSBezelStyleRounded;
    _saveBtn.keyEquivalent = @"\r";
    [root addSubview:_saveBtn];
}

- (void)layoutChromeIn:(NSView *)root {
    NSView *title = [root viewWithTag:1001];
    NSView *resetBtn = [root viewWithTag:1002];

    [NSLayoutConstraint activateConstraints:@[
        [title.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:22],
        [title.topAnchor constraintEqualToAnchor:root.topAnchor constant:16],

        [_devicePill.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [_devicePill.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:2],

        [_tabs.centerYAnchor constraintEqualToAnchor:title.centerYAnchor constant:6],
        [_tabs.centerXAnchor constraintEqualToAnchor:root.centerXAnchor],

        [_presetMenu.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-22],
        [_presetMenu.centerYAnchor constraintEqualToAnchor:_tabs.centerYAnchor],

        [_mouseStrip.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:22],
        [_mouseStrip.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-22],
        [_mouseStrip.topAnchor constraintEqualToAnchor:_devicePill.bottomAnchor constant:12],
        [_mouseStrip.heightAnchor constraintEqualToConstant:44],

        [_gamepadHeader.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:22],
        [_gamepadHeader.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-22],
        [_gamepadHeader.topAnchor constraintEqualToAnchor:_devicePill.bottomAnchor constant:12],

        [resetBtn.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:22],
        [resetBtn.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-16],

        [_saveBtn.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-22],
        [_saveBtn.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-16],
        [_saveBtn.widthAnchor constraintEqualToConstant:104],

        [_cancelBtn.trailingAnchor constraintEqualToAnchor:_saveBtn.leadingAnchor constant:-8],
        [_cancelBtn.bottomAnchor constraintEqualToAnchor:_saveBtn.bottomAnchor],
        [_cancelBtn.widthAnchor constraintEqualToConstant:88],

        [_statusLabel.leadingAnchor constraintEqualToAnchor:resetBtn.trailingAnchor constant:14],
        [_statusLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_cancelBtn.leadingAnchor constant:-14],
        [_statusLabel.centerYAnchor constraintEqualToAnchor:resetBtn.centerYAnchor],

        [_scrollView.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:22],
        [_scrollView.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-22],
        [_scrollView.bottomAnchor constraintEqualToAnchor:resetBtn.topAnchor constant:-14],
    ]];

    // Top constraint of scrollView adapts depending on active tab
    NSLayoutConstraint *topKeyboard = [_scrollView.topAnchor constraintEqualToAnchor:_mouseStrip.bottomAnchor constant:10];
    topKeyboard.priority = NSLayoutPriorityDefaultHigh;
    topKeyboard.identifier = @"topKeyboard";
    topKeyboard.active = YES;
}

- (void)updateScrollTopConstraint {
    for (NSLayoutConstraint *c in _panel.contentView.constraints) {
        if ([c.identifier isEqualToString:@"topConstraintTab"]) c.active = NO;
    }
    NSView *anchor = _gamepadTab ? _gamepadHeader : _mouseStrip;
    NSLayoutConstraint *top = [_scrollView.topAnchor constraintEqualToAnchor:anchor.bottomAnchor constant:10];
    top.identifier = @"topConstraintTab";
    top.active = YES;
}

- (NSView *)makeBadgeForControl:(LVControl)c {
    NSView *pill = [NSView new];
    pill.translatesAutoresizingMaskIntoConstraints = NO;
    pill.wantsLayer = YES;
    pill.layer.cornerRadius = 7.0;
    pill.layer.cornerCurve = kCACornerCurveContinuous;
    NSColor *col = badgeColorForControl(c);
    pill.layer.backgroundColor = [col colorWithAlphaComponent:0.20].CGColor;
    pill.layer.borderWidth = 1.0;
    pill.layer.borderColor = [col colorWithAlphaComponent:0.55].CGColor;

    NSTextField *lbl = [NSTextField labelWithString:LVControlLabel(c)];
    lbl.translatesAutoresizingMaskIntoConstraints = NO;
    lbl.alignment = NSTextAlignmentCenter;
    lbl.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightBold];
    lbl.textColor = [col blendedColorWithFraction:0.35 ofColor:NSColor.whiteColor] ?: col;
    [pill addSubview:lbl];

    [NSLayoutConstraint activateConstraints:@[
        [pill.widthAnchor constraintEqualToConstant:58],
        [pill.heightAnchor constraintEqualToConstant:26],
        [lbl.centerXAnchor constraintEqualToAnchor:pill.centerXAnchor],
        [lbl.centerYAnchor constraintEqualToAnchor:pill.centerYAnchor],
    ]];
    return pill;
}

- (void)reloadTabContent {
    for (NSView *sub in [_listDoc.subviews copy]) [sub removeFromSuperview];
    [_slotViews removeAllObjects];
    [_gamepadListenButtons removeAllObjects];
    [_gamepadPopups removeAllObjects];
    [_gamepadRowViews removeAllObjects];

    _mouseStrip.hidden = _gamepadTab;
    _presetMenu.hidden = _gamepadTab;
    _gamepadHeader.hidden = !_gamepadTab;
    [self updateScrollTopConstraint];

    NSStackView *stack = [NSStackView new];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 6.0;
    [_listDoc addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:_listDoc.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:_listDoc.trailingAnchor constant:-4],
        [stack.topAnchor constraintEqualToAnchor:_listDoc.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:_listDoc.bottomAnchor constant:-8],
    ]];

    if (!_gamepadTab) {
        [self populateKeyboardMouseSectionsInto:stack];
    } else {
        [self populateGamepadSectionsInto:stack];
    }
    [self refreshValues];
}

- (void)addSectionHeader:(NSString *)title to:(NSStackView *)stack {
    NSTextField *hdr = [NSTextField labelWithString:title];
    hdr.font = [NSFont systemFontOfSize:10.5 weight:NSFontWeightBold];
    hdr.textColor = [NSColor colorWithWhite:1.0 alpha:0.46];
    [stack addArrangedSubview:hdr];
    if (stack.arrangedSubviews.count > 1) {
        [stack setCustomSpacing:12.0 afterView:stack.arrangedSubviews[stack.arrangedSubviews.count - 2]];
    }
}

- (NSView *)makeKeyboardRowForControl:(LVControl)c {
    NSView *row = [NSView new];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.wantsLayer = YES;
    row.layer.cornerRadius = 10.0;
    row.layer.cornerCurve = kCACornerCurveContinuous;
    row.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:0.045].CGColor;
    row.layer.borderWidth = 1.0;
    row.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.07].CGColor;

    NSView *badge = [self makeBadgeForControl:c];
    [row addSubview:badge];

    NSTextField *desc = [NSTextField labelWithString:LVControlDescription(c)];
    desc.translatesAutoresizingMaskIntoConstraints = NO;
    desc.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    desc.textColor = [NSColor colorWithWhite:1.0 alpha:0.92];
    desc.lineBreakMode = NSLineBreakByTruncatingTail;
    [row addSubview:desc];

    __weak typeof(self) weakSelf = self;
    LVKeySlotView *slot0 = [[LVKeySlotView alloc] initWithControl:c slot:0 compact:NO];
    LVKeySlotView *slot1 = [[LVKeySlotView alloc] initWithControl:c slot:1 compact:NO];
    LVKeySlotView *slot2 = [[LVKeySlotView alloc] initWithControl:c slot:2 compact:YES];
    for (LVKeySlotView *sv in @[slot0, slot1, slot2]) {
        sv.onPick = ^(LVControl ctrl, NSInteger slot) { [weakSelf startKeyboardListenForControl:ctrl slot:slot]; };
        sv.onClear = ^(LVControl ctrl, NSInteger slot) { [weakSelf clearKeyboardSlot:slot control:ctrl]; };
        [row addSubview:sv];
        [_slotViews addObject:sv];
    }

    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintEqualToConstant:42],
        [badge.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:10],
        [badge.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],

        [desc.leadingAnchor constraintEqualToAnchor:badge.trailingAnchor constant:12],
        [desc.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [desc.trailingAnchor constraintLessThanOrEqualToAnchor:slot0.leadingAnchor constant:-10],

        [slot2.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-10],
        [slot2.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [slot2.widthAnchor constraintEqualToConstant:92],
        [slot2.heightAnchor constraintEqualToConstant:28],

        [slot1.trailingAnchor constraintEqualToAnchor:slot2.leadingAnchor constant:-6],
        [slot1.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [slot1.widthAnchor constraintEqualToConstant:112],
        [slot1.heightAnchor constraintEqualToConstant:28],

        [slot0.trailingAnchor constraintEqualToAnchor:slot1.leadingAnchor constant:-6],
        [slot0.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [slot0.widthAnchor constraintEqualToConstant:112],
        [slot0.heightAnchor constraintEqualToConstant:28],
    ]];
    return row;
}

- (void)populateKeyboardMouseSectionsInto:(NSStackView *)stack {
    struct Section { NSString *title; const LVControl *items; NSUInteger count; };
    static const LVControl actions[] = { LVControlA, LVControlB, LVControlX, LVControlY };
    static const LVControl stick[]   = { LVControlWalkUp, LVControlWalkDown, LVControlWalkLeft, LVControlWalkRight, LVControlLStick, LVControlRStick };
    static const LVControl triggers[]= { LVControlL, LVControlR, LVControlZL, LVControlZR };
    static const LVControl dpad[]    = { LVControlUp, LVControlDown, LVControlLeft, LVControlRight };
    static const LVControl sys[]     = { LVControlPlus, LVControlMinus, LVControlHome };

    const struct Section sections[] = {
        {LVL(@"FACE BUTTONS (ABXY)", @"ОСНОВНЫЕ ДЕЙСТВИЯ (ABXY)"), actions, 4},
        {LVL(@"MOVEMENT & STICKS", @"ДВИЖЕНИЕ И СТИКИ"), stick, 6},
        {LVL(@"BUMPERS & TRIGGERS", @"БАМПЕРЫ И КУРКИ"), triggers, 4},
        {LVL(@"D-PAD", @"КРЕСТОВИНА"), dpad, 4},
        {LVL(@"SYSTEM", @"СИСТЕМА"), sys, 3},
    };
    for (unsigned s = 0; s < 5; ++s) {
        [self addSectionHeader:sections[s].title to:stack];
        for (NSUInteger i = 0; i < sections[s].count; ++i) {
            NSView *row = [self makeKeyboardRowForControl:sections[s].items[i]];
            [stack addArrangedSubview:row];
            [row.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
        }
    }
}

- (NSView *)makeGamepadRowForControl:(LVControl)c {
    NSView *row = [NSView new];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.wantsLayer = YES;
    row.layer.cornerRadius = 10.0;
    row.layer.cornerCurve = kCACornerCurveContinuous;
    row.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:0.045].CGColor;
    row.layer.borderWidth = 1.0;
    row.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.07].CGColor;

    NSView *badge = [self makeBadgeForControl:c];
    [row addSubview:badge];

    NSTextField *desc = [NSTextField labelWithString:LVControlDescription(c)];
    desc.translatesAutoresizingMaskIntoConstraints = NO;
    desc.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    desc.textColor = [NSColor colorWithWhite:1.0 alpha:0.92];
    [row addSubview:desc];

    NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    popup.translatesAutoresizingMaskIntoConstraints = NO;
    popup.tag = c;
    popup.target = self;
    popup.action = @selector(selectGamepadFromPopup:);
    [popup addItemWithTitle:LVL(@"Unassigned", @"Не назначено")];
    popup.lastItem.tag = LVNoBinding;
    for (NSInteger i = 0; i < LVGamepadButtonCount(); ++i) {
        [popup addItemWithTitle:LVGamepadButtonName(i)];
        popup.lastItem.tag = i;
    }
    [row addSubview:popup];

    NSButton *listen = [NSButton buttonWithTitle:LVL(@"Press on Pad", @"Нажать на паде") target:self action:@selector(gamepadListenClicked:)];
    listen.translatesAutoresizingMaskIntoConstraints = NO;
    listen.bezelStyle = NSBezelStyleRounded;
    listen.tag = c;
    [row addSubview:listen];

    _gamepadRowViews[@(c)] = row;
    _gamepadPopups[@(c)] = popup;
    _gamepadListenButtons[@(c)] = listen;

    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintEqualToConstant:42],
        [badge.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:10],
        [badge.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [desc.leadingAnchor constraintEqualToAnchor:badge.trailingAnchor constant:12],
        [desc.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [desc.trailingAnchor constraintLessThanOrEqualToAnchor:popup.leadingAnchor constant:-10],

        [listen.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-10],
        [listen.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [listen.widthAnchor constraintEqualToConstant:126],

        [popup.trailingAnchor constraintEqualToAnchor:listen.leadingAnchor constant:-8],
        [popup.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [popup.widthAnchor constraintEqualToConstant:210],
    ]];
    return row;
}

- (void)populateGamepadSectionsInto:(NSStackView *)stack {
    static const LVControl actions[]  = { LVControlA, LVControlB, LVControlX, LVControlY };
    static const LVControl triggers[] = { LVControlL, LVControlR, LVControlZL, LVControlZR, LVControlLStick, LVControlRStick };
    static const LVControl dpad[]     = { LVControlUp, LVControlDown, LVControlLeft, LVControlRight };
    static const LVControl sys[]      = { LVControlPlus, LVControlMinus, LVControlHome };
    const struct { NSString *title; const LVControl *items; NSUInteger count; } sections[] = {
        {LVL(@"ACTIONS (ABXY)", @"ДЕЙСТВИЯ (ABXY)"), actions, 4},
        {LVL(@"BUMPERS, TRIGGERS & STICKS", @"БАМПЕРЫ, КУРКИ И СТИКИ"), triggers, 6},
        {LVL(@"D-PAD", @"КРЕСТОВИНА"), dpad, 4},
        {LVL(@"SYSTEM", @"СИСТЕМА"), sys, 3},
    };
    for (unsigned s = 0; s < 4; ++s) {
        [self addSectionHeader:sections[s].title to:stack];
        for (NSUInteger i = 0; i < sections[s].count; ++i) {
            NSView *row = [self makeGamepadRowForControl:sections[s].items[i]];
            [stack addArrangedSubview:row];
            [row.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
        }
    }
}

- (void)refreshValues {
    _devicePill.stringValue = [self deviceSummaryText];
    _videoShortcutCheck.state = _draft.videoShortcutsWhileCaptured ? NSControlStateValueOn : NSControlStateValueOff;
    _sensSlider.integerValue = _draft.mouseSensitivityPercent;
    _sensValueLabel.stringValue = [NSString stringWithFormat:@"%ld%%", (long)_draft.mouseSensitivityPercent];
    _invertYCheck.state = _draft.invertMouseY ? NSControlStateValueOn : NSControlStateValueOff;
    _deadzoneSlider.integerValue = _draft.gamepadDeadzonePercent;
    _deadzoneValueLabel.stringValue = [NSString stringWithFormat:@"%ld%%", (long)_draft.gamepadDeadzonePercent];

    for (LVKeySlotView *sv in _slotViews) {
        sv.inputCode = [_draft inputForControl:sv.control slot:sv.slot];
        sv.listening = (_listening && !_gamepadTab && _listenControl == sv.control && _listenSlot == sv.slot);
    }

    for (NSNumber *key in _gamepadPopups) {
        LVControl c = (LVControl)key.integerValue;
        NSPopUpButton *popup = _gamepadPopups[key];
        [popup selectItemWithTag:[_draft gamepadForControl:c]];
        NSButton *btn = _gamepadListenButtons[key];
        BOOL activeListen = (_listening && _gamepadTab && _listenControl == c);
        btn.title = activeListen ? LVL(@"Waiting…", @"Жду кнопку…") : LVL(@"Press on Pad", @"Нажать на паде");
        NSView *row = _gamepadRowViews[key];
        if (activeListen) {
            row.layer.borderColor = [NSColor colorWithSRGBRed:0.25 green:0.75 blue:1.0 alpha:0.9].CGColor;
            row.layer.backgroundColor = [NSColor colorWithSRGBRed:0.04 green:0.52 blue:1.0 alpha:0.14].CGColor;
        } else {
            row.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.07].CGColor;
            row.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:0.045].CGColor;
        }
    }
}

- (void)stopListening {
    _listening = NO;
    _listenControl = (LVControl)LVNoBinding;
    _listenSlot = LVNoBinding;
    if (!_gamepadTab) {
        [_padTimer invalidate];
        _padTimer = nil;
    }
    _cancelBtn.keyEquivalent = @"\e";
    _saveBtn.keyEquivalent = @"\r";
}

- (void)startKeyboardListenForControl:(LVControl)control slot:(NSInteger)slot {
    [self stopListening];
    _listening = YES;
    _listenControl = control;
    _listenSlot = slot;
    _cancelBtn.keyEquivalent = @"";
    _saveBtn.keyEquivalent = @"";
    _statusLabel.stringValue = [NSString stringWithFormat:LVL(@"Binding \"%@\": press a key, mouse button (click slot = LMB), or Esc", @"Назначение для «%@»: нажми клавишу, мышь (клик в слот = ЛКМ) или Esc"), LVControlLabel(control)];
    [self refreshValues];
}

- (void)clearKeyboardSlot:(NSInteger)slot control:(LVControl)control {
    [self stopListening];
    [_draft clearInputSlot:slot forControl:control];
    _statusLabel.stringValue = [NSString stringWithFormat:LVL(@"Slot %ld for \"%@\" cleared", @"Слот %ld для «%@» очищен"), (long)(slot + 1), LVControlLabel(control)];
    [self refreshValues];
}

- (void)startGamepadListenForControl:(LVControl)control {
    [self stopListening];
    _listening = YES;
    _listenControl = control;
    _gamepadDiagram.selectedControl = control;
    _cancelBtn.keyEquivalent = @"";
    _saveBtn.keyEquivalent = @"";
    _previousPadButtons = [self allPressedButtons];
    _statusLabel.stringValue = [NSString stringWithFormat:LVL(@"Press a gamepad button for \"%@\" (Esc to cancel)", @"Нажми кнопку на геймпаде для «%@» (Esc — отмена)"), LVControlLabel(control)];
    [self refreshValues];
}

- (void)gamepadListenClicked:(NSButton *)sender {
    [self startGamepadListenForControl:(LVControl)sender.tag];
}

- (void)selectGamepadFromPopup:(NSPopUpButton *)sender {
    [self stopListening];
    LVControl c = (LVControl)sender.tag;
    [_draft assignGamepad:sender.selectedItem.tag forControl:c];
    _gamepadDiagram.selectedControl = c;
    [self refreshValues];
}

- (void)changeTab:(NSSegmentedControl *)sender {
    [self stopListening];
    _gamepadTab = sender.selectedSegment == 1;
    [_padTimer invalidate];
    _padTimer = nil;
    if (_gamepadTab) {
        _previousPadButtons = [self allPressedButtons];
        __weak typeof(self) weakSelf = self;
        _padTimer = [NSTimer scheduledTimerWithTimeInterval:0.03 repeats:YES block:^(NSTimer *timer) {
            [weakSelf pollGamepad];
        }];
        _statusLabel.stringValue = LVL(@"Press buttons on your gamepad — the active button will light up", @"Нажимай кнопки на геймпаде — активная кнопка подсветится на схеме");
    } else {
        _statusLabel.stringValue = LVL(@"Click any slot and press a key, mouse button, or scroll wheel", @"Кликни по любому слоту и нажми клавишу, кнопку мыши или колесо");
    }
    [self reloadTabContent];
}

- (void)applyPresetFromMenu:(NSPopUpButton *)sender {
    [self stopListening];
    LVControlPreset preset = (LVControlPreset)sender.selectedItem.tag;
    [_draft applyPreset:preset];
    _statusLabel.stringValue = preset == LVControlPresetClassic
        ? LVL(@"Applied \"Classic / Platformer\" preset (Enter / X → A)", @"Применён пресет «Классика / Платформер» (Enter / X → A)")
        : LVL(@"Applied \"PC & Mouse\" preset (Enter / E → A, WASD + Mouse)", @"Применён пресет «ПК и мышь» (Enter / E → A, WASD + Мышь)");
    [self refreshValues];
}

- (void)sensitivityChanged:(NSSlider *)sender {
    _draft.mouseSensitivityPercent = sender.integerValue;
    _sensValueLabel.stringValue = [NSString stringWithFormat:@"%ld%%", (long)_draft.mouseSensitivityPercent];
}

- (void)deadzoneChanged:(NSSlider *)sender {
    _draft.gamepadDeadzonePercent = sender.integerValue;
    _deadzoneValueLabel.stringValue = [NSString stringWithFormat:@"%ld%%", (long)_draft.gamepadDeadzonePercent];
}

- (void)invertYChanged:(NSButton *)sender {
    _draft.invertMouseY = (sender.state == NSControlStateValueOn);
}

- (void)videoShortcutsChanged:(NSButton *)sender {
    _draft.videoShortcutsWhileCaptured = (sender.state == NSControlStateValueOn);
}

- (void)resetCurrentTab:(id)sender {
    (void)sender;
    [self stopListening];
    LVBindings *defaults = [LVBindings new];
    if (!_gamepadTab) {
        [_draft applyPreset:LVControlPresetShooter];
        _draft.mouseSensitivityPercent = 100;
        _draft.invertMouseY = NO;
        _draft.videoShortcutsWhileCaptured = YES;
        _statusLabel.stringValue = LVL(@"Keyboard & mouse bindings reset to defaults", @"Раскладка клавиатуры и мыши сброшена к стандартной");
    } else {
        for (NSInteger i = 0; i < LVControlButtonCount; ++i)
            [_draft assignGamepad:[defaults gamepadForControl:i] forControl:i];
        _draft.gamepadDeadzonePercent = 15;
        _statusLabel.stringValue = LVL(@"Gamepad bindings reset to defaults", @"Раскладка геймпада сброшена к стандартной");
    }
    [self refreshValues];
}

- (uint32_t)allPressedButtons {
    uint32_t pressed = 0;
    for (GCController *controller in GCController.controllers)
        if (controller.extendedGamepad) pressed |= LVPressedGamepadButtons(controller.extendedGamepad);
    return pressed;
}

- (void)pollGamepad {
    const uint32_t current = [self allPressedButtons];
    _gamepadDiagram.livePressedMask = current;
    const uint32_t justPressed = current & ~_previousPadButtons;
    _previousPadButtons = current;
    if (_listening && _gamepadTab && justPressed && _listenControl >= 0) {
        NSInteger phys = __builtin_ctz(justPressed);
        [_draft assignGamepad:phys forControl:_listenControl];
        _statusLabel.stringValue = [NSString stringWithFormat:@"%@ → %@", LVGamepadButtonName(phys), LVControlLabel(_listenControl)];
        [self stopListening];
        [self refreshValues];
    }
}

- (LVKeySlotView *)activeSlotView {
    for (LVKeySlotView *sv in _slotViews) {
        if (sv.control == _listenControl && sv.slot == _listenSlot) return sv;
    }
    return nil;
}

- (void)commitKeyboardMouseInput:(NSInteger)inputCode {
    if (_listenControl < 0 || _listenSlot < 0) return;
    LVControl stolen = [_draft assignInput:inputCode forControl:_listenControl slot:_listenSlot];
    NSString *inName = LVInputName(inputCode);
    if (stolen != LVNoBinding) {
        _statusLabel.stringValue = [NSString stringWithFormat:LVL(@"\"%@\" bound to \"%@\" (unbound from \"%@\")", @"«%@» назначена на «%@» (снята с «%@»)"),
                                    inName, LVControlLabel(_listenControl), LVControlLabel(stolen)];
    } else {
        _statusLabel.stringValue = [NSString stringWithFormat:@"«%@» → «%@»", inName, LVControlLabel(_listenControl)];
    }
    [self stopListening];
    [self refreshValues];
}

- (BOOL)captureEvent:(NSEvent *)event {
    if (!_listening || event.window != _panel) return NO;

    if (event.type == NSEventTypeKeyDown && event.keyCode == kVK_Escape) {
        [self stopListening];
        _statusLabel.stringValue = LVL(@"Binding cancelled", @"Назначение отменено");
        [self refreshValues];
        return YES;
    }

    if (_gamepadTab) return (event.type == NSEventTypeKeyDown);

    if (event.type == NSEventTypeKeyDown) {
        const NSInteger code = LVBindingKeyCode(event.keyCode);
        if (code >= 0) [self commitKeyboardMouseInput:code];
        return YES;
    }

    if (event.type == NSEventTypeFlagsChanged) {
        const NSInteger code = LVBindingKeyCode(event.keyCode);
        const NSEventModifierFlags flag = LVBindingModifier(code);
        if (flag && (event.modifierFlags & flag)) {
            [self commitKeyboardMouseInput:code];
            return YES;
        }
        return NO;
    }

    if (event.type == NSEventTypeLeftMouseDown) {
        NSPoint p = event.locationInWindow;
        LVKeySlotView *active = [self activeSlotView];
        if (active) {
            NSRect r = [active convertRect:active.bounds toView:nil];
            if (NSPointInRect(p, r)) {
                [self commitKeyboardMouseInput:LVInputMouseLeft];
                return YES;
            }
        }
        // Clicking Cancel / Save / Reset / Tabs lets user exit cleanly instead of hijacking UI clicks.
        NSView *hit = [_panel.contentView hitTest:p];
        if ([hit isKindOfClass:[NSButton class]] || [hit isKindOfClass:[NSSegmentedControl class]] ||
            [hit isKindOfClass:[LVKeySlotView class]] || [hit.superview isKindOfClass:[LVKeySlotView class]]) {
            return NO;
        }
        [self commitKeyboardMouseInput:LVInputMouseLeft];
        return YES;
    }

    if (event.type == NSEventTypeRightMouseDown || event.type == NSEventTypeOtherMouseDown) {
        const NSInteger code = LVBindingMouseCode(event.buttonNumber);
        if (code >= 0) [self commitKeyboardMouseInput:code];
        return YES;
    }

    if (event.type == NSEventTypeScrollWheel && fabs(event.scrollingDeltaY) >= 0.4) {
        [self commitKeyboardMouseInput:(event.scrollingDeltaY > 0.0 ? LVInputWheelUp : LVInputWheelDown)];
        return YES;
    }

    return NO;
}

- (void)cancel:(id)sender {
    (void)sender;
    [self stopListening];
    [_panel.sheetParent endSheet:_panel returnCode:NSModalResponseCancel];
}

- (void)save:(id)sender {
    (void)sender;
    if (_listening) return;
    [_panel.sheetParent endSheet:_panel returnCode:NSModalResponseOK];
}
@end
