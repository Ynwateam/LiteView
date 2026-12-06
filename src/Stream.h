#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#include "../shared/InputReport.h"
typedef void (^LVPacket)(uint8_t kind, uint64_t pts, NSData *bytes);
typedef BOOL (^LVActive)(void);
@interface LVParser : NSObject
- (BOOL)push:(NSData *)chunk packet:(LVPacket)receive;
- (BOOL)pushBytes:(const uint8_t *)bytes length:(NSUInteger)length packet:(LVPacket)receive;
@property(nonatomic,readonly) BOOL atBoundary;
@end
@interface LVDecoder : NSObject
- (instancetype)initPreferringSoftware:(BOOL)software;
@property(nonatomic, readonly) NSString *decoderName;
@property(nonatomic, readonly, getter=isRecovering) BOOL recovering;
- (BOOL)configure:(NSData *)sets;
- (BOOL)decode:(NSData *)avcc pts:(uint64_t)pts output:(void (^)(CVPixelBufferRef))output;
@end
NSString *LVReadUSB(LVActive active,LVPacket receive,void (^status)(NSString *, BOOL inputAvailable, BOOL homeAvailable, BOOL advancedInput),
                    LVInputReport (^input)(void), LVInputMotion (^motion)(void));
BOOL LVUSBHasDevice(void);
void LVWakeUSBInput(void);
