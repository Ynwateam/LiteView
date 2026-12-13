#import <Cocoa/Cocoa.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <CoreGraphics/CoreGraphics.h>
#import <GameController/GameController.h>
#import <ImageIO/ImageIO.h>
#import "BindingEditor.h"
#import "Input.h"
#import "Screen.h"
#import "L10n.h"
#import "Recorder.h"
#import "Stream.h"
#import <stdatomic.h>

enum {
    LVSoundCapacityFrames = 32768,
    LVSoundCapacityMask = LVSoundCapacityFrames - 1,
    LVSoundPrebufferFrames = 1536,
    LVSoundHighWaterFrames = 4096,
    LVSoundTrimTargetFrames = 2048,
    LVSoundFadeFrames = 64
};

@interface LVSound : NSObject
- (void)play:(NSData *)pcm;
- (void)stop;
@property(copy) NSString *issue;
@property(nonatomic) BOOL muted;
@end
@implementation LVSound {
    AVAudioEngine *_engine;
    AVAudioSourceNode *_source;
    AVAudioFormat *_format;
    int16_t *_ring;
    _Atomic NSUInteger _readPos;
    _Atomic NSUInteger _writePos;
    _Atomic BOOL _muted;
    BOOL _prebuffering;
    BOOL _wasMuted;
    NSUInteger _fadeIn;
}
- (instancetype)init {
    if ((self = [super init])) {
        atomic_init(&_readPos, 0);
        atomic_init(&_writePos, 0);
        atomic_init(&_muted, NO);
        _ring = calloc((size_t)LVSoundCapacityFrames * 2, sizeof(int16_t));
        _prebuffering = YES;
    }
    return self;
}
- (void)dealloc {
    [self stop];
    free(_ring);
    _ring = NULL;
}
- (BOOL)muted {
    return atomic_load_explicit(&_muted, memory_order_relaxed);
}
- (void)setMuted:(BOOL)muted {
    atomic_store_explicit(&_muted, muted, memory_order_relaxed);
}
- (void)stop {
    if (_source && _engine) [_engine detachNode:_source];
    _source = nil;
    [_engine stop];
    _engine = nil;
    atomic_store_explicit(&_readPos, 0, memory_order_relaxed);
    atomic_store_explicit(&_writePos, 0, memory_order_relaxed);
    _prebuffering = YES;
    _wasMuted = NO;
    _fadeIn = 0;
}
- (void)play:(NSData *)pcm {
    if (_issue || !_ring) return;
    if (!_engine) {
        _engine = [AVAudioEngine new];
        _format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:48000 channels:2];
        __unsafe_unretained LVSound *weakSelf = self;
        _source = [[AVAudioSourceNode alloc] initWithFormat:_format renderBlock:^OSStatus(BOOL *isSilence, const AudioTimeStamp *timestamp, AVAudioFrameCount frameCount, AudioBufferList *outputData) {
            (void)timestamp;
            float *outL = (float *)outputData->mBuffers[0].mData;
            float *outR = (float *)outputData->mBuffers[1].mData;
            if (!outL || !outR || !frameCount) return noErr;
            LVSound *s = weakSelf;
            if (!s || !s->_ring) {
                memset(outL, 0, frameCount * sizeof(float));
                memset(outR, 0, frameCount * sizeof(float));
                *isSilence = YES;
                return noErr;
            }
            NSUInteger w = atomic_load_explicit(&s->_writePos, memory_order_acquire);
            NSUInteger r = atomic_load_explicit(&s->_readPos, memory_order_relaxed);
            NSUInteger avail = w - r;
            if (avail > LVSoundHighWaterFrames) {
                NSUInteger drop = avail - LVSoundTrimTargetFrames;
                r += drop;
                avail -= drop;
                s->_fadeIn = LVSoundFadeFrames;
            }
            if (s->_prebuffering) {
                if (avail < LVSoundPrebufferFrames) {
                    atomic_store_explicit(&s->_readPos, r, memory_order_release);
                    memset(outL, 0, frameCount * sizeof(float));
                    memset(outR, 0, frameCount * sizeof(float));
                    *isSilence = YES;
                    return noErr;
                }
                s->_prebuffering = NO;
                s->_fadeIn = LVSoundFadeFrames;
            }
            NSUInteger take = MIN((NSUInteger)frameCount, avail);
            if (atomic_load_explicit(&s->_muted, memory_order_relaxed)) {
                r += take;
                s->_wasMuted = YES;
                if (take < frameCount) s->_prebuffering = YES;
                atomic_store_explicit(&s->_readPos, r, memory_order_release);
                memset(outL, 0, frameCount * sizeof(float));
                memset(outR, 0, frameCount * sizeof(float));
                *isSilence = YES;
                return noErr;
            }
            if (s->_wasMuted) {
                s->_wasMuted = NO;
                s->_fadeIn = LVSoundFadeFrames;
            }
            const int16_t *ring = s->_ring;
            for (NSUInteger i = 0; i < take; i++) {
                float gain = 1.0f;
                if (s->_fadeIn > 0) {
                    gain = (float)(LVSoundFadeFrames - s->_fadeIn + 1) / (float)LVSoundFadeFrames;
                    s->_fadeIn--;
                }
                NSUInteger idx = ((r + i) & LVSoundCapacityMask) * 2;
                outL[i] = (ring[idx] / 32768.0f) * gain;
                outR[i] = (ring[idx + 1] / 32768.0f) * gain;
            }
            r += take;
            atomic_store_explicit(&s->_readPos, r, memory_order_release);
            if (take < frameCount) {
                NSUInteger fadeOut = MIN(take, (NSUInteger)LVSoundFadeFrames);
                for (NSUInteger k = 0; k < fadeOut; k++) {
                    float g = (float)(fadeOut - 1 - k) / (float)fadeOut;
                    NSUInteger pos = take - fadeOut + k;
                    outL[pos] *= g;
                    outR[pos] *= g;
                }
                memset(outL + take, 0, (frameCount - take) * sizeof(float));
                memset(outR + take, 0, (frameCount - take) * sizeof(float));
                s->_prebuffering = YES;
                s->_fadeIn = LVSoundFadeFrames;
                if (take == 0) *isSilence = YES;
            }
            return noErr;
        }];
        [_engine attachNode:_source];
        [_engine connect:_source to:_engine.mainMixerNode format:_format];
        NSError *err = nil;
        if (![_engine startAndReturnError:&err]) {
            self.issue = err.localizedDescription;
            [_engine detachNode:_source];
            _source = nil;
            _engine = nil;
            return;
        }
    }
    NSUInteger samples = pcm.length / 4;
    if (!samples) return;
    const int16_t *p = pcm.bytes;
    NSUInteger r = atomic_load_explicit(&_readPos, memory_order_acquire);
    NSUInteger w = atomic_load_explicit(&_writePos, memory_order_relaxed);
    NSUInteger avail = w - r;
    NSUInteger freeFrames = (avail < LVSoundCapacityFrames) ? (LVSoundCapacityFrames - avail) : 0;
    if (samples > freeFrames) samples = freeFrames;
    if (!samples) return;
    for (NSUInteger i = 0; i < samples; i++) {
        NSUInteger idx = ((w + i) & LVSoundCapacityMask) * 2;
        _ring[idx] = p[i * 2];
        _ring[idx + 1] = p[i * 2 + 1];
    }
    atomic_store_explicit(&_writePos, w + samples, memory_order_release);
}
@end

@interface LVApp : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property(atomic) NSUInteger generation;
@property(atomic, copy) NSString *state;
@property(nonatomic, copy) NSString *autotestPath;
@property(atomic) NSUInteger demoStride;
@property(nonatomic,copy) NSString *replayPath;
@property(nonatomic) NSUInteger replayHeight;
@property(atomic, copy) NSString *usbMetricsPath;
@property(atomic, copy) NSString *usbCapturePath;
@property(atomic, copy) NSString *usbIngress;
@property(atomic) double usbFps;
@property(atomic) double usbMbps;
@property(atomic, copy) NSString *usbCodecLabel;
@property(atomic) NSUInteger videoCaptureRequest;
@property(atomic) BOOL usbInputAvailable;
@property(atomic) BOOL usbHomeAvailable;
@property(atomic) BOOL soundMuted;
@property(weak) LVSound *activeSound;
@end

@implementation LVApp {
    NSWindow *_window;
    LVScreen *_screen;
    NSTextField *_status;
    NSSegmentedControl *_modes;
    NSButton *_demoButton;
    NSButton *_usbButton;
    NSButton *_homeButton;
    NSButton *_controlsButton;
    NSButton *_captureButton;
    NSButton *_muteButton;
    NSButton *_screenshotButton;
    NSButton *_recordButton;
    NSButton *_oledButton;
    NSButton *_smaaButton;
    NSButton *_fgButton;
    NSButton *_hudButton;
    NSMenu *_mouseSensitivityMenu;
    NSMutableArray<NSMenuItem *> *_modeMenuItems;
    NSMenuItem *_usbMenuItem;
    NSMenuItem *_demoMenuItem, *_sightMenuItem, *_textDemoItem, *_layerDemoItem, *_slatsDemoItem, *_groveDemoItem, *_duskDemoItem, *_tsrItem, *_videoSRItem;
    NSMenuItem *_keyboardMouseItem;
    NSMenuItem *_gamepadsItem;
    NSMenuItem *_oledMenuItem;
    NSMenuItem *_smaaMenuItem;
    NSMenuItem *_fgMenuItem;
    NSMenuItem *_hudMenuItem;
    NSMenuItem *_muteMenuItem;
    NSMenuItem *_recordMenuItem;
    NSMenuItem *_gamepadStatusItem;
    NSMenu *_controllerHapticsMenu;

    // Persistent FPS / bitrate corner HUD (key 0)
    NSVisualEffectView *_statsHudView;
    NSTextField *_statsHudLabel;
    BOOL _statsHudVisible;

    // Translucent macOS OSD HUD panel
    NSPanel *_hudPanel;
    NSImageView *_hudIcon;
    NSTextField *_hudTitle;
    NSTextField *_hudSubtitle;
    NSTimer *_hudTimer;

    AVPlayer *_movie;
    AVPlayerItemVideoOutput *_movieOutput;
    NSTimer *_movieTimer;
    NSUInteger _movieSeq;
    CMTime _movieTime;
    LVRecorder *_recorder;
    dispatch_queue_t _reader;
    BOOL _usingUSB;
    BOOL _manualNonUSB;
    BOOL _usbProbeBusy;
    CFTimeInterval _lastUSBProbe;
    LVInput *_input;
    LVBindings *_bindings;
    LVBindingEditor *_bindingEditor;
    NSTimer *_inputTimer;
    NSTimer *_uiTimer;
    BOOL _hasConnectedGamepad;
    NSStackView *_controls;
    NSArray<NSLayoutConstraint *> *_regular, *_full;
    id _keyMonitor;
    id _mouseMonitor;
    CFTimeInterval _lastMouseMove;
    BOOL _cursorHiddenByIdle;
    BOOL _chromeHiddenByIdle;
    id<NSObject> _streamActivity;
}

- (void)setupHUDPanel {
    NSRect r = NSMakeRect(0, 0, 420, 84);
    _hudPanel = [[NSPanel alloc] initWithContentRect:r
                                           styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                             backing:NSBackingStoreBuffered
                                               defer:NO];
    _hudPanel.opaque = NO;
    _hudPanel.backgroundColor = NSColor.clearColor;
    _hudPanel.hasShadow = YES;
    _hudPanel.ignoresMouseEvents = YES;
    _hudPanel.alphaValue = 0.0;
    _hudPanel.level = NSFloatingWindowLevel;
    _hudPanel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                   NSWindowCollectionBehaviorFullScreenAuxiliary |
                                   NSWindowCollectionBehaviorTransient;

    NSVisualEffectView *fx = [[NSVisualEffectView alloc] initWithFrame:r];
    fx.material = NSVisualEffectMaterialHUDWindow;
    fx.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    fx.state = NSVisualEffectStateActive;
    fx.appearance = [NSAppearance appearanceNamed:NSAppearanceNameVibrantDark];
    fx.wantsLayer = YES;
    fx.layer.cornerRadius = 20.0;
    fx.layer.cornerCurve = kCACornerCurveContinuous;
    fx.layer.masksToBounds = YES;
    fx.layer.borderWidth = 0.75;
    fx.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.22].CGColor;
    _hudPanel.contentView = fx;

    _hudIcon = [NSImageView new];
    _hudIcon.translatesAutoresizingMaskIntoConstraints = NO;
    _hudIcon.contentTintColor = [NSColor colorWithWhite:1.0 alpha:0.94];
    _hudIcon.imageScaling = NSImageScaleProportionallyUpOrDown;
    [fx addSubview:_hudIcon];

    _hudTitle = [NSTextField labelWithString:@""];
    _hudTitle.translatesAutoresizingMaskIntoConstraints = NO;
    _hudTitle.font = [NSFont systemFontOfSize:16 weight:NSFontWeightSemibold];
    _hudTitle.textColor = [NSColor colorWithWhite:1.0 alpha:0.96];
    _hudTitle.lineBreakMode = NSLineBreakByTruncatingTail;
    [fx addSubview:_hudTitle];

    _hudSubtitle = [NSTextField labelWithString:@""];
    _hudSubtitle.translatesAutoresizingMaskIntoConstraints = NO;
    _hudSubtitle.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
    _hudSubtitle.textColor = [NSColor colorWithWhite:1.0 alpha:0.78];
    _hudSubtitle.lineBreakMode = NSLineBreakByTruncatingTail;
    [fx addSubview:_hudSubtitle];

    [NSLayoutConstraint activateConstraints:@[
        [_hudIcon.leadingAnchor constraintEqualToAnchor:fx.leadingAnchor constant:20],
        [_hudIcon.centerYAnchor constraintEqualToAnchor:fx.centerYAnchor],
        [_hudIcon.widthAnchor constraintEqualToConstant:30],
        [_hudIcon.heightAnchor constraintEqualToConstant:30],

        [_hudTitle.leadingAnchor constraintEqualToAnchor:_hudIcon.trailingAnchor constant:14],
        [_hudTitle.trailingAnchor constraintEqualToAnchor:fx.trailingAnchor constant:-18],
        [_hudTitle.topAnchor constraintEqualToAnchor:fx.topAnchor constant:20],

        [_hudSubtitle.leadingAnchor constraintEqualToAnchor:_hudTitle.leadingAnchor],
        [_hudSubtitle.trailingAnchor constraintEqualToAnchor:_hudTitle.trailingAnchor],
        [_hudSubtitle.topAnchor constraintEqualToAnchor:_hudTitle.bottomAnchor constant:3],
    ]];
}

- (void)positionHUD {
    if (!_hudPanel || !_window) return;
    NSRect wf = _window.frame;
    NSRect hf = _hudPanel.frame;
    CGFloat x = floor(NSMidX(wf) - NSWidth(hf) * 0.5);
    CGFloat y = floor(NSMinY(wf) + 52.0);
    [_hudPanel setFrameOrigin:NSMakePoint(x, y)];
}

- (void)showHUDTitle:(NSString *)title subtitle:(NSString *)subtitle symbol:(NSString *)symbolName {
    if (!_hudPanel) return;
    if (!_hudPanel.parentWindow) [_window addChildWindow:_hudPanel ordered:NSWindowAbove];
    NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:24 weight:NSFontWeightMedium];
    NSImage *img = [NSImage imageWithSystemSymbolName:symbolName accessibilityDescription:nil];
    _hudIcon.image = [img imageWithSymbolConfiguration:cfg];
    _hudTitle.stringValue = title ?: @"";
    _hudSubtitle.stringValue = subtitle ?: @"";

    [self positionHUD];
    [_hudPanel orderFront:nil];
    [_hudTimer invalidate];
    _hudTimer = nil;

    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = 0.12;
        self->_hudPanel.animator.alphaValue = 1.0;
    } completionHandler:nil];

    __weak typeof(self) weakSelf = self;
    _hudTimer = [NSTimer scheduledTimerWithTimeInterval:1.6 repeats:NO block:^(NSTimer *timer) {
        LVApp *strong = weakSelf;
        if (!strong) return;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.35;
            strong->_hudPanel.animator.alphaValue = 0.0;
        } completionHandler:^{
            if (strong->_hudPanel.alphaValue <= 0.01) [strong->_hudPanel orderOut:nil];
        }];
    }];
}

+ (NSString *)symbolForMode:(NSInteger)mode {
    switch (mode) {
        case LVUpscaleModeNative: return @"rectangle.inset.filled";
        case LVUpscaleModeUltraM4:
        default: return @"wand.and.stars";
    }
}

- (void)setupStatsHUD {
    NSVisualEffectView *fx = [NSVisualEffectView new];
    fx.translatesAutoresizingMaskIntoConstraints = NO;
    fx.material = NSVisualEffectMaterialHUDWindow;
    fx.blendingMode = NSVisualEffectBlendingModeWithinWindow;
    fx.state = NSVisualEffectStateActive;
    fx.appearance = [NSAppearance appearanceNamed:NSAppearanceNameVibrantDark];
    fx.wantsLayer = YES;
    fx.layer.cornerRadius = 11.0;
    fx.layer.cornerCurve = kCACornerCurveContinuous;
    fx.layer.masksToBounds = YES;
    fx.layer.borderWidth = 0.75;
    fx.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.22].CGColor;
    fx.hidden = YES;

    NSTextField *label = [NSTextField labelWithString:LVL(@"Waiting for frame", @"Ожидание кадра")];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightSemibold];
    label.textColor = [NSColor colorWithWhite:1.0 alpha:0.96];
    [fx addSubview:label];

    [NSLayoutConstraint activateConstraints:@[
        [label.leadingAnchor constraintEqualToAnchor:fx.leadingAnchor constant:12],
        [label.trailingAnchor constraintEqualToAnchor:fx.trailingAnchor constant:-12],
        [label.topAnchor constraintEqualToAnchor:fx.topAnchor constant:7],
        [label.bottomAnchor constraintEqualToAnchor:fx.bottomAnchor constant:-7],
    ]];

    [_window.contentView addSubview:fx];
    [NSLayoutConstraint activateConstraints:@[
        [fx.topAnchor constraintEqualToAnchor:_screen.topAnchor constant:14],
        [fx.trailingAnchor constraintEqualToAnchor:_screen.trailingAnchor constant:-14],
    ]];
    _statsHudView = fx;
    label.maximumNumberOfLines=3;
    _statsHudLabel = label;
}

- (void)updateStatsHUD {
    if (!_statsHudView || !_statsHudVisible) return;
    double renderFps = _screen.currentFps;
    double rxFps = self.usbFps;
    double mbps = self.usbMbps;
    NSString *codec = self.usbCodecLabel;
    NSString *res = _screen.resolutionSummary;
    NSString *resPart = res.length ? [NSString stringWithFormat:@" · %@", res] : @"";
    if (_usingUSB && codec.length) {
        NSDictionary *snap=[_screen metricsSnapshot];
        double synth=[snap[@"generatedFps"] doubleValue], real=[snap[@"originalFps"] doubleValue];
        _statsHudLabel.stringValue = [NSString stringWithFormat:LVL(@"%@%@ · USB %.1f · %.1f Mbps\nDisplay %.1f (%.1f + FG %.1f) · Mac %.1f ms · drop %lu\nLong intervals (2 s) %lu · FG discarded %lu",@"%@%@ · USB %.1f · %.1f Мбит/с\nВывод %.1f (%.1f + FG %.1f) · Mac %.1f мс · пропуск %lu\nДлинные интервалы за 2 с %lu · отброшено FG %lu"),codec,resPart,rxFps,mbps,renderFps,real,synth,[snap[@"p50Ms"] doubleValue],(unsigned long)[snap[@"skipped"] unsignedIntegerValue],(unsigned long)[snap[@"recentGaps"] unsignedIntegerValue],(unsigned long)[snap[@"discardedFG"] unsignedIntegerValue]];
    } else if (_usingUSB) {
        _statsHudLabel.stringValue = res.length
            ? [NSString stringWithFormat:LVL(@"USB · %@ · waiting for stream", @"USB · %@ · ожидание потока"), res]
            : LVL(@"USB · waiting for stream", @"USB · ожидание потока");
    } else if (renderFps > 0.5) {
        NSDictionary *snap=[_screen metricsSnapshot];
        _statsHudLabel.stringValue = _screen.frameGenEnabled ?
            [NSString stringWithFormat:@"%@ · %.1f + FG %.1f → %.1f",res?:@"",[snap[@"originalFps"] doubleValue],[snap[@"generatedFps"] doubleValue],renderFps] : res.length
            ? [NSString stringWithFormat:LVL(@"%@ · %.1f fps", @"%@ · %.1f к/с"), res, renderFps]
            : [NSString stringWithFormat:LVL(@"%.1f fps", @"%.1f к/с"), renderFps];
    } else {
        _statsHudLabel.stringValue = LVL(@"Waiting for frame", @"Ожидание кадра");
    }
}

- (void)updateDisplayInfo {
    NSScreen *scr = _window.screen ?: NSScreen.mainScreen;
    if (!scr) return;
    CGDirectDisplayID did = [scr.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
    CGDisplayModeRef dm = CGDisplayCopyDisplayMode(did);
    if (dm) {
        size_t pw = CGDisplayModeGetPixelWidth(dm);
        size_t ph = CGDisplayModeGetPixelHeight(dm);
        double hz = CGDisplayModeGetRefreshRate(dm);
        CFRelease(dm);
        _screen.refreshHz=hz>1?hz:MAX(60,scr.maximumFramesPerSecond);
        if (hz > 0.5) {
            _screen.displayInfo = [NSString stringWithFormat:LVL(@"Display %zu×%zu@%.0f Hz", @"Экран %zu×%zu@%.0f Гц"), pw, ph, hz];
        } else {
            _screen.displayInfo = [NSString stringWithFormat:LVL(@"Display %zu×%zu", @"Экран %zu×%zu"), pw, ph];
        }
    }
}

- (void)updateModeUI {
    NSInteger m = _screen.mode;
    BOOL oled = _screen.oledColors;
    BOOL smaa = _screen.smaaEnabled;
    BOOL fg = _screen.frameGenEnabled;
    _modes.selectedSegment = m;
    _oledButton.state = oled ? NSControlStateValueOn : NSControlStateValueOff;
    _smaaButton.state = smaa ? NSControlStateValueOn : NSControlStateValueOff;
    _fgButton.state = fg ? NSControlStateValueOn : NSControlStateValueOff;
    _hudButton.state = _statsHudVisible ? NSControlStateValueOn : NSControlStateValueOff;
    for (NSMenuItem *item in _modeMenuItems) {
        item.state = (item.tag == m) ? NSControlStateValueOn : NSControlStateValueOff;
    }
    _oledMenuItem.state = oled ? NSControlStateValueOn : NSControlStateValueOff;
    _smaaMenuItem.state = smaa ? NSControlStateValueOn : NSControlStateValueOff;
    _tsrItem.state = _screen.temporalSR && smaa && !_screen.videoSR && m==LVUpscaleModeUltraM4 ? NSControlStateValueOn : NSControlStateValueOff;
    _videoSRItem.state = _screen.videoSR ? NSControlStateValueOn : NSControlStateValueOff;
    _fgMenuItem.state = fg ? NSControlStateValueOn : NSControlStateValueOff;
    _hudMenuItem.state = _statsHudVisible ? NSControlStateValueOn : NSControlStateValueOff;
    _muteMenuItem.state = self.soundMuted ? NSControlStateValueOn : NSControlStateValueOff;
    _muteButton.state = self.soundMuted ? NSControlStateValueOn : NSControlStateValueOff;
    NSString *muteSym = self.soundMuted ? @"speaker.slash.fill" : @"speaker.wave.2.fill";
    _muteButton.image = [NSImage imageWithSystemSymbolName:muteSym accessibilityDescription:LVL(@"Audio", @"Звук")];
    _muteButton.toolTip = self.soundMuted ? LVL(@"Unmute (⌘M)", @"Включить звук (⌘M)") : LVL(@"Mute (⌘M)", @"Выключить звук (⌘M)");
    _demoButton.state = (!_usingUSB && !_movie) ? NSControlStateValueOn : NSControlStateValueOff;
    _usbButton.state = _usingUSB ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)syncMouseSensitivityMenu {
    NSInteger active = _bindings ? _bindings.mouseSensitivityPercent : 100;
    for (NSMenuItem *choice in _mouseSensitivityMenu.itemArray) {
        choice.state = (choice.tag == active) ? NSControlStateValueOn : NSControlStateValueOff;
    }
}

- (void)updateInputButtonsUI {
    BOOL canInput = self.usbInputAvailable && !_bindingEditor;
    _captureButton.enabled = canInput;
    _homeButton.enabled = self.usbHomeAvailable && !_bindingEditor;
    BOOL captured = _input.isMouseCaptured;
    _captureButton.state = captured ? NSControlStateValueOn : NSControlStateValueOff;
    _captureButton.title = captured ? LVL(@"Esc · Release", @"Esc · Выйти") : LVL(@"KB/Mouse", @"Кл./Мышь");
    if (@available(macOS 10.14, *)) {
        _captureButton.bezelColor = captured ? [NSColor systemBlueColor] : nil;
    }
    _captureButton.toolTip = canInput
        ? LVL(@"Send keyboard & mouse input to Switch (click video or ⌘⇧I)", @"Передать клавиатуру и мышь на Switch (клик по экрану или ⌘⇧I)")
        : LVL(@"Connect Switch over USB to send input", @"Подключи Switch по USB для передачи ввода");
    _keyboardMouseItem.title = captured ? LVL(@"Release Keyboard & Mouse (Esc)", @"Освободить клавиатуру и мышь (Esc)") : LVL(@"Capture Keyboard & Mouse", @"Захватить клавиатуру и мышь");
}

- (void)updateGamepadStatusUI {
    NSArray<GCController *> *controllers = GCController.controllers;
    NSMutableArray<GCController *> *pads = [NSMutableArray array];
    for (GCController *controller in controllers) {
        if (controller.extendedGamepad) [pads addObject:controller];
    }
    _hasConnectedGamepad = pads.count > 0;
    _gamepadStatusItem.title = [NSString stringWithFormat:LVL(@"Mac Gamepads · %lu/%u", @"Геймпады Mac · %lu/%u"),
                                (unsigned long)MIN(pads.count, LVInputSlots), LVInputSlots];
    [_controllerHapticsMenu removeAllItems];
    for (GCController *controller in pads) {
        NSString *title = [NSString stringWithFormat:LVL(@"Test Rumble · %@", @"Проверить вибрацию · %@"), controller.vendorName ?: LVL(@"Gamepad", @"Геймпад")];
        NSMenuItem *test = [_controllerHapticsMenu addItemWithTitle:title action:@selector(testControllerRumble:) keyEquivalent:@""];
        test.target = self;
        test.representedObject = controller;
    }
    _gamepadStatusItem.enabled = pads.count > 0;
}

- (void)testControllerRumble:(NSMenuItem *)item {
    [_input testRumble:item.representedObject];
}

- (void)selectMode:(NSInteger)mode showHUD:(BOOL)showHUD {
    if (mode < 0 || mode > LVUpscaleModeUltraM4) return;
    _screen.mode = mode;
    [self updateModeUI];
    if (showHUD) {
        [self showHUDTitle:[LVScreen modeTitle:mode]
                  subtitle:[LVScreen modeSubtitle:mode oled:_screen.oledColors smaa:_screen.smaaEnabled frameGen:_screen.frameGenEnabled]
                    symbol:[LVApp symbolForMode:mode]];
    }
}

- (void)setOled:(BOOL)oled showHUD:(BOOL)showHUD {
    _screen.oledColors = oled;
    [self updateModeUI];
    if (showHUD) {
        [self showHUDTitle:(oled ? LVL(@"3 · OLED Colors: On", @"3 · OLED Цвета: Вкл") : LVL(@"3 · OLED Colors: Off", @"3 · OLED Цвета: Выкл"))
                  subtitle:[LVScreen modeSubtitle:_screen.mode oled:oled smaa:_screen.smaaEnabled frameGen:_screen.frameGenEnabled]
                    symbol:@"sun.max.fill"];
    }
}

- (void)setSmaa:(BOOL)smaa showHUD:(BOOL)showHUD {
    _screen.smaaEnabled = smaa;
    [self updateModeUI];
    if (showHUD) {
        [self showHUDTitle:(smaa ? LVL(@"4 · TAA + SMAA: On", @"4 · TAA + SMAA: Вкл") : LVL(@"4 · TAA + SMAA: Off", @"4 · TAA + SMAA: Выкл"))
                  subtitle:[LVScreen modeSubtitle:_screen.mode oled:_screen.oledColors smaa:smaa frameGen:_screen.frameGenEnabled]
                    symbol:@"sparkles"];
    }
}

- (void)setFrameGen:(BOOL)fg showHUD:(BOOL)showHUD {
    _screen.frameGenEnabled = fg;
    [self updateModeUI];
    [self updateStatsHUD];
    if (showHUD) {
        [self showHUDTitle:(fg ? LVL(@"5 · FrameGen 3.0 Hybrid Auto: On", @"5 · FrameGen 3.0 Hybrid Auto: Вкл") : LVL(@"5 · FrameGen 3.0 Hybrid Auto: Off", @"5 · FrameGen 3.0 Hybrid Auto: Выкл"))
                  subtitle:[LVScreen modeSubtitle:_screen.mode oled:_screen.oledColors smaa:_screen.smaaEnabled frameGen:fg]
                    symbol:@"waveform.path.ecg"];
    }
}

- (void)setStatsHudVisible:(BOOL)visible showHUD:(BOOL)showHUD {
    _statsHudVisible = visible;
    _statsHudView.hidden = !visible;
    [self updateStatsHUD];
    [self updateModeUI];
    if (showHUD) {
        [self showHUDTitle:(visible ? LVL(@"0 · HUD: On", @"0 · HUD: Вкл") : LVL(@"0 · HUD: Off", @"0 · HUD: Выкл"))
                  subtitle:LVL(@"FPS and bitrate overlay", @"FPS и битрейт поверх видео")
                    symbol:@"speedometer"];
    }
}

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    [NSApp setActivationPolicy:self.autotestPath.length ? NSApplicationActivationPolicyAccessory : NSApplicationActivationPolicyRegular];

    NSMenu *bar = [NSMenu new];
    NSMenuItem *appItem = [NSMenuItem new]; [bar addItem:appItem];
    NSMenu *appMenu = [NSMenu new]; appItem.submenu = appMenu;
    NSMenuItem *updateItem = [appMenu addItemWithTitle:LVL(@"Check for Updates…", @"Проверить обновления…")
                                                action:@selector(checkForUpdates:) keyEquivalent:@""];
    updateItem.target = self;
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:LVL(@"Quit LiteView", @"Завершить LiteView") action:@selector(terminate:) keyEquivalent:@"q"];

    NSMenuItem *sourceItem = [[NSMenuItem alloc] initWithTitle:LVL(@"Source", @"Источник") action:nil keyEquivalent:@""];
    NSMenu *source = [[NSMenu alloc] initWithTitle:LVL(@"Source", @"Источник")];
    sourceItem.submenu = source;
    [bar addItem:sourceItem];
    _usbMenuItem = [source addItemWithTitle:@"USB" action:@selector(usb:) keyEquivalent:@""];
    _usbMenuItem.target = self;
    _demoMenuItem = [source addItemWithTitle:LVL(@"Demo", @"Демо") action:@selector(demo:) keyEquivalent:@""];
    _demoMenuItem.target = self;
    _sightMenuItem=[source addItemWithTitle:LVL(@"Demo · Camera and crosshair (900p)",@"Демо · Поворот и прицел (900p)") action:@selector(sightDemo:) keyEquivalent:@""];
    _sightMenuItem.target=self;
    _textDemoItem=[source addItemWithTitle:LVL(@"Demo · Subtitles (900p)",@"Демо · Субтитры (900p)") action:@selector(testDemo:) keyEquivalent:@""];
    _textDemoItem.target=self;
    _layerDemoItem=[source addItemWithTitle:LVL(@"Demo · Camera turn (900p)",@"Демо · Поворот камеры (900p)") action:@selector(testDemo:) keyEquivalent:@""];
    _layerDemoItem.target=self;
    _slatsDemoItem=[source addItemWithTitle:LVL(@"Demo · Moving screen (720p)",@"Демо · Движущаяся решётка (720p)") action:@selector(testDemo:) keyEquivalent:@""];
    _slatsDemoItem.target=self;
    _groveDemoItem=[source addItemWithTitle:LVL(@"Demo · Forest (900p)",@"Демо · Лес (900p)") action:@selector(testDemo:) keyEquivalent:@""];
    _groveDemoItem.target=self;
    _duskDemoItem=[source addItemWithTitle:LVL(@"Demo · Dusk (720p)",@"Демо · Сумерки (720p)") action:@selector(testDemo:) keyEquivalent:@""];
    _duskDemoItem.target=self;
    NSArray *args=NSProcessInfo.processInfo.arguments;
    self.demoStride=[args containsObject:@"--demo20"]?3:
        (([args containsObject:@"--demo30"] || (self.replayPath.length && ![args containsObject:@"--real60"]))?2:1);
    NSMenuItem *rate=[source addItemWithTitle:LVL(@"Demo input rate",@"Частота входа демо") action:nil keyEquivalent:@""];
    NSMenu *rates=[[NSMenu alloc] initWithTitle:rate.title];
    rate.submenu=rates;
    for(NSUInteger i=1;i<=3;i++){
        NSString *title=[NSString stringWithFormat:LVL(@"%lu fps",@"%lu к/с"),(unsigned long)(60/i)];
        NSMenuItem *entry=[rates addItemWithTitle:title action:@selector(selectDemoRate:) keyEquivalent:@""];
        entry.tag=i;
        entry.target=self;
        entry.state=self.demoStride==i?NSControlStateValueOn:NSControlStateValueOff;
    }

    NSMenuItem *inputItem = [[NSMenuItem alloc] initWithTitle:LVL(@"Controls", @"Управление") action:nil keyEquivalent:@""];
    NSMenu *inputMenu = [[NSMenu alloc] initWithTitle:LVL(@"Controls", @"Управление")];
    inputItem.submenu = inputMenu;
    [bar addItem:inputItem];
    NSMenuItem *homeItem = [inputMenu addItemWithTitle:LVL(@"Home", @"Домой (Home)") action:@selector(pressHome:) keyEquivalent:@"h"];
    homeItem.target = self;
    homeItem.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    [inputMenu addItemWithTitle:LVL(@"Configure Controls…", @"Настроить управление…") action:@selector(editBindings:) keyEquivalent:@""].target = self;
    [inputMenu addItem:[NSMenuItem separatorItem]];
    _keyboardMouseItem = [inputMenu addItemWithTitle:LVL(@"Capture Keyboard & Mouse", @"Захватить клавиатуру и мышь")
                                              action:@selector(toggleKeyboardMouse:) keyEquivalent:@"i"];
    _keyboardMouseItem.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    _keyboardMouseItem.target = self;
    _gamepadsItem = [inputMenu addItemWithTitle:LVL(@"Forward Mac Gamepads", @"Передавать геймпады Mac")
                                         action:@selector(toggleGamepadForwarding:) keyEquivalent:@"g"];
    _gamepadsItem.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    _gamepadsItem.target = self;
    _gamepadsItem.state = NSControlStateValueOn;
    _input = [LVInput new];
    _recorder = [LVRecorder new];
    NSUserDefaults *inputPrefs = NSUserDefaults.standardUserDefaults;
    [inputPrefs registerDefaults:@{@"ControllerMotion": @YES, @"ControllerRumble": @YES}];
    _input.motionEnabled = [inputPrefs boolForKey:@"ControllerMotion"];
    _input.rumbleEnabled = [inputPrefs boolForKey:@"ControllerRumble"];
    NSMenuItem *motion = [inputMenu addItemWithTitle:LVL(@"Gamepad Gyro", @"Гироскоп геймпада")
        action:@selector(toggleGamepadFeature:) keyEquivalent:@""];
    motion.target = self;
    motion.tag = 1;
    motion.state = _input.motionEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    NSMenuItem *rumble = [inputMenu addItemWithTitle:LVL(@"Gamepad Rumble", @"Вибрация геймпада")
        action:@selector(toggleGamepadFeature:) keyEquivalent:@""];
    rumble.target = self;
    rumble.tag = 2;
    rumble.state = _input.rumbleEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    NSMenuItem *releaseInputItem = [inputMenu addItemWithTitle:LVL(@"Return Controls to Switch", @"Вернуть управление Switch")
                                                      action:@selector(returnSwitchControls:) keyEquivalent:@"u"];
    releaseInputItem.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    releaseInputItem.target = self;
    [inputMenu addItem:[NSMenuItem separatorItem]];
    _gamepadStatusItem = [inputMenu addItemWithTitle:LVL(@"Gamepad: not connected", @"Геймпад: не подключён") action:nil keyEquivalent:@""];
    _controllerHapticsMenu = [[NSMenu alloc] initWithTitle:LVL(@"Test Rumble", @"Проверить вибрацию")];
    _gamepadStatusItem.submenu = _controllerHapticsMenu;

    _input.gamepadForwarding = YES;
    _input.onActivity = ^{ LVWakeUSBInput(); };
    _bindings = [LVBindings restore];
    [_input setBindings:_bindings];
    [self updateGamepadStatusUI];
    [NSNotificationCenter.defaultCenter addObserverForName:GCControllerDidConnectNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *n) {
        [self updateGamepadStatusUI];
        if (self.usbInputAvailable && self->_input.isGamepadForwarding) {
            [self->_input sampleForeground:[self inputForeground]];
        }
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:GCControllerDidDisconnectNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *n) {
        [self updateGamepadStatusUI];
        if (self.usbInputAvailable) [self->_input sampleForeground:[self inputForeground]];
    }];

    NSMenuItem *mouseSensitivityItem = [inputMenu addItemWithTitle:LVL(@"Mouse Sensitivity", @"Чувствительность мыши") action:nil keyEquivalent:@""];
    _mouseSensitivityMenu = [[NSMenu alloc] initWithTitle:mouseSensitivityItem.title];
    mouseSensitivityItem.submenu = _mouseSensitivityMenu;
    for (NSNumber *percent in @[@50, @75, @100, @125, @150, @200, @250, @300, @400]) {
        NSMenuItem *choice = [_mouseSensitivityMenu addItemWithTitle:[NSString stringWithFormat:@"%ld%%", (long)percent.integerValue]
                                                              action:@selector(setMouseSensitivityFromMenu:) keyEquivalent:@""];
        choice.tag = percent.integerValue;
        choice.target = self;
    }
    [self syncMouseSensitivityMenu];

    NSMenuItem *viewItem = [NSMenuItem new]; [bar addItem:viewItem];
    NSMenu *view = [NSMenu new]; view.title = LVL(@"View", @"Просмотр"); viewItem.submenu = view;
    [view addItemWithTitle:LVL(@"Open Video…", @"Открыть видео…") action:@selector(openMovie:) keyEquivalent:@"o"].target = self;
    NSMenuItem *capture = [view addItemWithTitle:LVL(@"USB Diagnostics · record 5s video", @"Диагностика USB · записать 5 секунд видео")
                                         action:@selector(captureUSBVideo:) keyEquivalent:@"d"];
    capture.target = self;
    capture.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    [view addItem:[NSMenuItem separatorItem]];

    _modeMenuItems = [NSMutableArray array];
    NSArray *names = [LVScreen modeNames];
    for (NSInteger i = 0; i < (NSInteger)names.count; i++) {
        NSString *title = [NSString stringWithFormat:@"%ld · %@", (long)(i + 1), names[i]];
        NSMenuItem *m = [view addItemWithTitle:title action:@selector(menuMode:) keyEquivalent:[@(i + 1) stringValue]];
        m.tag = i; m.target = self;
        [_modeMenuItems addObject:m];
    }
    [view addItem:[NSMenuItem separatorItem]];
    _oledMenuItem = [view addItemWithTitle:LVL(@"3 · OLED Colors", @"3 · OLED Цвета") action:@selector(toggleOLED:) keyEquivalent:@"3"];
    _oledMenuItem.target = self;
    _smaaMenuItem = [view addItemWithTitle:@"4 · TAA + SMAA" action:@selector(toggleSMAA:) keyEquivalent:@"4"];
    _smaaMenuItem.target = self;
    _tsrItem=[view addItemWithTitle:LVL(@"Ultra · LiteView TSR (upscaling)",@"Ultra · LiteView TSR (при увеличении)") action:@selector(toggleTSR:) keyEquivalent:@""];
    _tsrItem.target=self;
    _fgMenuItem = [view addItemWithTitle:@"5 · FrameGen 3.0 Hybrid Auto" action:@selector(toggleFrameGen:) keyEquivalent:@"5"];
    _fgMenuItem.target = self;
    NSMenuItem *camItem=[view addItemWithTitle:LVL(@"FG · Camera motion compensation",@"FG · Компенсация движения камеры") action:@selector(toggleCameraMotion:) keyEquivalent:@""];
    camItem.target=self;
    camItem.state=NSControlStateValueOn;
    NSMenuItem *foreground=[view addItemWithTitle:LVL(@"FG · Protect foreground during turns",@"FG · Защита силуэта при повороте") action:@selector(toggleForeground:) keyEquivalent:@""];
    foreground.target=self;
    foreground.state=NSControlStateValueOn;
    NSMenuItem *sight=[view addItemWithTitle:LVL(@"FG · Protect crosshair",@"FG · Защита прицела") action:@selector(toggleSight:) keyEquivalent:@""];
    sight.target=self;
    sight.state=NSControlStateValueOn;
    NSMenuItem *fast=[view addItemWithTitle:LVL(@"FG · Prioritize latency",@"FG · Минимальная задержка") action:@selector(toggleLowLatency:) keyEquivalent:@""];
    fast.target=self;
    if (@available(macOS 26.0,*)) {
        NSMenuItem *sr=[view addItemWithTitle:LVL(@"Ultra · Apple Video SR (720p → 1080p)",@"Ultra · Apple Video SR (720p → 1080p)") action:@selector(toggleVideoSR:) keyEquivalent:@""];
        _videoSRItem=sr;
        sr.target=self;
    }
    _hudMenuItem = [view addItemWithTitle:LVL(@"0 · HUD (FPS & Bitrate)", @"0 · HUD (FPS и битрейт)") action:@selector(toggleStatsHUD:) keyEquivalent:@"0"];
    _hudMenuItem.target = self;
    _muteMenuItem = [view addItemWithTitle:LVL(@"Mute Audio", @"Выключить звук") action:@selector(toggleMute:) keyEquivalent:@"m"];
    _muteMenuItem.target = self;
    [view addItem:[NSMenuItem separatorItem]];
    NSMenuItem *shotItem = [view addItemWithTitle:LVL(@"Save Screenshot", @"Сохранить скриншот") action:@selector(takeScreenshot:) keyEquivalent:@"s"];
    shotItem.target = self;
    _recordMenuItem = [view addItemWithTitle:LVL(@"Record MP4", @"Запись MP4") action:@selector(toggleRecording:) keyEquivalent:@"r"];
    _recordMenuItem.target = self;
    [view addItem:[NSMenuItem separatorItem]];
    NSMenuItem *fs = [view addItemWithTitle:LVL(@"Fullscreen", @"Полный экран") action:@selector(toggleFullScreen:) keyEquivalent:@"f"];
    fs.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagControl;
    NSApp.mainMenu = bar;

    _reader = dispatch_queue_create("LiteView.receiver", DISPATCH_QUEUE_SERIAL);
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1200, 720)
                                          styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                            backing:NSBackingStoreBuffered defer:NO];
    _window.title = @"LiteView · FrameGen 3.0 Steady";
    _window.releasedWhenClosed = NO;
    _window.minSize = NSMakeSize(980, 520);
    _window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    _window.backgroundColor = [NSColor colorWithSRGBRed:0.06 green:0.06 blue:0.08 alpha:1.0];
    _window.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
    _window.acceptsMouseMovedEvents = YES;
    _window.delegate = self;

    NSView *root = _window.contentView;
    _screen = [[LVScreen alloc] initWithFrame:CGRectZero];
    _screen.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:_screen];

    _demoButton = [NSButton buttonWithTitle:LVL(@"Demo", @"Демо") target:self action:@selector(demo:)];
    [_demoButton setButtonType:NSButtonTypePushOnPushOff];
    _demoButton.bezelStyle = NSBezelStyleRounded;

    _usbButton = [NSButton buttonWithTitle:@"USB" target:self action:@selector(usb:)];
    [_usbButton setButtonType:NSButtonTypePushOnPushOff];
    _usbButton.bezelStyle = NSBezelStyleRounded;

    NSButton *file = [NSButton buttonWithTitle:LVL(@"Video…", @"Видео…") target:self action:@selector(openMovie:)];
    file.toolTip = LVL(@"Open local video file (⌘O)", @"Открыть локальный видеофайл (⌘O)");

    _homeButton = [NSButton buttonWithTitle:LVL(@"Home", @"Домой")
                                      image:[NSImage imageWithSystemSymbolName:@"house.fill" accessibilityDescription:LVL(@"Home", @"Домой")]
                                     target:self action:@selector(pressHome:)];
    _homeButton.imagePosition = NSImageLeading;
    _homeButton.bezelStyle = NSBezelStyleRounded;
    _homeButton.enabled = NO;
    _homeButton.toolTip = LVL(@"Switch Home button (⌘⇧H)", @"Кнопка Home на Switch (⌘⇧H)");

    _controlsButton = [NSButton buttonWithTitle:LVL(@"Controls", @"Управление")
                                          image:[NSImage imageWithSystemSymbolName:@"gamecontroller.fill" accessibilityDescription:LVL(@"Controls", @"Управление")]
                                         target:self action:@selector(editBindings:)];
    _controlsButton.imagePosition = NSImageLeading;
    _controlsButton.bezelStyle = NSBezelStyleRounded;
    _controlsButton.toolTip = LVL(@"Configure keyboard, mouse & gamepad", @"Настроить клавиши, мышь и геймпад");

    _captureButton = [NSButton buttonWithTitle:LVL(@"KB/Mouse", @"Кл./Мышь")
                                         image:[NSImage imageWithSystemSymbolName:@"keyboard" accessibilityDescription:LVL(@"Capture keyboard & mouse", @"Захват клавомыши")]
                                        target:self action:@selector(toggleKeyboardMouse:)];
    _captureButton.imagePosition = NSImageLeading;
    [_captureButton setButtonType:NSButtonTypePushOnPushOff];
    _captureButton.bezelStyle = NSBezelStyleRounded;
    _captureButton.enabled = NO;

    _muteButton = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"speaker.wave.2.fill" accessibilityDescription:LVL(@"Audio", @"Звук")]
                                     target:self action:@selector(toggleMute:)];
    [_muteButton setButtonType:NSButtonTypePushOnPushOff];
    _muteButton.bezelStyle = NSBezelStyleRounded;

    _screenshotButton = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"camera.fill" accessibilityDescription:LVL(@"Screenshot", @"Скриншот")]
                                           target:self action:@selector(takeScreenshot:)];
    _screenshotButton.bezelStyle = NSBezelStyleRounded;
    _screenshotButton.toolTip = LVL(@"Save PNG screenshot to ~/Pictures/LiteView (⌘S)", @"Сохранить PNG-скриншот в ~/Pictures/LiteView (⌘S)");

    _recordButton = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"record.circle" accessibilityDescription:LVL(@"Record MP4", @"Запись MP4")]
                                       target:self action:@selector(toggleRecording:)];
    [_recordButton setButtonType:NSButtonTypePushOnPushOff];
    _recordButton.bezelStyle = NSBezelStyleRounded;
    _recordButton.toolTip = LVL(@"Record MP4 to ~/Movies/LiteView (⌘R)", @"Записать MP4 в ~/Movies/LiteView (⌘R)");

    NSArray *segLabels = @[LVL(@"1 Original", @"1 Оригинал"), @"2 Ultra M4"];
    _modes = [NSSegmentedControl segmentedControlWithLabels:segLabels
                                               trackingMode:NSSegmentSwitchTrackingSelectOne
                                                     target:self
                                                     action:@selector(mode:)];
    _modes.selectedSegment = LVUpscaleModeUltraM4;

    _oledButton = [NSButton buttonWithTitle:@"3 · OLED" target:self action:@selector(toggleOLED:)];
    [_oledButton setButtonType:NSButtonTypePushOnPushOff];
    _oledButton.bezelStyle = NSBezelStyleRounded;

    _smaaButton = [NSButton buttonWithTitle:@"4 · AA+" target:self action:@selector(toggleSMAA:)];
    [_smaaButton setButtonType:NSButtonTypePushOnPushOff];
    _smaaButton.bezelStyle = NSBezelStyleRounded;

    _fgButton = [NSButton buttonWithTitle:@"5 · FG Auto" target:self action:@selector(toggleFrameGen:)];
    [_fgButton setButtonType:NSButtonTypePushOnPushOff];
    _fgButton.bezelStyle = NSBezelStyleRounded;
    _fgButton.toolTip=LVL(@"Adaptive interpolation up to the display refresh rate",@"Генерация с учётом частоты экрана. При 60 к/с на 60 Гц работает без вставок");
    _smaaButton.toolTip=LVL(@"Ultra · diagonal edges and temporal anti-aliasing",@"Ultra · сглаживание диагоналей и временное сглаживание");

    _hudButton = [NSButton buttonWithTitle:@"0 · HUD" target:self action:@selector(toggleStatsHUD:)];
    [_hudButton setButtonType:NSButtonTypePushOnPushOff];
    _hudButton.bezelStyle = NSBezelStyleRounded;

    NSStackView *controls = [NSStackView stackViewWithViews:@[
        _demoButton, _usbButton, file, _homeButton, _controlsButton, _captureButton, _muteButton,
        _screenshotButton, _recordButton, _modes, _oledButton, _smaaButton, _fgButton, _hudButton
    ]];
    _controls = controls;
    controls.spacing = 6;
    controls.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:controls];

    _status = [NSTextField labelWithString:@""];
    _status.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    _status.translatesAutoresizingMaskIntoConstraints = NO;
    _status.lineBreakMode = NSLineBreakByTruncatingTail;
    [root addSubview:_status];

    _regular = @[
        [_screen.topAnchor constraintEqualToAnchor:controls.bottomAnchor constant:8],
        [_screen.bottomAnchor constraintEqualToAnchor:_status.topAnchor constant:-5]
    ];
    _full = @[
        [_screen.topAnchor constraintEqualToAnchor:root.topAnchor],
        [_screen.bottomAnchor constraintEqualToAnchor:root.bottomAnchor]
    ];
    [NSLayoutConstraint activateConstraints:_regular];
    [NSLayoutConstraint activateConstraints:@[
        [controls.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:12],
        [controls.topAnchor constraintEqualToAnchor:root.topAnchor constant:8],
        [controls.trailingAnchor constraintLessThanOrEqualToAnchor:root.trailingAnchor constant:-12],
        [_screen.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [_screen.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [_status.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:12],
        [_status.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-12],
        [_status.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-5]
    ]];

    [self setupHUDPanel];
    [self setupStatsHUD];
    _screen.frameGenEnabled=YES;
    _screen.temporalSR=YES;
    if(self.autotestPath.length)self.soundMuted=YES;
    [self setStatsHudVisible:YES showHUD:NO];
    [self updateDisplayInfo];
    [self updateModeUI];
    [self updateInputButtonsUI];

    [_window center];
    if(self.autotestPath.length) {
        _window.ignoresMouseEvents=YES;
        if([NSProcessInfo.processInfo.arguments containsObject:@"--test-large"])
            [_window setContentSize:NSMakeSize(1920,1080)];
        // An occluded Metal drawable can be discarded by WindowServer.
        // Leave the user’s keyboard focus on their current window.
        [_window setFrameTopLeftPoint:NSMakePoint(NSMinX(NSScreen.mainScreen.visibleFrame)+12,
                                                  NSMaxY(NSScreen.mainScreen.visibleFrame)-12)];
        [_window orderFrontRegardless];
        if(self.replayPath.length) {
            __weak LVApp *owner=self;
            [NSTimer scheduledTimerWithTimeInterval:5 repeats:YES block:^(NSTimer *timer) {
                LVApp *app=owner;
                if(!app){[timer invalidate];return;}
                NSDictionary *m=[app->_screen metricsSnapshot];
                NSLog(@"Replay visible=%d elapsed=%@ originals=%@ generated=%@ drop=%@",
                      !!(app->_window.occlusionState&NSWindowOcclusionStateVisible),
                      m[@"elapsed"],m[@"originals"],m[@"generated"],m[@"skipped"]);
            }];
        }
        // Submit only after AppKit has committed the first visible layer tree.
        [CATransaction flush];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self demo:nil];
            [self runAutotestSequence];
        });
        return;
    }
    [_window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];

    // Use physical number keys so the shortcuts also work on Russian layouts.
    __weak typeof(self) weakSelf = self;
    __block unsigned videoKeysHeld = 0;
    NSEventMask keyMask = NSEventMaskKeyDown | NSEventMaskKeyUp | NSEventMaskFlagsChanged;
    _keyMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:keyMask handler:^NSEvent *(NSEvent *event) {
        LVApp *strong = weakSelf;
        if (!strong || NSApp.modalWindow != nil || strong->_window.attachedSheet) return event;
        const BOOL captured = strong->_input.isMouseCaptured;
        if (captured && event.type == NSEventTypeKeyDown && event.keyCode == 53) {
            [strong returnSwitchControls:nil];
            return nil;
        }
        NSInteger key = -1;
        switch (event.keyCode) {
            case 29: case 82: key = 0; break;
            case 18: case 83: key = 1; break;
            case 19: case 84: key = 2; break;
            case 20: case 85: key = 3; break;
            case 21: case 86: key = 4; break;
            case 23: case 87: key = 5; break;
            case 22: case 88: key = 6; break;
            default: break;
        }
        if (key >= 0 && event.type == NSEventTypeKeyUp && (videoKeysHeld & (1u << key))) {
            videoKeysHeld &= ~(1u << key);
            return nil;
        }
        if (event.modifierFlags & NSEventModifierFlagCommand) return event;
        const NSEventModifierFlags mods = event.modifierFlags & (NSEventModifierFlagControl | NSEventModifierFlagOption);
        if (key >= 0 && event.type == NSEventTypeKeyDown && !mods &&
            (!captured || strong->_bindings.videoShortcutsWhileCaptured)) {
            videoKeysHeld |= 1u << key;
            if (!event.isARepeat) {
                switch (key) {
                    case 0: [strong toggleStatsHUD:nil]; break;
                    case 1: [strong selectMode:LVUpscaleModeNative showHUD:YES]; break;
                    case 2: [strong selectMode:LVUpscaleModeUltraM4 showHUD:YES]; break;
                    case 3: [strong toggleOLED:nil]; break;
                    case 4: [strong toggleSMAA:nil]; break;
                    case 5: [strong toggleFrameGen:nil]; break;
                    case 6: [strong->_window toggleFullScreen:nil]; break;
                }
            }
            return nil;
        }
        return captured && [strong->_input handleEvent:event] ? nil : event;
    }];

    _lastMouseMove = CACurrentMediaTime();
    NSEventMask mouseMask = NSEventMaskMouseMoved |
                            NSEventMaskLeftMouseDragged |
                            NSEventMaskRightMouseDragged |
                            NSEventMaskOtherMouseDragged |
                            NSEventMaskScrollWheel |
                            NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp |
                            NSEventMaskRightMouseDown | NSEventMaskRightMouseUp |
                            NSEventMaskOtherMouseDown | NSEventMaskOtherMouseUp;
    _mouseMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:mouseMask handler:^NSEvent *(NSEvent *event) {
        LVApp *strong = weakSelf;
        if (!strong) return event;
        [strong noteMouseActivity];
        if (!strong->_input.isMouseCaptured &&
            event.type == NSEventTypeLeftMouseDown &&
            event.window == strong->_window &&
            strong.usbInputAvailable &&
            [strong inputForeground]) {
            NSPoint pt = [strong->_screen convertPoint:event.locationInWindow fromView:nil];
            if (NSPointInRect(pt, strong->_screen.bounds)) {
                [strong toggleKeyboardMouse:nil];
                return nil;
            }
        }
        return [strong->_input handleEvent:event] ? nil : event;
    }];

    _inputTimer = [NSTimer timerWithTimeInterval:1.0 / 120.0 repeats:YES block:^(NSTimer *timer) {
        LVApp *strong = weakSelf;
        if (!strong || !strong.usbInputAvailable) return;
        if ((strong->_input.isGamepadForwarding && strong->_hasConnectedGamepad) || strong->_input.isMouseCaptured) {
            [strong->_input sampleForeground:[strong inputForeground]];
        }
    }];
    [NSRunLoop.mainRunLoop addTimer:_inputTimer forMode:NSRunLoopCommonModes];

    _uiTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *timer) {
        LVApp *strong = weakSelf;
        if (!strong) return;
        NSString *status = strong->_usingUSB && strong.usbIngress.length ? strong.usbIngress : strong.state;
        strong->_status.stringValue = [NSString stringWithFormat:@"%@   %@", status ?: @"", strong->_screen.details ?: @""];
        strong->_status.toolTip = strong->_status.stringValue;
        [strong updateStatsHUD];
        [strong updateIdleCursor];
        if (!strong.replayPath.length && !strong->_usingUSB && !strong->_manualNonUSB && !strong->_movie && !strong.autotestPath.length && !strong->_usbProbeBusy) {
            CFTimeInterval now = CACurrentMediaTime();
            if (now - strong->_lastUSBProbe >= 1.5) {
                strong->_lastUSBProbe = now;
                strong->_usbProbeBusy = YES;
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    BOOL found = LVUSBHasDevice();
                    dispatch_async(dispatch_get_main_queue(), ^{
                        LVApp *s2 = weakSelf;
                        if (!s2) return;
                        s2->_usbProbeBusy = NO;
                        if (found && !s2->_usingUSB && !s2->_manualNonUSB && !s2->_movie && !s2.autotestPath.length) {
                            [s2 usb:nil];
                        }
                    });
                });
            }
        }
    }];

    // Allow A/B comparison without grabbing another running LiteView's USB device.
    BOOL slats=[NSProcessInfo.processInfo.arguments containsObject:@"--slats"] && !self.autotestPath.length;
    BOOL layers=[NSProcessInfo.processInfo.arguments containsObject:@"--layers"] && !self.autotestPath.length;
    BOOL sightDemo=[NSProcessInfo.processInfo.arguments containsObject:@"--sight"] && !self.autotestPath.length;
    BOOL grove=[NSProcessInfo.processInfo.arguments containsObject:@"--grove"] && !self.autotestPath.length;
    BOOL dusk=[NSProcessInfo.processInfo.arguments containsObject:@"--dusk"] && !self.autotestPath.length;
    if (grove || dusk || layers || slats || sightDemo || self.autotestPath.length ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.liteview.framegen30guard"].count ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.liteview.framegen30canopy"].count ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.liteview.framegen30motionfix"].count ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.liteview.framegen30flow"].count ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.liteview.framegen30motion"].count ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.liteview.framegen30hybrid"].count ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.liteview.framegen30mac"].count ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.liteview.framegen28mac"].count ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.liteview.framegen27mac"].count ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.liteview.framegen26mac"].count ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.liteview.framegen25mac"].count ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.liteview.framegen29"].count ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.liteview.framegen28"].count ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.liteview.framegen27"].count ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.liteview.framegen26"].count ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.liteview.framegen25"].count ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.liteview.framegen24"].count ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.liteview.framegen23"].count ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.liteview.framegen22"].count ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.liteview.framegen21"].count ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.liteview.framegen2"].count ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.liteview.player"].count)
        _manualNonUSB=YES;
    if (self.usbMetricsPath.length || (!_manualNonUSB && LVUSBHasDevice())) {
        [self usb:nil];
    } else if(grove || dusk){
        [self testDemo:grove?_groveDemoItem:_duskDemoItem];
    } else if(slats){
        [self testDemo:_slatsDemoItem];
    } else if (layers) {
        [self testDemo:_layerDemoItem];
    } else if (sightDemo) {
        [self sightDemo:nil];
    } else {
        [self demo:nil];
    }

    {
        [self showHUDTitle:[LVScreen modeTitle:_screen.mode]
                  subtitle:[LVScreen modeSubtitle:_screen.mode oled:_screen.oledColors smaa:_screen.smaaEnabled]
                    symbol:[LVApp symbolForMode:_screen.mode]];
    }
}

- (void)runAutotestSequence {
    NSArray *steps = @[
        @{@"mode": @(LVUpscaleModeNative), @"oled": @NO, @"sec": @2.6},
        @{@"mode": @(LVUpscaleModeUltraM4), @"oled": @NO, @"sec": @2.6},
        @{@"mode": @(LVUpscaleModeUltraM4), @"oled": @YES, @"sec": @2.6},
        @{@"mode": @0, @"oled": @NO, @"sec": @4.2, @"fg": @YES, @"half": @YES},
        @{@"mode": @1, @"oled": @NO, @"sec": @4.2, @"fg": @YES, @"half": @YES},
        @{@"mode": @1, @"oled": @NO, @"sec": @4.2, @"fg": @YES, @"half": @YES, @"sr": @YES},
        @{@"mode": @1, @"oled": @YES, @"sec": @3.2, @"fg": @YES},
    ];
    BOOL full=[NSProcessInfo.processInfo.arguments containsObject:@"--real60"];
    BOOL quick=[NSProcessInfo.processInfo.arguments containsObject:@"--quick"];
    if(self.replayPath.length)steps=@[@{@"mode":@1,@"oled":@NO,@"sec":@(quick?16.0:68.0),@"fg":@YES,@"half":@(!full)}];
    NSMutableArray *results = [NSMutableArray array];
    __block NSUInteger idx = 0;
    __block void (^runStep)(void) = nil;
    __weak typeof(self) weakSelf = self;

    runStep = ^{
        LVApp *strong = weakSelf;
        if (!strong) { runStep = nil; return; }
        if (idx >= steps.count) {
            runStep = nil;
            NSData *json = [NSJSONSerialization dataWithJSONObject:results options:NSJSONWritingPrettyPrinted error:nil];
            [json writeToFile:strong.autotestPath atomically:YES];
            [NSApp terminate:nil];
            return;
        }
        NSDictionary *step = steps[idx];
        NSInteger m = [step[@"mode"] integerValue];
        BOOL oled = [step[@"oled"] boolValue];
        double sec = [step[@"sec"] doubleValue];
        strong.demoStride=(strong.replayPath.length && [NSProcessInfo.processInfo.arguments containsObject:@"--demo20"])?3:([step[@"half"] boolValue]?2:1);
        strong->_screen.videoSR=[step[@"sr"] boolValue];
        [strong setFrameGen:[step[@"fg"] boolValue] showHUD:NO];
        [strong setOled:oled showHUD:NO];
        [strong selectMode:m showHUD:NO];

        void (^nextBlock)(void) = runStep;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sec * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            NSMutableDictionary *snap = [[strong->_screen metricsSnapshot] mutableCopy];
            if(strong.replayPath.length && ([snap[@"inputWidth"] intValue]!=(strong.replayHeight*16/9) || [snap[@"elapsed"] doubleValue]<(quick?10:60) || (!full && [snap[@"generated"] intValue]<(quick?100:1000)))) {
                NSLog(@"Incomplete FG replay %@",snap);exit(77);
            }
            snap[@"oledColors"] = @(oled);
            snap[@"stepIndex"] = @(idx);
            [results addObject:snap];
            idx++;
            if (nextBlock) nextBlock();
        });
    };
    dispatch_async(dispatch_get_main_queue(), runStep);
}

- (void)noteMouseActivity {
    _lastMouseMove = CACurrentMediaTime();
    if (_cursorHiddenByIdle) {
        _cursorHiddenByIdle = NO;
        [NSCursor setHiddenUntilMouseMoves:NO];
    }
    if (_chromeHiddenByIdle) {
        _chromeHiddenByIdle = NO;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.15;
            self->_controls.animator.alphaValue = 1.0;
            self->_status.animator.alphaValue = 1.0;
        } completionHandler:nil];
    }
}

- (void)updateIdleCursor {
    if (!_window || !_screen || _input.isMouseCaptured) return;
    BOOL active = [NSApp isActive] && _window.isKeyWindow && _window.visible && NSApp.modalWindow == nil;
    if (!active) {
        [self noteMouseActivity];
        return;
    }
    NSPoint loc = [_window mouseLocationOutsideOfEventStream];
    NSPoint pt = [_screen convertPoint:loc fromView:nil];
    BOOL overVideo = NSPointInRect(pt, _screen.bounds);
    if (!overVideo) {
        [self noteMouseActivity];
        return;
    }
    if (!_cursorHiddenByIdle && (CACurrentMediaTime() - _lastMouseMove >= 2.0)) {
        _cursorHiddenByIdle = YES;
        [NSCursor setHiddenUntilMouseMoves:YES];
        if (!(_window.styleMask & NSWindowStyleMaskFullScreen) && !_chromeHiddenByIdle) {
            _chromeHiddenByIdle = YES;
            [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
                ctx.duration = 0.25;
                self->_controls.animator.alphaValue = 0.0;
                self->_status.animator.alphaValue = 0.0;
            } completionHandler:nil];
        }
    }
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender { return YES; }

- (BOOL)inputForeground {
    return NSApp.isActive && _window.isKeyWindow && NSApp.modalWindow == nil && !_window.attachedSheet;
}

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action == @selector(pressHome:)) return self.usbHomeAvailable && !_bindingEditor;
    if (item.action == @selector(testControllerRumble:)) return ((GCController *)item.representedObject).haptics != nil;
    if (item.action == @selector(editBindings:)) return !_bindingEditor;
    if (item.action == @selector(returnSwitchControls:)) return _input.isGamepadForwarding || _input.isMouseCaptured;
    if (item == _keyboardMouseItem || item == _gamepadsItem) return self.usbInputAvailable && !_bindingEditor;
    return YES;
}

- (void)toggleGamepadFeature:(NSMenuItem *)item {
    const BOOL enable = item.state != NSControlStateValueOn;
    if (item.tag == 1) {
        _input.motionEnabled = enable;
        [NSUserDefaults.standardUserDefaults setBool:enable forKey:@"ControllerMotion"];
    } else {
        _input.rumbleEnabled = enable;
        [NSUserDefaults.standardUserDefaults setBool:enable forKey:@"ControllerRumble"];
    }
    item.state = enable ? NSControlStateValueOn : NSControlStateValueOff;
    [_input sampleForeground:self.usbInputAvailable && [self inputForeground]];
}

- (void)toggleGamepadForwarding:(id)sender {
    if (!self.usbInputAvailable || _bindingEditor) return;
    _input.gamepadForwarding = !_input.isGamepadForwarding;
    _gamepadsItem.state = _input.isGamepadForwarding ? NSControlStateValueOn : NSControlStateValueOff;
    [_input sampleForeground:[self inputForeground]];
}

- (void)returnSwitchControls:(id)sender {
    _input.gamepadForwarding = NO;
    _gamepadsItem.state = NSControlStateValueOff;
    [self pauseInput];
    [self showHUDTitle:LVL(@"Switch controls", @"Управление на Switch")
              subtitle:LVL(@"Mac gamepads · ⇧⌘G", @"Геймпады Mac · ⇧⌘G") symbol:@"gamecontroller"];
}

- (void)pressHome:(id)sender {
    if (self.usbHomeAvailable && !_bindingEditor) [_input pulseHome];
}

- (void)editBindings:(id)sender {
    if (_bindingEditor) return;
    [self pauseInput];
    _bindingEditor = [[LVBindingEditor alloc] initWithBindings:_bindings];
    [self updateInputButtonsUI];
    __weak typeof(self) weakSelf = self;
    [_bindingEditor presentForWindow:_window completion:^(LVBindings *bindings) {
        LVApp *strong = weakSelf;
        if (!strong) return;
        if (bindings) {
            [bindings save];
            strong->_bindings = bindings;
            [strong->_input setBindings:bindings];
            [strong syncMouseSensitivityMenu];
            [strong showHUDTitle:LVL(@"Controls Updated", @"Управление обновлено")
                        subtitle:LVL(@"New bindings and settings saved", @"Новые клавиши, мышь и настройки сохранены")
                          symbol:@"gamecontroller.fill"];
        }
        strong->_bindingEditor = nil;
        [strong updateInputButtonsUI];
    }];
}

- (void)setMouseSensitivityFromMenu:(NSMenuItem *)item {
    _bindings.mouseSensitivityPercent = item.tag;
    [_bindings save];
    [_input setMouseSensitivity:item.tag / 100.0];
    [self syncMouseSensitivityMenu];
}

- (void)toggleKeyboardMouse:(id)sender {
    if (_input.isMouseCaptured) {
        [self returnSwitchControls:nil];
    } else if (self.usbInputAvailable && [self inputForeground] && !_bindingEditor) {
        [self noteMouseActivity];
        if ([_input captureMouse]) {
            NSRect center = NSMakeRect(NSMidX(_screen.bounds), NSMidY(_screen.bounds), 0, 0);
            NSPoint point = [_window convertRectToScreen:[_screen convertRect:center toView:nil]].origin;
            CGWarpMouseCursorPosition(CGPointMake(point.x, NSMaxY(NSScreen.screens.firstObject.frame) - point.y));
            [self updateInputButtonsUI];
            [self showHUDTitle:LVL(@"Keyboard & Mouse Captured", @"Клавиатура и мышь подключены к Switch")
                      subtitle:LVL(@"Esc returns control to Switch", @"Esc возвращает управление на Switch")
                        symbol:@"keyboard.badge.ellipsis"];
        } else {
            NSBeep();
        }
    }
}

- (void)releaseKeyboardMouse {
    [_input releaseMouse];
    [self updateInputButtonsUI];
}

- (void)pauseInput {
    [self releaseKeyboardMouse];
    [_input sampleForeground:NO];
    [self noteMouseActivity];
}

- (void)applicationDidResignActive:(NSNotification *)note { [self pauseInput]; }
- (void)applicationWillTerminate:(NSNotification *)note {
    BOOL hadUsbInput = self.usbInputAvailable;
    _input.gamepadForwarding = NO;
    [self pauseInput];
    if (hadUsbInput) {
        [NSThread sleepForTimeInterval:0.05];
    }
    if (_recorder.isRecording) {
        [_recorder stopRecordingWithCompletion:nil];
    }
    if (_streamActivity) {
        [NSProcessInfo.processInfo endActivity:_streamActivity];
        _streamActivity = nil;
    }
    self.generation += 1;
    [_inputTimer invalidate];
    _inputTimer = nil;
    [_uiTimer invalidate];
    _uiTimer = nil;
    if (_keyMonitor) { [NSEvent removeMonitor:_keyMonitor]; _keyMonitor = nil; }
    if (_mouseMonitor) { [NSEvent removeMonitor:_mouseMonitor]; _mouseMonitor = nil; }
}

- (void)windowDidChangeOcclusionState:(NSNotification *)note {
    if (note.object==_window && !self.autotestPath.length)
        _screen.occluded=(_window.occlusionState & NSWindowOcclusionStateVisible)==0;
}
- (void)windowDidResignKey:(NSNotification *)note { [self pauseInput]; }
- (void)windowDidResize:(NSNotification *)note { [self positionHUD]; [self updateDisplayInfo]; }
- (void)windowDidMove:(NSNotification *)note { [self positionHUD]; }
- (void)windowDidChangeScreen:(NSNotification *)note { [self positionHUD]; [self updateDisplayInfo]; }

- (void)windowWillEnterFullScreen:(NSNotification *)note {
    [NSLayoutConstraint deactivateConstraints:_regular];
    [NSLayoutConstraint activateConstraints:_full];
    _controls.hidden = YES; _status.hidden = YES;
}
- (void)windowDidExitFullScreen:(NSNotification *)note {
    [NSLayoutConstraint deactivateConstraints:_full];
    [NSLayoutConstraint activateConstraints:_regular];
    _controls.hidden = NO; _status.hidden = NO;
    _chromeHiddenByIdle = NO;
    _controls.alphaValue = 1.0;
    _status.alphaValue = 1.0;
    [self positionHUD];
    [self updateDisplayInfo];
}

- (void)menuMode:(NSMenuItem *)item { [self selectMode:item.tag showHUD:YES]; }
- (void)mode:(id)sender { [self selectMode:_modes.selectedSegment showHUD:YES]; }
- (void)toggleOLED:(id)sender { [self setOled:!_screen.oledColors showHUD:YES]; }
- (void)toggleSMAA:(id)sender { [self setSmaa:!_screen.smaaEnabled showHUD:YES]; }
- (void)toggleSight:(NSMenuItem *)item {
    _screen.protectSight=!_screen.protectSight;
    item.state=_screen.protectSight?NSControlStateValueOn:NSControlStateValueOff;
    [self showHUDTitle:LVL(@"Crosshair protection",@"Защита прицела")
              subtitle:_screen.protectSight?LVL(@"On",@"Вкл"):LVL(@"Off",@"Выкл")
                symbol:@"scope"];
}
- (void)toggleForeground:(NSMenuItem *)item {
    _screen.protectForeground=!_screen.protectForeground;
    item.state=_screen.protectForeground?NSControlStateValueOn:NSControlStateValueOff;
    [self showHUDTitle:LVL(@"Foreground during turns",@"Защита силуэта при повороте")
              subtitle:_screen.protectForeground?LVL(@"On",@"Вкл"):LVL(@"Off",@"Выкл")
                symbol:@"square.on.square"];
}
- (void)toggleCameraMotion:(NSMenuItem *)item {
    _screen.cameraMotion=!_screen.cameraMotion;
    item.state=_screen.cameraMotion?NSControlStateValueOn:NSControlStateValueOff;
    [self showHUDTitle:LVL(@"Camera motion",@"Движение камеры")
              subtitle:_screen.cameraMotion?LVL(@"Global and local motion",@"Камера и объекты"):LVL(@"Local motion only",@"Только локальное движение")
                symbol:@"video"];
}
- (void)toggleLowLatency:(NSMenuItem *)sender {
    _screen.lowLatency=!_screen.lowLatency;
    sender.state=_screen.lowLatency?NSControlStateValueOn:NSControlStateValueOff;
}
- (void)toggleTSR:(NSMenuItem *)sender {
    BOOL on=sender.state!=NSControlStateValueOn;
    _screen.temporalSR=on;
    if(on){
        _screen.videoSR=NO;
        [self setSmaa:YES showHUD:NO];
        [self selectMode:LVUpscaleModeUltraM4 showHUD:NO];
    }
    [self updateModeUI];
    [self showHUDTitle:on?@"LiteView TSR":@"MetalFX Spatial"
              subtitle:on?LVL(@"Active when upscaling · AA+ on",@"При увеличении разрешения · AA+ вкл"):LVL(@"TSR off",@"TSR выключен")
                symbol:@"sparkles"];
}
- (void)toggleVideoSR:(NSMenuItem *)sender {
    _screen.videoSR=!_screen.videoSR;
    if(_screen.videoSR)_screen.temporalSR=NO;
    [self updateModeUI];
    if(_screen.videoSR && _screen.mode!=LVUpscaleModeUltraM4) [self selectMode:LVUpscaleModeUltraM4 showHUD:NO];
    [self showHUDTitle:_screen.videoSR?@"Apple Video SR":@"MetalFX"
              subtitle:_screen.videoSR?LVL(@"720p to 1080p · MetalFX fallback",@"720p → 1080p · резервный режим MetalFX"):@"Ultra M4"
                symbol:@"sparkles"];
}
- (void)toggleFrameGen:(id)sender { [self setFrameGen:!_screen.frameGenEnabled showHUD:YES]; }
- (void)toggleStatsHUD:(id)sender { [self setStatsHudVisible:!_statsHudVisible showHUD:YES]; }
- (void)toggleMute:(id)sender {
    BOOL muted = !self.soundMuted;
    self.soundMuted = muted;
    self.activeSound.muted = muted;
    _movie.muted = muted;
    [self updateModeUI];
    [self showHUDTitle:(muted ? LVL(@"Audio Muted", @"Звук выключен") : LVL(@"Audio Unmuted", @"Звук включён"))
              subtitle:(muted ? LVL(@"Stream continues muted", @"Поток продолжается без звука") : LVL(@"48 kHz playback", @"Воспроизведение 48 кГц"))
                symbol:(muted ? @"speaker.slash.fill" : @"speaker.wave.2.fill")];
}

- (void)updateRecordUI {
    BOOL rec = _recorder.isRecording;
    _recordButton.state = rec ? NSControlStateValueOn : NSControlStateValueOff;
    if (@available(macOS 10.14, *)) {
        _recordButton.bezelColor = rec ? [NSColor systemRedColor] : nil;
    }
    _recordMenuItem.state = rec ? NSControlStateValueOn : NSControlStateValueOff;
    _recordMenuItem.title = rec ? LVL(@"Stop Recording", @"Остановить запись") : LVL(@"Record MP4", @"Запись MP4");
}

- (void)takeScreenshot:(id)sender {
    (void)sender;
    NSError *err = nil;
    NSURL *url = [_recorder saveScreenshotError:&err];
    if (url) {
        [self showHUDTitle:LVL(@"Screenshot Saved", @"Скриншот сохранён")
                  subtitle:url.lastPathComponent
                    symbol:@"camera.fill"];
    } else {
        [self showHUDTitle:LVL(@"Screenshot Failed", @"Ошибка скриншота")
                  subtitle:(err.localizedDescription ?: @"")
                    symbol:@"exclamationmark.triangle.fill"];
    }
}

- (void)toggleRecording:(id)sender {
    (void)sender;
    if (_recorder.isRecording) {
        [_recorder stopRecordingWithCompletion:^(NSURL *url, NSError *err) {
            [self updateRecordUI];
            if (url) {
                [self showHUDTitle:LVL(@"Recording Saved", @"Запись сохранена")
                          subtitle:url.lastPathComponent
                            symbol:@"checkmark.circle.fill"];
            } else {
                [self showHUDTitle:LVL(@"Recording Failed", @"Ошибка записи")
                          subtitle:(err.localizedDescription ?: @"")
                            symbol:@"exclamationmark.triangle.fill"];
            }
        }];
        [self updateRecordUI];
        return;
    }

    NSURL *movies = [NSFileManager.defaultManager URLsForDirectory:NSMoviesDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *dir = [movies URLByAppendingPathComponent:@"LiteView" isDirectory:YES];
    NSError *err = nil;
    if ([_recorder startRecordingToDirectory:dir error:&err]) {
        [self updateRecordUI];
        [self showHUDTitle:LVL(@"Recording Started", @"Запись началась")
                  subtitle:LVL(@"Press ⌘R to stop and save MP4", @"Нажмите ⌘R для остановки и сохранения MP4")
                    symbol:@"record.circle.fill"];
    } else {
        [self showHUDTitle:LVL(@"Recording Failed", @"Ошибка записи")
                  subtitle:(err.localizedDescription ?: @"")
                    symbol:@"exclamationmark.triangle.fill"];
    }
}

- (void)checkForUpdates:(id)sender {
    (void)sender;
    NSURL *apiURL = [NSURL URLWithString:@"https://api.github.com/repos/Ynwateam/LiteView/releases/latest"];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:apiURL];
    [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [req setValue:@"LiteView" forHTTPHeaderField:@"User-Agent"];

    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (err || !data.length) {
                NSAlert *a = [NSAlert new];
                a.messageText = LVL(@"Update Check Failed", @"Не удалось проверить обновления");
                a.informativeText = err.localizedDescription ?: LVL(@"Check your internet connection.", @"Проверьте подключение к интернету.");
                [a runModal];
                return;
            }
            NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            NSString *tag = [json isKindOfClass:NSDictionary.class] ? json[@"tag_name"] : nil;
            NSString *htmlUrl = [json isKindOfClass:NSDictionary.class] ? json[@"html_url"] : nil;
            if (![tag isKindOfClass:NSString.class] || !tag.length) {
                NSAlert *a = [NSAlert new];
                a.messageText = LVL(@"Update Check Failed", @"Не удалось проверить обновления");
                a.informativeText = LVL(@"Could not read release metadata from GitHub.", @"Не удалось прочитать данные релиза с GitHub.");
                [a runModal];
                return;
            }
            NSString *remoteVer = [tag hasPrefix:@"v"] ? [tag substringFromIndex:1] : tag;
            NSString *localVer = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"0.0.0";
            BOOL newer = ([remoteVer compare:localVer options:NSNumericSearch] == NSOrderedDescending);

            NSAlert *a = [NSAlert new];
            if (newer) {
                a.messageText = [NSString stringWithFormat:LVL(@"LiteView %@ is available", @"Доступна новая версия LiteView %@"), tag];
                a.informativeText = [NSString stringWithFormat:LVL(@"You are currently running v%@.", @"Сейчас установлена версия v%@."), localVer];
                [a addButtonWithTitle:LVL(@"Open Release Page", @"Открыть страницу релиза")];
                [a addButtonWithTitle:LVL(@"Later", @"Позже")];
                if ([a runModal] == NSAlertFirstButtonReturn && [htmlUrl isKindOfClass:NSString.class]) {
                    NSURL *u = [NSURL URLWithString:htmlUrl];
                    if (u) [[NSWorkspace sharedWorkspace] openURL:u];
                }
            } else {
                a.messageText = LVL(@"You're up to date", @"У вас актуальная версия");
                a.informativeText = [NSString stringWithFormat:LVL(@"LiteView v%@ is the latest release.", @"LiteView v%@ — последняя версия."), localVer];
                [a addButtonWithTitle:@"OK"];
                [a runModal];
            }
        });
    }] resume];
}

- (NSUInteger)nextSource {
    [self pauseInput];
    if (_streamActivity) {
        [NSProcessInfo.processInfo endActivity:_streamActivity];
        _streamActivity = nil;
    }
    _usingUSB = NO;
    self.usbInputAvailable = NO;
    self.usbHomeAvailable = NO;
    [self updateInputButtonsUI];
    [self updateModeUI];
    _usbMenuItem.state = NSControlStateValueOff;
    _demoMenuItem.state = NSControlStateValueOff;
    _sightMenuItem.state = NSControlStateValueOff;
    _groveDemoItem.state = _duskDemoItem.state = _textDemoItem.state = _slatsDemoItem.state = _layerDemoItem.state = NSControlStateValueOff;
    [_movie pause]; [_movieTimer invalidate]; _movieTimer = nil; _movie = nil; _movieOutput = nil;
    self.generation += 1;
    _screen.generation = self.generation;
    _screen.details = LVL(@"Waiting for frame", @"Ожидание кадра");
    return self.generation;
}

- (void)openMovie:(id)sender {
    [self pauseInput];
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.allowedContentTypes = @[UTTypeMovie, UTTypeMPEG4Movie, UTTypeQuickTimeMovie];
    if ([panel runModal] != NSModalResponseOK) return;
    _manualNonUSB = YES;
    NSUInteger gen = [self nextSource];
    AVPlayerItem *item = [AVPlayerItem playerItemWithURL:panel.URL];
    _movieOutput = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:@{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
        (id)kCVPixelBufferMetalCompatibilityKey: @YES
    }];
    [item addOutput:_movieOutput];
    _movie = [AVPlayer playerWithPlayerItem:item];
    _movie.muted = self.soundMuted;
    _movieTime = kCMTimeInvalid;
    _movieSeq = 0;
    self.state = panel.URL.lastPathComponent;
    [_movie play];
    _movieTimer = [NSTimer timerWithTimeInterval:1.0 / 120 repeats:YES block:^(NSTimer *timer) {
        if (self.generation != gen) return;
        if (item.status == AVPlayerItemStatusFailed) { self.state = item.error.localizedDescription; [timer invalidate]; return; }
        double arrival = CACurrentMediaTime();
        CMTime t = [self->_movieOutput itemTimeForHostTime:arrival];
        if (![self->_movieOutput hasNewPixelBufferForItemTime:t]) {
            if (self->_movie.rate == 0 && CMTIME_IS_NUMERIC(item.duration) &&
                CMTimeGetSeconds(item.duration) - CMTimeGetSeconds(item.currentTime) < 0.05) {
                [timer invalidate]; self.state = LVL(@"Video finished", @"Видео завершено");
            }
            return;
        }
        CMTime actual = kCMTimeInvalid;
        CVPixelBufferRef p = [self->_movieOutput copyPixelBufferForItemTime:t itemTimeForDisplay:&actual];
        if (p) {
            if (!CMTIME_IS_NUMERIC(actual)) actual = t;
            if (CMTIME_IS_NUMERIC(self->_movieTime) && CMTimeGetSeconds(CMTimeSubtract(actual, self->_movieTime)) > 0.065) self->_movieSeq++;
            self->_movieTime = actual;
            [self->_screen submit:p pts:(uint64_t)MAX(0, CMTimeGetSeconds(actual) * 1000000) sequence:self->_movieSeq++ arrival:arrival generation:gen];
            CFRelease(p);
        }
    }];
    [NSRunLoop.mainRunLoop addTimer:_movieTimer forMode:NSRunLoopCommonModes];
}

- (void)selectDemoRate:(NSMenuItem *)item {
    if(item.tag<1 || item.tag>3 || self.demoStride==(NSUInteger)item.tag)return;
    self.demoStride=item.tag;
    for(NSMenuItem *entry in item.menu.itemArray)
        entry.state=entry==item?NSControlStateValueOn:NSControlStateValueOff;
    if(_usingUSB || _movie || self.autotestPath.length)return;
    for(NSMenuItem *demo in @[_groveDemoItem,_duskDemoItem,_textDemoItem,_slatsDemoItem,_layerDemoItem]){
        if(demo.state==NSControlStateValueOn){[self testDemo:demo];return;}
    }
    if(_sightMenuItem.state==NSControlStateValueOn)[self sightDemo:item];
    else if(_demoMenuItem.state==NSControlStateValueOn)[self demo:item];
}
- (void)sightDemo:(id)sender {
    _manualNonUSB=YES;
    [self stream:NO demoName:@"sight"];
}
- (void)testDemo:(NSMenuItem *)sender {
    _manualNonUSB=YES;
    [self stream:NO demoName:sender==_groveDemoItem?@"grove":sender==_duskDemoItem?@"dusk":sender==_textDemoItem?@"hud":(sender==_slatsDemoItem?@"slats":@"foreground")];
}
- (void)demo:(id)sender {
    if (sender) _manualNonUSB = YES;
    [self stream:NO];
}
- (void)usb:(id)sender {
    _manualNonUSB = NO;
    [self stream:YES];
}

- (void)captureUSBVideo:(id)sender {
    if (!_usingUSB) [self usb:nil];
    self.videoCaptureRequest++;
    self.state = LVL(@"USB Diagnostics · waiting for keyframe", @"Диагностика USB · жду ключевой кадр");
}

static CVPixelBufferRef decodeJPEGToBGRA(NSData *jpeg) {
    if (!jpeg.length) return NULL;
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)jpeg, NULL);
    if (!src) return NULL;
    CGImageRef cg = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    CFRelease(src);
    if (!cg) return NULL;

    size_t w = CGImageGetWidth(cg);
    size_t h = CGImageGetHeight(cg);
    if (!w || !h) {
        CGImageRelease(cg);
        return NULL;
    }

    NSDictionary *attrs = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
    CVPixelBufferRef pb = NULL;
    CVReturn cr = CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA,
                                      (__bridge CFDictionaryRef)attrs, &pb);
    if (cr != kCVReturnSuccess || !pb) {
        CGImageRelease(cg);
        return NULL;
    }

    CVPixelBufferLockBaseAddress(pb, 0);
    void *base = CVPixelBufferGetBaseAddress(pb);
    size_t bpr = CVPixelBufferGetBytesPerRow(pb);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(base, w, h, 8, bpr, cs,
                                             kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
    CGColorSpaceRelease(cs);
    if (ctx) {
        CGContextSetBlendMode(ctx, kCGBlendModeCopy);
        CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), cg);
        CGContextRelease(ctx);
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
    CGImageRelease(cg);
    if (!ctx) {
        CVPixelBufferRelease(pb);
        return NULL;
    }
    return pb;
}

static void videoPacketHeader(uint8_t header[20], uint8_t kind, uint64_t pts, uint32_t size) {
    memset(header, 0, 20);
    memcpy(header, "LV01", 4);
    header[4] = kind;
    uint32_t length = CFSwapInt32HostToLittle(size);
    uint64_t timestamp = CFSwapInt64HostToLittle(pts);
    memcpy(header + 8, &length, 4);
    memcpy(header + 12, &timestamp, 8);
}

static void appendVideoPacket(NSMutableData *target, uint8_t kind, uint64_t pts, NSData *bytes) {
    uint8_t header[20];
    videoPacketHeader(header, kind, pts, (uint32_t)bytes.length);
    [target appendBytes:header length:sizeof(header)];
    [target appendData:bytes];
}

- (void)stream:(BOOL)usb {
    [self stream:usb demoName:@"demo"];
}
- (void)stream:(BOOL)usb demoName:(NSString *)name {
    BOOL shortLoop=![name isEqualToString:@"demo"];
    BOOL is900=shortLoop && ![name isEqualToString:@"dusk"] && ![name isEqualToString:@"slats"];
    if(self.autotestPath.length && usb) { NSLog(@"Ignoring USB during isolated display test");return; }
    NSUInteger initialRequest = self.videoCaptureRequest;
    NSUInteger gen = [self nextSource];
    _usingUSB = usb;
    if (usb && !_streamActivity) {
        _streamActivity = [NSProcessInfo.processInfo beginActivityWithOptions:(NSActivityUserInitiated | NSActivityIdleDisplaySleepDisabled)
                                                                       reason:@"LiteView active USB stream"];
    }
    NSMenuItem *source=usb?_usbMenuItem:_demoMenuItem;
    if([name isEqualToString:@"sight"])source=_sightMenuItem;
    if([name isEqualToString:@"grove"])source=_groveDemoItem;
    if([name isEqualToString:@"dusk"])source=_duskDemoItem;
    if([name isEqualToString:@"slats"])source=_slatsDemoItem;
    if([name isEqualToString:@"foreground"])source=_layerDemoItem;
    if([name isEqualToString:@"hud"])source=_textDemoItem;
    source.state=NSControlStateValueOn;
    [self updateModeUI];
    self.usbIngress = nil;
    self.usbFps = 0.0;
    self.usbMbps = 0.0;
    self.usbCodecLabel = nil;
    self.state = usb ? LVL(@"USB · waiting for LiteView/1 sender", @"USB · ожидаю отправитель LiteView/1") : (self.demoStride==3 ? LVL(@"Demo · 20 fps input",@"Демо · вход 20 к/с") : self.demoStride==2 ? LVL(@"Demo · 30 fps input",@"Демо · вход 30 к/с") : (is900?LVL(@"Demo · 900p60", @"Демо · 900p60"):LVL(@"Demo · 720p60", @"Демо · 720p60")));
    dispatch_async(_reader, ^{
        LVActive active = ^BOOL { return self.generation == gen; };
        NSString *metricsPath = usb ? self.usbMetricsPath : nil;
        FILE *metrics = metricsPath.length ? fopen(metricsPath.fileSystemRepresentation, "a") : NULL;
        NSString *capturePath = usb ? self.usbCapturePath : nil;
        __block FILE *usbCapture = capturePath.length ? fopen(capturePath.fileSystemRepresentation, "ab") : NULL;
        __block size_t capturedBytes = 0;
        if (usbCapture) setvbuf(usbCapture, NULL, _IOFBF, 128 * 1024);
        else if (capturePath.length) NSLog(@"LiteView USB capture: %s", strerror(errno));
        if (metrics) {
            setvbuf(metrics, NULL, _IOLBF, 0);
            fprintf(metrics, "start\t%lu\t%.6f\n", (unsigned long)gen, CACurrentMediaTime());
        } else if (metricsPath.length) {
            NSLog(@"LiteView USB metrics: %s", strerror(errno));
        }
        LVDecoder *decoder = [[LVDecoder alloc] initPreferringSoftware:NO];
        dispatch_queue_t videoQueue = dispatch_queue_create("LiteView.VideoDecode", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,QOS_CLASS_USER_INITIATED,0));
        LVSound *sound = [LVSound new];
        sound.muted = self.soundMuted;
        self.activeSound = sound;
        __block uint64_t seq = 0, basePts = 0;
        __block BOOL first = YES;
        __block _Atomic BOOL failed = NO;
        __block double start = 0;
        __block BOOL wasRecovering = NO;
        __block BOOL configuredOnce = NO;
        __block BOOL menuShown = NO;
        __block NSUInteger captureRequest = initialRequest;
        __block NSMutableData *captureData = nil;
        __block double captureStarted = 0;
        __block uint8_t inputCodec = 0;
        __block double lastUiReport = 0;
        __block NSUInteger windowTotalBytes = 0;
        NSMutableArray<NSArray<NSNumber *> *> *rxWindow = [NSMutableArray array];
        LVPacket receive = ^(uint8_t kind, uint64_t pts, NSData *bytes) { @autoreleasepool {
            if (!active() || atomic_load(&failed)) return;
            if (self.replayPath.length && (usb || (kind!=1 && kind!=2))) { NSLog(@"Unexpected packet in isolated replay");exit(75); }
            if (!usb) {
                if (first) { start = CACurrentMediaTime(); basePts = pts; first = NO; }
                double due = start + ((double)pts - (double)basePts) / 1e6;
                if(self.replayPath.length && [NSProcessInfo.processInfo.arguments containsObject:@"--jitter"] && kind==2) {
                    if(seq%29==8) due+=.021;
                    else if(seq%11==4) due+=.006;
                }
                while (active() && due > CACurrentMediaTime()) [NSThread sleepForTimeInterval:MIN(0.01, due - CACurrentMediaTime())];
                if (!active()) return;
            }
            double arrival = CACurrentMediaTime();
            if (usb && (kind == 2 || kind == 5)) {
                NSString *codec = kind == 2 ? @"H.264" : @"JPEG";
                if (kind != inputCodec) {
                    inputCodec = kind;
                    lastUiReport = arrival;
                    windowTotalBytes = 0;
                    [rxWindow removeAllObjects];
                    self.usbCodecLabel = codec;
                    self.usbFps = 0.0;
                    self.usbMbps = 0.0;
                    self.usbIngress = [@"USB · " stringByAppendingString:codec];
                }
                [rxWindow addObject:@[@(arrival), @(bytes.length)]];
                windowTotalBytes += bytes.length;
                while (rxWindow.count > 2 && (arrival - rxWindow.firstObject[0].doubleValue) > 1.5) {
                    windowTotalBytes -= rxWindow.firstObject[1].unsignedIntegerValue;
                    [rxWindow removeObjectAtIndex:0];
                }
                if (rxWindow.count >= 2 && (arrival - lastUiReport) >= 0.25) {
                    double span = arrival - rxWindow.firstObject[0].doubleValue;
                    if (span > 0.1) {
                        double rxFps = (double)(rxWindow.count - 1) / span;
                        NSUInteger rateBytes = windowTotalBytes - rxWindow.firstObject[1].unsignedIntegerValue;
                        double rxMbps = (double)rateBytes * 8e-6 / span;
                        self.usbFps = rxFps;
                        self.usbMbps = rxMbps;
                        self.usbIngress = [NSString stringWithFormat:LVL(@"USB · %@ · rx %.1f fps · %.1f Mbps", @"USB · %@ · приём %.1f к/с · %.1f Мбит/с"),
                                           codec, rxFps, rxMbps];
                        lastUiReport = arrival;
                    }
                }
            }
            if (metrics && (kind == 1 || kind == 2 || kind == 5)) {
                fprintf(metrics, "packet\t%lu\t%.6f\t%u\t%llu\t%zu\n",
                        (unsigned long)gen, arrival, kind, (unsigned long long)pts, bytes.length);
            }
            if (usbCapture && (kind == 1 || kind == 2 || kind == 4)) {
                uint8_t header[20];
                videoPacketHeader(header, kind, pts, (uint32_t)bytes.length);
                const size_t size = sizeof(header) + bytes.length;
                if (capturedBytes + size > 1024 * 1024 * 1024 ||
                    fwrite(header, sizeof(header), 1, usbCapture) != 1 ||
                    fwrite(bytes.bytes, bytes.length, 1, usbCapture) != 1) {
                    if (ferror(usbCapture)) NSLog(@"LiteView USB capture: %s", strerror(errno));
                    fclose(usbCapture);
                    usbCapture = NULL;
                } else {
                    capturedBytes += size;
                }
            }
            if (usb && (kind == 1 || kind == 2)) {
                if (kind == 1 && self.videoCaptureRequest != captureRequest) {
                    captureRequest = self.videoCaptureRequest;
                    captureData = [NSMutableData data];
                    captureStarted = arrival;
                }
                if (captureData) {
                    if (arrival - captureStarted < 5.0 && captureData.length + bytes.length < 20 * 1024 * 1024) {
                        appendVideoPacket(captureData, kind, pts, bytes);
                    } else {
                        NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"LiteView-USB-H264.lv"];
                        if ([captureData writeToFile:path atomically:YES]) {
                            self.state = LVL(@"USB Diagnostics · input video saved", @"Диагностика USB · входное видео записано");
                            NSLog(@"LiteView capture: %@", path);
                        } else {
                            self.state = LVL(@"Failed to save diagnostic video", @"Не удалось записать диагностическое видео");
                        }
                        captureData = nil;
                    }
                }
            }
            if (kind == 3) {
                [sound play:bytes];
                [self->_recorder pushAudioPCM:bytes];
                if (sound.issue && active()) self.state = [LVL(@"Audio: ", @"Звук: ") stringByAppendingString:sound.issue];
            }
            if (kind == 1 || kind == 2) {
                uint64_t frameID = (kind == 2) ? seq++ : 0;
                NSUInteger stride=usb?1:MAX(1u,self.demoStride);
                dispatch_async(videoQueue, ^{ @autoreleasepool {
                    if (!active() || atomic_load(&failed)) return;
                    menuShown = NO;
                    if (kind == 1) {
                        BOOL firstConfig = !configuredOnce;
                        if (![decoder configure:bytes]) {
                            atomic_store(&failed, YES);
                        } else {
                            configuredOnce = YES;
                            if (usb && firstConfig) self.state = [@"USB · " stringByAppendingString:decoder.decoderName];
                        }
                    } else {
                        if (![decoder decode:bytes pts:pts output:^(CVPixelBufferRef image) {
                            if (metrics) {
                                fprintf(metrics, "decoded\t%lu\t%.6f\t%llu\t%zu\t%zu\n",
                                        (unsigned long)gen, CACurrentMediaTime(), (unsigned long long)pts,
                                        CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image));
                            }
                            if(self.replayPath.length && (CVPixelBufferGetWidth(image)!=(self.replayHeight*16/9) || CVPixelBufferGetHeight(image)!=self.replayHeight)) exit(76);
                            if(frameID%stride)return;
                            [self->_recorder pushVideoFrame:image];
                            [self->_screen submit:image pts:pts sequence:(frameID/stride) arrival:arrival generation:gen];
                        }]) {
                            atomic_store(&failed, YES);
                        }
                        BOOL recovering = decoder.isRecovering;
                        if (recovering != wasRecovering) {
                            self.state = recovering ? LVL(@"H.264 · stream break, waiting for keyframe", @"H.264 · разрыв потока, жду ключевой кадр")
                                : (usb ? [LVL(@"USB · video recovered · ", @"USB · видео восстановлено · ") stringByAppendingString:decoder.decoderName] : (self.demoStride==3 ? LVL(@"Demo · 20 fps input",@"Демо · вход 20 к/с") : self.demoStride==2 ? LVL(@"Demo · 30 fps input",@"Демо · вход 30 к/с") : (is900?LVL(@"Demo · 900p60", @"Демо · 900p60"):LVL(@"Demo · 720p60", @"Демо · 720p60"))));
                            wasRecovering = recovering;
                        }
                    }
                    if (atomic_load(&failed) && active()) {
                        self.usbIngress = nil;
                        self.state = LVL(@"H.264 error · restart source", @"Ошибка H.264 · перезапусти источник");
                    }
                }});
            }
            if (kind == 5) {
                uint64_t frameID = seq++;
                dispatch_async(videoQueue, ^{ @autoreleasepool {
                    if (!active() || atomic_load(&failed)) return;
                    CVPixelBufferRef image = decodeJPEGToBGRA(bytes);
                    if (image) {
                        [self->_recorder pushVideoFrame:image];
                        [self->_screen submit:image pts:pts sequence:frameID arrival:arrival generation:gen];
                        CVPixelBufferRelease(image);
                        if (!menuShown) {
                            menuShown = YES;
                            configuredOnce = NO;
                            self.state = LVL(@"USB · Menu (720p)", @"USB · Меню (720p)");
                        }
                    }
                }});
            }
            if (kind == 4) {
                LVInputRumble rumble;
                if (usb && bytes.length == sizeof(rumble)) {
                    [bytes getBytes:&rumble length:sizeof(rumble)];
                    if (lvInputRumbleValid(&rumble)) {
                        if (metrics) fprintf(metrics, "rumble\t%lu\t%.6f\t%u/%u\t%u/%u\t%u/%u\t%u/%u\n",
                            (unsigned long)gen, arrival, rumble.pads[0].low, rumble.pads[0].high,
                            rumble.pads[1].low, rumble.pads[1].high, rumble.pads[2].low, rumble.pads[2].high,
                            rumble.pads[3].low, rumble.pads[3].high);
                        dispatch_async(dispatch_get_main_queue(), ^{
                            if (active() && self.usbInputAvailable && [self inputForeground] &&
                                CACurrentMediaTime() - arrival < 0.14) {
                                [self->_input playRumble:rumble];
                            }
                        });
                        return;
                    }
                }
                NSString *msg = [[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding];
                if (msg.length && active()) {
                    if (metrics) {
                        fprintf(metrics, "trace\t%lu\t%.6f\t%s\n",
                                (unsigned long)gen, arrival, msg.UTF8String);
                    }
                    NSLog(@"LV_PROBE: %s", msg.UTF8String);
                    if (![msg hasPrefix:@"LVLOAD "]) self.state = msg;
                }
            }
        }};
        if (usb) {
            while (active() && !atomic_load(&failed)) {
                NSString *err = LVReadUSB(^BOOL { return active() && !atomic_load(&failed); }, receive, ^(NSString *s, BOOL inputAvailable, BOOL homeAvailable, BOOL advancedInput) {
                    if (metrics) fprintf(metrics, "connected\t%lu\t%.6f\n", (unsigned long)gen, CACurrentMediaTime());
                    if (active()) self.state = s;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (!active()) return;
                        self.usbInputAvailable = inputAvailable;
                        self.usbHomeAvailable = homeAvailable;
                        self->_input.advancedInput = advancedInput;
                        [self updateInputButtonsUI];
                        if (inputAvailable && self->_input.isGamepadForwarding) {
                            [self->_input sampleForeground:[self inputForeground]];
                        }
                    });
                }, ^LVInputReport { return [self->_input report]; },
                   ^LVInputMotion { return [self->_input motionReport]; });
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!active()) return;
                    self.usbInputAvailable = NO;
                    self.usbHomeAvailable = NO;
                    self->_input.advancedInput = NO;
                    [self pauseInput];
                    [self updateInputButtonsUI];
                });
                if (metrics && err) fprintf(metrics, "error\t%lu\t%.6f\t%s\n",
                                            (unsigned long)gen, CACurrentMediaTime(), err.UTF8String);
                if (err && active()) {
                    self.usbIngress = nil;
                    self.usbFps = 0.0;
                    self.usbMbps = 0.0;
                    self.usbCodecLabel = nil;
                    self.state = [err stringByAppendingString:LVL(@" · retry in 1s", @" · повтор через 1 с")];
                    dispatch_sync(videoQueue, ^{});
                    [sound stop]; seq += 2;
                    [NSThread sleepForTimeInterval:1];
                    dispatch_async(dispatch_get_main_queue(), ^{ if (active()) [self usb:nil]; });
                    break;
                }
            }
        } else {
            NSData *demo = self.replayPath.length?[NSData dataWithContentsOfFile:self.replayPath]:[NSData dataWithContentsOfURL:[NSBundle.mainBundle URLForResource:name withExtension:@"lv"]];
            if(self.replayPath.length)NSLog(@"FG replay %@ bytes=%lu",self.replayPath,(unsigned long)demo.length);
            if (!demo) self.state = LVL(@"Missing demo video", @"Отсутствует тестовый ролик");
            while (demo && active() && !atomic_load(&failed)) { @autoreleasepool {
                LVParser *parser = [LVParser new];
                first = YES; seq += 6;
                if (![parser push:demo packet:receive] || !parser.atBoundary) { self.state = LVL(@"Corrupted demo stream", @"Повреждён тестовый поток"); break; }
                double tail = start + (self.replayPath.length?(self.replayHeight==1080?3.0:1.5):(shortLoop?1.5:2.0)) - CACurrentMediaTime();
                if (active() && tail > 0 && tail < 0.1) [NSThread sleepForTimeInterval:tail];
            }}
        }
        dispatch_sync(videoQueue, ^{});
        if (usbCapture) fclose(usbCapture);
        if (metrics) {
            fprintf(metrics, "end\t%lu\t%.6f\n", (unsigned long)gen, CACurrentMediaTime());
            fclose(metrics);
        }
        [sound stop];
        if (self.activeSound == sound) self.activeSound = nil;
    });
}

@end

static int check(NSString *path) {
    NSData *file = [NSData dataWithContentsOfFile:path];
    if (!file.length) return 2;
    LVParser *parser = [LVParser new];
    LVDecoder *decoder = [[LVDecoder alloc] initPreferringSoftware:YES];
    __block int frames = 0, audio = 0, w = 0, h = 0;
    __block BOOL ok = YES;
    LVPacket packet = ^(uint8_t kind, uint64_t pts, NSData *b) {
        if (kind == 1) ok &= [decoder configure:b];
        if (kind == 3) audio += (int)b.length / 4;
        if (kind == 2) ok &= [decoder decode:b pts:pts output:^(CVPixelBufferRef p) {
            frames++; w = (int)CVPixelBufferGetWidth(p); h = (int)CVPixelBufferGetHeight(p);
        }];
    };
    for (NSUInteger i = 0; i < file.length; i += 701) { @autoreleasepool {
        if (![parser push:[file subdataWithRange:NSMakeRange(i, MIN(701, file.length - i))] packet:packet]) return 3;
    }}
    printf("H.264 frames=%d size=%dx%d stereo_samples=%d\n", frames, w, h, audio);
    return ok && parser.atBoundary && frames > 0 ? 0 : 4;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc == 3 && !strcmp(argv[1], "--check")) return check([NSString stringWithUTF8String:argv[2]]);
        NSApplication *app = [NSApplication sharedApplication];
        LVApp *delegate = [LVApp new];
        for (int i = 1; i + 1 < argc; i++) {
            if (!strcmp(argv[i], "--replay1080") || !strcmp(argv[i], "--replay900") || !strcmp(argv[i], "--replay720")) {
                delegate.replayHeight=!strcmp(argv[i],"--replay720")?720:(!strcmp(argv[i],"--replay900")?900:1080);
                delegate.replayPath=[NSString stringWithUTF8String:argv[i+1]];
            }
            if (!strcmp(argv[i], "--autotest")) delegate.autotestPath = [NSString stringWithUTF8String:argv[i + 1]];
            if (!strcmp(argv[i], "--usb-metrics")) delegate.usbMetricsPath = [NSString stringWithUTF8String:argv[i + 1]];
            if (!strcmp(argv[i], "--usb-capture")) delegate.usbCapturePath = [NSString stringWithUTF8String:argv[i + 1]];
        }
        app.delegate = delegate;
        [app run];
        (void)delegate;
    }
    return 0;
}
