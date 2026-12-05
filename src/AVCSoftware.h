#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

@interface LVSoftwareDecoder : NSObject
+ (instancetype)newIfAvailable;
@property(nonatomic, readonly, getter=isReady) BOOL ready;
- (void)reset;
- (BOOL)configure:(NSData *)sets;
- (BOOL)decode:(NSData *)avcc pts:(uint64_t)pts output:(void (^)(CVPixelBufferRef))output;
@end
