#import "Input.h"
#import "L10n.h"
#import <Carbon/Carbon.h>
#import <GameController/GameController.h>
#import <CoreHaptics/CoreHaptics.h>
#import <QuartzCore/QuartzCore.h>
#import <os/lock.h>
#include <math.h>

static void scaleStick(double x, double y, double deadzone, int16_t *outX, int16_t *outY) {
    double magnitude = hypot(x, y);
    if (magnitude <= deadzone) {
        *outX = *outY = 0;
        return;
    }
    double gain = (fmin(magnitude, 1.0) - deadzone) / ((1.0 - deadzone) * magnitude);
    *outX = (int16_t)lrint(x * gain * LVInputAxisMax);
    *outY = (int16_t)lrint(y * gain * LVInputAxisMax);
}

typedef struct {
    double deltaX, deltaY;
    double velX, velY;
    double lastEventAt;
    double sampledAt;
} MouseMotion;

static BOOL mouseStick(MouseMotion *motion, double now, double sensitivity, int16_t *rx, int16_t *ry) {
    const double interval = motion->sampledAt > 0.0 ? now - motion->sampledAt : 0.008;
    motion->sampledAt = now;
    const double dt = fmin(fmax(interval, 0.002), 0.033);

    const double rawX = motion->deltaX;
    const double rawY = motion->deltaY;
    motion->deltaX = 0.0;
    motion->deltaY = 0.0;

    // Immediately stop camera spin as soon as physical mouse motion pauses (> 18 ms).
    const BOOL movedNow = (rawX != 0.0 || rawY != 0.0);
    const BOOL activeMotion = movedNow || (motion->lastEventAt > 0.0 && (now - motion->lastEventAt) <= 0.018);
    if (!activeMotion) {
        motion->velX = 0.0;
        motion->velY = 0.0;
        return NO;
    }

    const double rawVx = rawX / dt;
    const double rawVy = rawY / dt;
    if ((rawVx > 0.0 && motion->velX < 0.0) || (rawVx < 0.0 && motion->velX > 0.0)) motion->velX = 0.0;
    if ((rawVy > 0.0 && motion->velY < 0.0) || (rawVy < 0.0 && motion->velY > 0.0)) motion->velY = 0.0;

    const double tau = movedNow ? 0.008 : 0.012;
    const double alpha = -expm1(-dt / tau);
    motion->velX += (rawVx - motion->velX) * alpha;
    motion->velY += (rawVy - motion->velY) * alpha;

    const double speedPx = hypot(motion->velX, motion->velY);
    if (speedPx < 15.0) {
        if (!movedNow) {
            motion->velX = 0.0;
            motion->velY = 0.0;
        }
        return NO;
    }

    const double sens = fmax(0.25, sensitivity);
    const double fullSpeed = 2400.0 / sens;
    const double norm = fmin(1.0, speedPx / fullSpeed);

    const double taper = fmin(1.0, speedPx / 120.0);
    const double deadzone = 0.09 * taper;
    const double stick = fmin(1.0, deadzone + (1.0 - deadzone) * pow(norm, 1.05));
    const double gain = stick * LVInputAxisMax / speedPx;

    *rx = (int16_t)lrint(motion->velX * gain);
    *ry = (int16_t)lrint(motion->velY * gain);
    return YES;
}

static LVPadState readGamepad(GCExtendedGamepad *pad, LVBindings *bindings) {
    LVPadState state = {.buttons = [bindings gamepadButtons:LVPressedGamepadButtons(pad)]};
    const double dz = bindings ? (MIN(MAX(bindings.gamepadDeadzonePercent, 5), 30) / 100.0) : 0.15;
    scaleStick(pad.leftThumbstick.xAxis.value, pad.leftThumbstick.yAxis.value, dz, &state.lx, &state.ly);
    scaleStick(pad.rightThumbstick.xAxis.value, pad.rightThumbstick.yAxis.value, dz, &state.rx, &state.ry);
    return state;
}

static int16_t motionAxis(double value, double scale) {
    if (!isfinite(value)) return 0;
    return (int16_t)lrint(fmin(32767.0, fmax(-32767.0, value * scale)));
}

typedef struct {
    double turns[3];
    double time;
} LVRotationState;

static BOOL controllerMotion(GCController *pad, BOOL enabled, LVRotationState *state, LVPadMotion *out) {
    GCMotion *motion = pad.motion;
    const BOOL active = enabled && motion && (motion.hasAttitude || motion.hasRotationRate);
    if (motion.sensorsRequireManualActivation && motion.sensorsActive != active) {
        motion.sensorsActive = active;
    }
    if (!active) {
        *state = (LVRotationState){0};
        return NO;
    }

    if (motion.hasAttitude) {
        GCQuaternion q = motion.attitude;
        const double length = sqrt(q.x*q.x + q.y*q.y + q.z*q.z + q.w*q.w);
        if (!isfinite(length) || length < 0.01) return NO;
        q.x /= length; q.y /= length; q.z /= length; q.w /= length;
        state->turns[0] = atan2(2.0 * (q.w*q.x + q.y*q.z), 1.0 - 2.0 * (q.x*q.x + q.y*q.y)) / (2.0 * M_PI);
        state->turns[1] = asin(fmin(1.0, fmax(-1.0, 2.0 * (q.w*q.y - q.z*q.x)))) / (2.0 * M_PI);
        state->turns[2] = atan2(2.0 * (q.w*q.z + q.x*q.y), 1.0 - 2.0 * (q.y*q.y + q.z*q.z)) / (2.0 * M_PI);
    } else {
        const double now = CACurrentMediaTime();
        const double elapsed = now - state->time;
        state->time = now;
        const GCRotationRate rate = motion.rotationRate;
        const double radiansPerSecond[] = {rate.x, rate.y, rate.z};
        if (elapsed > 0.0 && elapsed < 0.05) {
            for (unsigned i = 0; i < 3; ++i) {
                if (isfinite(radiansPerSecond[i])) {
                    state->turns[i] = remainder(state->turns[i] + radiansPerSecond[i] * elapsed / (2.0 * M_PI), 1.0);
                }
            }
        }
    }
    const GCAcceleration a = motion.acceleration;
    const double acceleration[] = {a.x, a.y, a.z};
    for (unsigned i = 0; i < 3; ++i) {
        out->angle[i] = motionAxis(state->turns[i], LVMotionAngleScale);
        out->acceleration[i] = motionAxis(acceleration[i], LVMotionAccelerationScale);
    }
    return YES;
}

@interface LVPadHaptics : NSObject
- (instancetype)initWithQueue:(dispatch_queue_t)queue;
- (void)play:(LVPadRumble)rumble onController:(GCController *)controller holdSeconds:(NSTimeInterval)holdSeconds;
- (void)stop;
@end

@implementation LVPadHaptics {
    __weak GCController *_controller;
    CHHapticEngine *_engine;
    id<CHHapticPatternPlayer> _player;
    NSTimeInterval _deadline;
    BOOL _watchdogArmed;
    BOOL _reportedFailure;
    dispatch_queue_t _queue;
}

- (instancetype)initWithQueue:(dispatch_queue_t)queue {
    if ((self = [super init])) _queue = queue;
    return self;
}

- (void)stop {
    [_player stopAtTime:CHHapticTimeImmediate error:nil];
    _player = nil;
    _deadline = 0;
}

- (void)armWatchdog {
    if (_watchdogArmed) return;
    _watchdogArmed = YES;
    const int64_t delay = (int64_t)(MAX(0.0, _deadline - CACurrentMediaTime()) * NSEC_PER_SEC);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay), _queue, ^{
        self->_watchdogArmed = NO;
        if (!self->_deadline) return;
        if (CACurrentMediaTime() >= self->_deadline) [self stop];
        else [self armWatchdog];
    });
}

- (void)play:(LVPadRumble)rumble onController:(GCController *)controller holdSeconds:(NSTimeInterval)holdSeconds {
    const float low = (float)rumble.low / 255.0f;
    const float high = (float)rumble.high / 255.0f;
    if (!controller.haptics || low + high == 0.0f) {
        [self stop];
        return;
    }
    if (_controller != controller) {
        [self stop];
        [_engine stopWithCompletionHandler:nil];
        _controller = controller;
        _engine = nil;
        _reportedFailure = NO;
    }
    NSError *error = nil;
    BOOL engineReady = NO;
    if (!_engine) {
        GCDeviceHaptics *haptics = controller.haptics;
        for (GCHapticsLocality locality in @[GCHapticsLocalityHandles, GCHapticsLocalityDefault,
                                           GCHapticsLocalityLeftHandle, GCHapticsLocalityRightHandle]) {
            if (![haptics.supportedLocalities containsObject:locality]) continue;
            CHHapticEngine *candidate = [haptics createEngineWithLocality:locality];
            if (!candidate) continue;
            if ([candidate startAndReturnError:&error]) {
                _engine = candidate;
                _engine.autoShutdownEnabled = YES;
                __weak LVPadHaptics *weakSelf = self;
                dispatch_queue_t queue = _queue;
                _engine.stoppedHandler = ^(CHHapticEngineStoppedReason reason) {
                    (void)reason;
                    dispatch_async(queue, ^{
                        LVPadHaptics *strong = weakSelf;
                        if (!strong || strong->_engine != candidate) return;
                        strong->_player = nil;
                        strong->_deadline = 0;
                    });
                };
                _engine.resetHandler = ^{
                    dispatch_async(queue, ^{
                        LVPadHaptics *strong = weakSelf;
                        if (!strong || strong->_engine != candidate) return;
                        strong->_player = nil;
                        strong->_engine = nil;
                        strong->_deadline = 0;
                    });
                };
                engineReady = YES;
                NSLog(@"LiteView rumble: %@ · %@", controller.vendorName, locality);
                break;
            }
        }
    } else {
        engineReady = [_engine startAndReturnError:&error];
    }
    if (_engine && engineReady && !_player) {
        // Basic CHHapticPatternPlayer works with macOS GCDeviceHaptics (advanced players fail with XPC 4097).
        CHHapticEventParameter *intensity = [[CHHapticEventParameter alloc]
            initWithParameterID:CHHapticEventParameterIDHapticIntensity value:1.0f];
        CHHapticEventParameter *sharpness = [[CHHapticEventParameter alloc]
            initWithParameterID:CHHapticEventParameterIDHapticSharpness value:0.5f];
        CHHapticEvent *event = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
            parameters:@[intensity, sharpness] relativeTime:0 duration:GCHapticDurationInfinite];
        CHHapticPattern *pattern = [[CHHapticPattern alloc] initWithEvents:@[event] parameters:@[] error:&error];
        if (pattern) _player = [_engine createPlayerWithPattern:pattern error:&error];
        if (![_player startAtTime:CHHapticTimeImmediate error:&error]) _player = nil;
    }
    CHHapticDynamicParameter *level = [[CHHapticDynamicParameter alloc]
        initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl value:fmaxf(low, high) relativeTime:0];
    CHHapticDynamicParameter *texture = [[CHHapticDynamicParameter alloc]
        initWithParameterID:CHHapticDynamicParameterIDHapticSharpnessControl value:high / (low + high) - 0.5f relativeTime:0];
    if (_player && [_player sendParameters:@[level, texture] atTime:CHHapticTimeImmediate error:&error]) {
        _deadline = CACurrentMediaTime() + holdSeconds;
        [self armWatchdog];
        _reportedFailure = NO;
    } else {
        [self stop];
        _engine = nil;
        if (!_reportedFailure) {
            NSLog(@"LiteView rumble failed: %@ · %@", controller.vendorName, error.localizedDescription ?: LVL(@"no actuator available", @"нет доступного актуатора"));
            _reportedFailure = YES;
        }
    }
}
@end

// Do not create a Switch controller just because a pad is paired to macOS.
// A press or stick deflection claims the slot until focus/ownership changes.
static BOOL wantsPad(LVPadState pad) {
    return pad.buttons || abs(pad.lx)>5500 || abs(pad.ly)>5500 ||
           abs(pad.rx)>5500 || abs(pad.ry)>5500;
}

@implementation LVInput {
    GCController *_pads[LVInputSlots];
    LVPadHaptics *_haptics[LVInputSlots];
    LVPadHaptics *_testHaptics;
    BOOL _rumbling[LVInputSlots], _claimed[LVInputSlots];
    dispatch_queue_t _hapticQueue[LVInputSlots];
    LVInputMotion _motionReport;
    LVRotationState _rotation[LVInputSlots];
    LVBindings *_bindings;
    BOOL _held[LVInputCodeCount];
    BOOL _mouseCaptured;
    os_unfair_lock _lock;
    LVInputReport _report;
    uint32_t _latchedButtons;
    MouseMotion _mouseMotion;
    double _mouseSensitivity;
    BOOL _invertMouseY;
    BOOL _includeMouse;
    double _homeUntil;
}

- (instancetype)init {
    if ((self = [super init])) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _report = lvInputNeutral();
        _motionReport = lvInputMotionNeutral();
        _motionEnabled = YES;
        _rumbleEnabled = YES;
        for (unsigned i = 0; i < LVInputSlots; ++i) _hapticQueue[i] = dispatch_queue_create("LiteView.Haptics", DISPATCH_QUEUE_SERIAL);
        _mouseSensitivity = 1.0;
        _invertMouseY = NO;
        _bindings = [LVBindings new];
    }
    return self;
}

- (LVInputReport)report {
    os_unfair_lock_lock(&_lock);
    LVInputReport report = _report;
    const double now = CACurrentMediaTime();
    if (_includeMouse) {
        LVPadState *pad = &report.pads[0];
        mouseStick(&_mouseMotion, now, _mouseSensitivity, &pad->rx, &pad->ry);
    }
    if (_latchedButtons) {
        report.active |= 1;
        report.pads[0].buttons |= _latchedButtons;
        _latchedButtons = 0;
    }
    if (now < _homeUntil) {
        report.active |= 1;
        report.pads[0].buttons |= LVButtonHome;
    }
    os_unfair_lock_unlock(&_lock);
    return report;
}

- (LVInputMotion)motionReport {
    os_unfair_lock_lock(&_lock);
    const LVInputMotion current = _motionReport;
    os_unfair_lock_unlock(&_lock);
    return current;
}

- (void)stopRumbleAtSlot:(unsigned)slot {
    if (!_rumbling[slot]) return;
    _rumbling[slot] = NO;
    LVPadHaptics *haptics = _haptics[slot];
    dispatch_async(_hapticQueue[slot], ^{ [haptics stop]; });
}

- (void)playRumble:(LVInputRumble)report {
    if (!self.rumbleEnabled || !self.isGamepadForwarding || !self.advancedInput) return;
    for (unsigned i = 0; i < LVInputSlots; ++i) {
        const LVPadRumble rumble = report.pads[i];
        GCController *controller = _pads[i];
        if (!controller.haptics || (!rumble.low && !rumble.high)) {
            [self stopRumbleAtSlot:i];
            continue;
        }
        _rumbling[i] = YES;
        [self vibrateController:controller atSlot:i sample:rumble];
    }
}

- (void)vibrateController:(GCController *)controller atSlot:(unsigned)slot sample:(LVPadRumble)sample {
    if (!_haptics[slot]) _haptics[slot] = [[LVPadHaptics alloc] initWithQueue:_hapticQueue[slot]];
    LVPadHaptics *haptics = _haptics[slot];
    const double received = CACurrentMediaTime();
    dispatch_async(_hapticQueue[slot], ^{
        if (CACurrentMediaTime() - received < 0.12) [haptics play:sample onController:controller holdSeconds:0.175];
    });
}

- (void)testRumble:(GCController *)controller {
    for (unsigned slot = 0; slot < LVInputSlots; ++slot) {
        if (_pads[slot] != controller) continue;
        [self vibrateController:controller atSlot:slot sample:(LVPadRumble){180, 90}];
        return;
    }
    // Local vibration is also testable without a Switch or an active USB stream.
    dispatch_queue_t queue = _hapticQueue[0];
    if (!_testHaptics) _testHaptics = [[LVPadHaptics alloc] initWithQueue:queue];
    LVPadHaptics *test = _testHaptics;
    dispatch_async(queue, ^{ [test play:(LVPadRumble){180, 90} onController:controller holdSeconds:0.25]; });
}

- (void)setBindings:(LVBindings *)bindings {
    _bindings = [bindings copy];
    _mouseSensitivity = MAX(0.25, _bindings.mouseSensitivityPercent / 100.0);
    os_unfair_lock_lock(&_lock);
    _invertMouseY = _bindings.invertMouseY;
    os_unfair_lock_unlock(&_lock);
    memset(_held, 0, sizeof(_held));
}

- (void)pulseHome {
    os_unfair_lock_lock(&_lock);
    _homeUntil = CACurrentMediaTime() + 0.15;
    os_unfair_lock_unlock(&_lock);
    if (self.onActivity) self.onActivity();
}

- (void)setMouseSensitivity:(double)sensitivity {
    os_unfair_lock_lock(&_lock);
    _mouseSensitivity = sensitivity;
    os_unfair_lock_unlock(&_lock);
}

- (void)setInvertMouseY:(BOOL)invert {
    os_unfair_lock_lock(&_lock);
    _invertMouseY = invert;
    os_unfair_lock_unlock(&_lock);
}

- (void)sampleForeground:(BOOL)foreground {
    LVInputReport report = lvInputNeutral();
    LVInputMotion motion = lvInputMotionNeutral();
    if (self.isGamepadForwarding) {
        NSArray<GCController *> *connected = GCController.controllers;
        for (unsigned i = 0; i < LVInputSlots; ++i)
            if (_pads[i] && ![connected containsObject:_pads[i]]) {
                [self stopRumbleAtSlot:i];
                _haptics[i] = nil;
                _rotation[i] = (LVRotationState){0};
                _pads[i].playerIndex = GCControllerPlayerIndexUnset;
                _pads[i] = nil;
                _claimed[i] = NO;
            }
        for (GCController *pad in connected) {
            if (!pad.extendedGamepad) continue;
            unsigned slot = LVInputSlots;
            unsigned i;
            for (i = 0; i < LVInputSlots && _pads[i] != pad; ++i)
                if (!_pads[i] && slot == LVInputSlots) slot = i;
            if (i == LVInputSlots && slot < LVInputSlots) {
                _pads[slot] = pad;
                pad.playerIndex = (GCControllerPlayerIndex)slot;
            }
        }
        for (unsigned i = 0; i < LVInputSlots; ++i) {
            if (!_pads[i]) continue;
            LVPadState current=foreground?readGamepad(_pads[i].extendedGamepad, _bindings):(LVPadState){0};
            _claimed[i]=foreground && (_claimed[i] || wantsPad(current));
            if (_claimed[i]) {
                report.active |= 1u << i;
                report.pads[i] = current;
                if (self.advancedInput && self.rumbleEnabled && _pads[i].haptics) motion.rumble_mask |= 1u << i;
            }
            if (controllerMotion(_pads[i], _claimed[i] && self.advancedInput && self.motionEnabled,
                                 &_rotation[i], &motion.pads[i])) {
                motion.motion_mask |= 1u << i;
            }
            if (!_claimed[i] || !self.advancedInput || !self.rumbleEnabled) [self stopRumbleAtSlot:i];
        }
    } else {
        for (unsigned i = 0; i < LVInputSlots; ++i) {
            controllerMotion(_pads[i], NO, &_rotation[i], &motion.pads[i]);
            [self stopRumbleAtSlot:i];
            _haptics[i] = nil;
            _pads[i].playerIndex = GCControllerPlayerIndexUnset;
            _pads[i] = nil;
            _claimed[i] = NO;
        }
    }
    if (foreground && _mouseCaptured) {
        report.active |= 1;
        LVPadState *pad = &report.pads[0];
        pad->buttons |= [_bindings activeButtonsForHeld:_held];
        const int x = ([_bindings inputHeldForControl:LVControlWalkRight held:_held] ? 1 : 0) -
                      ([_bindings inputHeldForControl:LVControlWalkLeft held:_held] ? 1 : 0);
        const int y = ([_bindings inputHeldForControl:LVControlWalkUp held:_held] ? 1 : 0) -
                      ([_bindings inputHeldForControl:LVControlWalkDown held:_held] ? 1 : 0);
        if (x || y) scaleStick(x, y, 0, &pad->lx, &pad->ly);
    }
    os_unfair_lock_lock(&_lock);
    BOOL changed = memcmp(&_report, &report, sizeof(report)) != 0 ||
                   _includeMouse != (foreground && _mouseCaptured);
    changed |= memcmp(&_motionReport, &motion, sizeof(motion)) != 0;
    _motionReport = motion;
    _report = report;
    _includeMouse = foreground && _mouseCaptured;
    if (!_includeMouse) _mouseMotion = (MouseMotion){0};
    if (!foreground) { _homeUntil = 0; _latchedButtons = 0; }
    os_unfair_lock_unlock(&_lock);
    if (changed && self.onActivity) self.onActivity();
}

- (BOOL)isMouseCaptured { return _mouseCaptured; }

- (BOOL)captureMouse {
    if (_mouseCaptured) return YES;
    if (CGAssociateMouseAndMouseCursorPosition(false) != kCGErrorSuccess) return NO;
    [NSCursor hide];
    _mouseCaptured = YES;
    return YES;
}

- (void)releaseMouse {
    BOOL captured = _mouseCaptured;
    _mouseCaptured = NO;
    memset(_held, 0, sizeof(_held));
    os_unfair_lock_lock(&_lock);
    // The timer stops polling when the last input source is released.
    // Publish a complete neutral snapshot before waking the USB thread.
    _includeMouse = NO;
    _latchedButtons = 0;
    _homeUntil = 0;
    _mouseMotion = (MouseMotion){0};
    _report = lvInputNeutral();
    _motionReport = lvInputMotionNeutral();
    os_unfair_lock_unlock(&_lock);
    if (self.onActivity) self.onActivity();
    if (captured) {
        CGAssociateMouseAndMouseCursorPosition(true);
        [NSCursor unhide];
    }
}

- (void)applyHeldInput:(NSInteger)code down:(BOOL)down {
    if (code < 0 || code >= LVInputCodeCount) return;
    const uint32_t before = [_bindings activeButtonsForHeld:_held];
    _held[code] = down;
    if (down) {
        const uint32_t added = [_bindings activeButtonsForHeld:_held] & ~before;
        if (added) {
            os_unfair_lock_lock(&_lock);
            _latchedButtons |= added;
            os_unfair_lock_unlock(&_lock);
        }
    }
    if (self.onActivity) self.onActivity();
}

- (BOOL)handleEvent:(NSEvent *)event {
    if (!_mouseCaptured) return NO;
    switch (event.type) {
        case NSEventTypeKeyDown:
        case NSEventTypeKeyUp: {
            const NSInteger code = LVBindingKeyCode(event.keyCode);
            if (code >= 0) [self applyHeldInput:code down:(event.type == NSEventTypeKeyDown)];
            return YES;
        }
        case NSEventTypeFlagsChanged: {
            const NSInteger code = LVBindingKeyCode(event.keyCode);
            const NSEventModifierFlags flag = LVBindingModifier(code);
            if (flag) [self applyHeldInput:code down:((event.modifierFlags & flag) != 0)];
            return NO;
        }
        case NSEventTypeLeftMouseDown:
        case NSEventTypeRightMouseDown:
        case NSEventTypeOtherMouseDown: {
            const NSInteger code = LVBindingMouseCode(event.buttonNumber);
            if (code >= 0) [self applyHeldInput:code down:YES];
            return YES;
        }
        case NSEventTypeLeftMouseUp:
        case NSEventTypeRightMouseUp:
        case NSEventTypeOtherMouseUp: {
            const NSInteger code = LVBindingMouseCode(event.buttonNumber);
            if (code >= 0) [self applyHeldInput:code down:NO];
            return YES;
        }
        case NSEventTypeScrollWheel: {
            if (fabs(event.scrollingDeltaY) >= 0.5) {
                const NSInteger wheelCode = (event.scrollingDeltaY > 0.0) ? LVInputWheelUp : LVInputWheelDown;
                const uint32_t buttons = [_bindings buttonsForSingleInput:wheelCode];
                if (buttons) {
                    os_unfair_lock_lock(&_lock);
                    _latchedButtons |= buttons;
                    os_unfair_lock_unlock(&_lock);
                    if (self.onActivity) self.onActivity();
                }
            }
            return YES;
        }
        case NSEventTypeMouseMoved:
        case NSEventTypeLeftMouseDragged:
        case NSEventTypeRightMouseDragged:
        case NSEventTypeOtherMouseDragged: {
            const double dx = event.deltaX;
            const double rawDy = event.deltaY;
            const double now = CACurrentMediaTime();
            os_unfair_lock_lock(&_lock);
            const double dy = _invertMouseY ? rawDy : -rawDy;
            _mouseMotion.deltaX += dx;
            _mouseMotion.deltaY += dy;
            _mouseMotion.lastEventAt = now;
            os_unfair_lock_unlock(&_lock);
            return YES;
        }
        default: return NO;
    }
}
@end
