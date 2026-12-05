#import "Input.h"
#import <Carbon/Carbon.h>
#import <GameController/GameController.h>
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

    // Gentle deadzone lift without runaway post-flick momentum.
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
    scaleStick(pad.leftThumbstick.xAxis.value, pad.leftThumbstick.yAxis.value, 0.12, &state.lx, &state.ly);
    scaleStick(pad.rightThumbstick.xAxis.value, pad.rightThumbstick.yAxis.value, 0.12, &state.rx, &state.ry);
    return state;
}

@implementation LVInput {
    GCController *_pads[LVInputSlots];
    LVBindings *_bindings;
    BOOL _held[LVKeyCount];
    BOOL _mouseCaptured;
    BOOL _leftMouse, _rightMouse, _middleMouse;
    os_unfair_lock _lock;
    LVInputReport _report;
    uint32_t _latchedButtons;
    MouseMotion _mouseMotion;
    double _mouseSensitivity;
    BOOL _includeMouse;
    double _homeUntil;
}

- (instancetype)init {
    if ((self = [super init])) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _report = lvInputNeutral();
        _mouseSensitivity = 1.0;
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

- (void)setBindings:(LVBindings *)bindings {
    _bindings = [bindings copy];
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

- (void)sampleForeground:(BOOL)foreground {
    LVInputReport report = lvInputNeutral();
    if (self.isGamepadForwarding) {
        NSArray<GCController *> *connected = GCController.controllers;
        for (unsigned i = 0; i < LVInputSlots; ++i)
            if (_pads[i] && ![connected containsObject:_pads[i]]) _pads[i] = nil;
        for (GCController *pad in connected) {
            if (!pad.extendedGamepad) continue;
            unsigned slot = LVInputSlots;
            unsigned i;
            for (i = 0; i < LVInputSlots && _pads[i] != pad; ++i)
                if (!_pads[i] && slot == LVInputSlots) slot = i;
            if (i == LVInputSlots && slot < LVInputSlots) _pads[slot] = pad;
        }
        for (unsigned i = 0; i < LVInputSlots; ++i) {
            if (!_pads[i]) continue;
            report.active |= 1u << i;
            if (foreground) report.pads[i] = readGamepad(_pads[i].extendedGamepad, _bindings);
        }
    } else {
        for (unsigned i = 0; i < LVInputSlots; ++i) _pads[i] = nil;
    }
    if (foreground && _mouseCaptured) {
        report.active |= 1;
        LVPadState *pad = &report.pads[0];
        pad->buttons |= [_bindings keyboardButtons:_held] |
                        (_leftMouse ? LVButtonZR : 0) |
                        (_rightMouse ? LVButtonZL : 0) |
                        (_middleMouse ? LVButtonRStick : 0);
        const int x = [_bindings keyHeldForControl:LVControlWalkRight keys:_held] -
                      [_bindings keyHeldForControl:LVControlWalkLeft keys:_held];
        const int y = [_bindings keyHeldForControl:LVControlWalkUp keys:_held] -
                      [_bindings keyHeldForControl:LVControlWalkDown keys:_held];
        if (x || y) scaleStick(x, y, 0, &pad->lx, &pad->ly);
    }
    os_unfair_lock_lock(&_lock);
    BOOL changed = memcmp(&_report, &report, sizeof(report)) != 0 ||
                   _includeMouse != (foreground && _mouseCaptured);
    _report = report;
    _includeMouse = foreground && _mouseCaptured;
    if (!_includeMouse) _mouseMotion = (MouseMotion){0};
    if (!foreground) _homeUntil = 0;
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
    if (!_mouseCaptured) return;
    _mouseCaptured = NO;
    CGAssociateMouseAndMouseCursorPosition(true);
    [NSCursor unhide];
    memset(_held, 0, sizeof(_held));
    _leftMouse = _rightMouse = _middleMouse = NO;
    os_unfair_lock_lock(&_lock);
    _includeMouse = NO;
    _latchedButtons = 0;
    _mouseMotion = (MouseMotion){0};
    os_unfair_lock_unlock(&_lock);
}

- (BOOL)handleEvent:(NSEvent *)event {
    if (!_mouseCaptured) return NO;
    switch (event.type) {
        case NSEventTypeKeyDown:
        case NSEventTypeKeyUp: {
            const NSInteger code = LVBindingKeyCode(event.keyCode);
            if (code >= 0) {
                const uint32_t before = [_bindings keyboardButtons:_held];
                const BOOL down = (event.type == NSEventTypeKeyDown);
                _held[code] = down;
                if (down) {
                    const uint32_t added = [_bindings keyboardButtons:_held] & ~before;
                    if (added) {
                        os_unfair_lock_lock(&_lock);
                        _latchedButtons |= added;
                        os_unfair_lock_unlock(&_lock);
                    }
                }
                if (self.onActivity) self.onActivity();
            }
            return YES;
        }
        case NSEventTypeFlagsChanged: {
            const NSInteger code = LVBindingKeyCode(event.keyCode);
            const NSEventModifierFlags flag = LVBindingModifier(code);
            if (flag) {
                const uint32_t before = [_bindings keyboardButtons:_held];
                const BOOL down = (event.modifierFlags & flag) != 0;
                _held[code] = down;
                if (down) {
                    const uint32_t added = [_bindings keyboardButtons:_held] & ~before;
                    if (added) {
                        os_unfair_lock_lock(&_lock);
                        _latchedButtons |= added;
                        os_unfair_lock_unlock(&_lock);
                    }
                }
                if (self.onActivity) self.onActivity();
            }
            return NO;
        }
        case NSEventTypeLeftMouseDown:
            _leftMouse = YES;
            os_unfair_lock_lock(&_lock); _latchedButtons |= LVButtonZR; os_unfair_lock_unlock(&_lock);
            if (self.onActivity) self.onActivity();
            return YES;
        case NSEventTypeLeftMouseUp: _leftMouse = NO; if (self.onActivity) self.onActivity(); return YES;
        case NSEventTypeRightMouseDown:
            _rightMouse = YES;
            os_unfair_lock_lock(&_lock); _latchedButtons |= LVButtonZL; os_unfair_lock_unlock(&_lock);
            if (self.onActivity) self.onActivity();
            return YES;
        case NSEventTypeRightMouseUp: _rightMouse = NO; if (self.onActivity) self.onActivity(); return YES;
        case NSEventTypeOtherMouseDown:
            if (event.buttonNumber == 2) {
                _middleMouse = YES;
                os_unfair_lock_lock(&_lock); _latchedButtons |= LVButtonRStick; os_unfair_lock_unlock(&_lock);
                if (self.onActivity) self.onActivity();
            }
            return YES;
        case NSEventTypeOtherMouseUp: if (event.buttonNumber == 2) { _middleMouse = NO; if (self.onActivity) self.onActivity(); } return YES;
        case NSEventTypeMouseMoved:
        case NSEventTypeLeftMouseDragged:
        case NSEventTypeRightMouseDragged:
        case NSEventTypeOtherMouseDragged: {
            const double dx = event.deltaX;
            const double dy = -event.deltaY;
            const double now = CACurrentMediaTime();
            os_unfair_lock_lock(&_lock);
            _mouseMotion.deltaX += dx;
            _mouseMotion.deltaY += dy;
            _mouseMotion.lastEventAt = now;
            os_unfair_lock_unlock(&_lock);
            if (self.onActivity) self.onActivity();
            return YES;
        }
        default: return NO;
    }
}
@end
