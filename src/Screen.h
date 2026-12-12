#import <Cocoa/Cocoa.h>
#import <CoreVideo/CoreVideo.h>

typedef NS_ENUM(NSInteger, LVUpscaleMode) {
    LVUpscaleModeNative = 0,
    LVUpscaleModeUltraM4 = 1,
};

@interface LVScreen : NSView
@property(atomic) NSInteger mode; // 0..1 (LVUpscaleMode)
@property(atomic) BOOL oledColors;
@property(atomic) BOOL smaaEnabled;
@property(atomic) BOOL frameGenEnabled;
@property(atomic) BOOL lowLatency, videoSR, cameraMotion, protectForeground, protectSight, temporalSR, occluded;
@property(atomic) double refreshHz;
@property(atomic) double gpuSeconds;
@property(atomic) NSUInteger generation;
@property(atomic) double currentFps;
@property(atomic,copy) NSString *resolutionSummary;
@property(atomic,copy) NSString *details;
@property(atomic,copy) NSString *displayInfo;

+ (NSArray<NSString *> *)modeNames;
+ (NSString *)modeTitle:(NSInteger)mode;
+ (NSString *)modeSubtitle:(NSInteger)mode oled:(BOOL)oled smaa:(BOOL)smaa;
+ (NSString *)modeSubtitle:(NSInteger)mode oled:(BOOL)oled smaa:(BOOL)smaa frameGen:(BOOL)frameGen;

- (void)submit:(CVPixelBufferRef)buffer pts:(uint64_t)pts sequence:(uint64_t)seq arrival:(double)arrival generation:(NSUInteger)gen;
- (NSDictionary *)metricsSnapshot;
@end
