#import <Cocoa/Cocoa.h>
#import "Bindings.h"
#include "../shared/InputReport.h"

@class GCController;

@interface LVInput : NSObject
@property(nonatomic, readonly, getter=isMouseCaptured) BOOL mouseCaptured;
@property(nonatomic, getter=isGamepadForwarding) BOOL gamepadForwarding;
@property(nonatomic, copy) void (^onActivity)(void);
@property(nonatomic) BOOL advancedInput;
@property(nonatomic) BOOL motionEnabled;
@property(nonatomic) BOOL rumbleEnabled;

// Events and pad sampling run on the main thread. The USB sender consumes motion in report.
- (void)sampleForeground:(BOOL)foreground;
- (LVInputReport)report;
- (LVInputMotion)motionReport;
- (void)playRumble:(LVInputRumble)report;
- (void)testRumble:(GCController *)controller;
- (void)setBindings:(LVBindings *)bindings;
- (void)setMouseSensitivity:(double)sensitivity;
- (void)setInvertMouseY:(BOOL)invert;
- (void)pulseHome;
- (BOOL)captureMouse;
- (void)releaseMouse;
- (BOOL)handleEvent:(NSEvent *)event;
@end
