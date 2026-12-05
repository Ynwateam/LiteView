#import "Stream.h"
#import "H264.h"
#import "AVCSoftware.h"
#import <libusb.h>
#import <QuartzCore/QuartzCore.h>
#import <os/lock.h>
#import <stdatomic.h>

@implementation LVParser {
    NSMutableData *_pending;
}
- (instancetype)init { if ((self=[super init])) _pending=[NSMutableData data]; return self; }
- (BOOL)atBoundary { return !_pending.length; }
- (BOOL)push:(NSData *)chunk packet:(LVPacket)receive {
    [_pending appendData:chunk];
    NSUInteger offset=0;
    while (_pending.length-offset>=20) {
        const uint8_t *p=(const uint8_t *)_pending.bytes+offset;
        uint32_t length; uint64_t pts;
        memcpy(&length,p+8,4); memcpy(&pts,p+12,8);
        length=CFSwapInt32LittleToHost(length); pts=CFSwapInt64LittleToHost(pts);
        if (memcmp(p,"LV01",4) || p[4]<1 || p[4]>5 || !length || length>8*1024*1024 ||
            (p[4]==3 && (length%4 || length>19200)) || (p[4]==4 && length>4096)) return NO;
        if (_pending.length-offset-20<length) break;
        receive(p[4],pts,[NSData dataWithBytes:p+20 length:length]);
        offset+=20+length;
    }
    if (offset) [_pending replaceBytesInRange:NSMakeRange(0,offset) withBytes:NULL length:0];
    return YES;
}
@end

@implementation LVDecoder {
    CMVideoFormatDescriptionRef _format;
    VTDecompressionSessionRef _session;
    NSData *_sets;
    LVH264State _continuity;
    BOOL _needsReset;
    BOOL _recovering;
    BOOL _vtHardware;
    LVSoftwareDecoder *_software;
}
- (instancetype)initPreferringSoftware:(BOOL)software {
    if ((self = [super init]) && software) _software = [LVSoftwareDecoder newIfAvailable];
    return self;
}
- (NSString *)decoderName {
    if (_software) return @"FFmpeg CPU";
    return _vtHardware ? @"VideoToolbox HW" : @"VideoToolbox SW";
}
- (void)closeSession {
    [_software reset];
    if (_session) { VTDecompressionSessionInvalidate(_session); CFRelease(_session); _session=NULL; }
}
- (void)clear {
    [self closeSession];
    if (_format) { CFRelease(_format); _format=NULL; } _sets=nil;
}
- (void)dealloc { [self clear]; }
- (BOOL)isRecovering { return _recovering; }
- (BOOL)configure:(NSData *)sets {
    if ((_session || _software.isReady) && [_sets isEqual:sets]) return YES;
    const uint8_t *p=sets.bytes,*parts[2]; size_t sizes[2], pos=0;
    for (int i=0;i<2;i++) {
        if (pos+2>sets.length) return NO;
        sizes[i]=((size_t)p[pos]<<8)|p[pos+1]; pos+=2;
        if (!sizes[i] || sizes[i]>sets.length-pos || (p[pos]&31)!=7+i) return NO;
        parts[i]=p+pos; pos+=sizes[i];
    }
    if (pos!=sets.length) return NO;
    [self clear];
    if (CMVideoFormatDescriptionCreateFromH264ParameterSets(NULL,2,parts,sizes,4,&_format)) return NO;
    CMVideoDimensions dim=CMVideoFormatDescriptionGetDimensions(_format);
    if (dim.width<1 || dim.height<1 || dim.width>1920 || dim.height>1080) { [self clear]; return NO; }
    LVH264Configure(&_continuity, parts[0], sizes[0]);
    _sets=[sets copy];
    _needsReset=NO;
    _recovering=NO;
    return [self startSession];
}
- (BOOL)startSession {
    if (_software) {
        if ([_software configure:_sets]) return YES;
        _software = nil;
    }
    NSDictionary *attrs=@{
        (id)kCVPixelBufferPixelFormatTypeKey:@[
            @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
            @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        ],
        (id)kCVPixelBufferIOSurfacePropertiesKey:@{},
        (id)kCVPixelBufferMetalCompatibilityKey:@YES
    };
    OSStatus status=VTDecompressionSessionCreate(NULL,_format,NULL,(__bridge CFDictionaryRef)attrs,NULL,&_session);
    if (status) {
        NSDictionary *software=@{(id)kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder:@NO};
        status=VTDecompressionSessionCreate(NULL,_format,(__bridge CFDictionaryRef)software,
            (__bridge CFDictionaryRef)attrs,NULL,&_session);
    }
    _vtHardware = NO;
    if (!status) {
        VTSessionSetProperty(_session,kVTDecompressionPropertyKey_RealTime,kCFBooleanTrue);
        CFBooleanRef usingHW = NULL;
        if (!VTSessionCopyProperty(_session, kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                                   kCFAllocatorDefault, &usingHW) && usingHW) {
            _vtHardware = CFBooleanGetValue(usingHW);
            CFRelease(usingHW);
        }
    }
    if (status) NSLog(@"VTDecompressionSessionCreate: %d", (int)status);
    return status==noErr;
}
- (BOOL)decode:(NSData *)avcc pts:(uint64_t)pts output:(void (^)(CVPixelBufferRef))output {
    if (!_format) {
        _recovering = YES;
        return YES;
    }
    LVH264Decision decision = LVH264Inspect(&_continuity, avcc.bytes, avcc.length);
    if (decision == LVH264Broken) {
        _recovering = YES; _needsReset = YES;
        return YES;
    }
    if (decision == LVH264Skip) return YES;
    if (_needsReset || (!_session && !_software.isReady)) {
        [self closeSession];
        if (![self startSession]) return NO;
        _needsReset = NO;
    }
    if (_software) {
        BOOL ok = [_software decode:avcc pts:pts output:output];
        [self finishPicture:ok];
        return YES;
    }
    CMBlockBufferRef block=NULL; CMSampleBufferRef sample=NULL;
    size_t size=avcc.length;
    OSStatus err=CMBlockBufferCreateWithMemoryBlock(NULL,NULL,size,NULL,NULL,0,size,0,&block);
    if (!err) err=CMBlockBufferReplaceDataBytes(avcc.bytes,block,0,size);
    CMSampleTimingInfo timing={kCMTimeInvalid,CMTimeMake(pts,1000000),kCMTimeInvalid};
    if (!err) err=CMSampleBufferCreateReady(NULL,block,_format,1,1,&timing,1,&size,&sample);
    if (!err && decision != LVH264Keyframe) {
        CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, true);
        if (attachments) {
            CFMutableDictionaryRef info = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
            CFDictionarySetValue(info, kCMSampleAttachmentKey_NotSync, kCFBooleanTrue);
        }
    }
    __block BOOL ok=NO;
    if (!err) err=VTDecompressionSessionDecodeFrameWithOutputHandler(_session,sample,0,NULL,
        ^(OSStatus status,VTDecodeInfoFlags flags,CVImageBufferRef image,CMTime time,CMTime duration){
            if (!status && image) { ok=YES; output(image); }
        });
    if (sample) CFRelease(sample);
    if (block) CFRelease(block);
    [self finishPicture:!err && ok];
    return YES;
}
- (void)finishPicture:(BOOL)ok {
    if (!ok) {
        NSLog(@"H.264 decode interrupted (%@); waiting for IDR", self.decoderName);
        _continuity.waiting = true;
        _continuity.haveRef = false;
        _recovering = YES;
        _needsReset = YES;
    } else {
        _recovering = NO;
    }
}
@end

// Match only the project's interface signature AND interface string. Never detach drivers.
static libusb_device_handle *openInterface(libusb_context *ctx,int *number,uint8_t *epIn,uint8_t *epOut,BOOL *home) {
    libusb_device **list=NULL;
    ssize_t count=libusb_get_device_list(ctx,&list);
    libusb_device_handle *found=NULL;
    for (ssize_t i=0;i<count && !found;i++) {
        struct libusb_device_descriptor devDesc;
        if (libusb_get_device_descriptor(list[i],&devDesc)) continue;
        struct libusb_config_descriptor *cfg=NULL;
        if (libusb_get_active_config_descriptor(list[i],&cfg)) continue;
        for (int j=0;j<cfg->bNumInterfaces && !found;j++) {
            const struct libusb_interface *iface=cfg->interface+j;
            for (int k=0;k<iface->num_altsetting && !found;k++) {
                const struct libusb_interface_descriptor *d=iface->altsetting+k;
                if (d->bAlternateSetting || d->bInterfaceClass!=0xff || d->bInterfaceSubClass!=0x4c ||
                    d->bInterfaceProtocol!=1) continue;
                uint8_t endpoint=0, inputEndpoint=0;
                for (int e=0;e<d->bNumEndpoints;e++) {
                    const struct libusb_endpoint_descriptor *b=d->endpoint+e;
                    if ((b->bmAttributes & LIBUSB_TRANSFER_TYPE_MASK) != LIBUSB_TRANSFER_TYPE_BULK) continue;
                    if (b->bEndpointAddress & LIBUSB_ENDPOINT_IN) endpoint=b->bEndpointAddress;
                    else inputEndpoint=b->bEndpointAddress;
                }
                libusb_device_handle *h=NULL;
                if (!endpoint || libusb_open(list[i],&h)) continue;
                BOOL matched=NO;
                if (d->iInterface) {
                    unsigned char name[64]={0};
                    int len=libusb_get_string_descriptor_ascii(h,d->iInterface,name,sizeof(name));
                    if (len==10 && !memcmp(name,"LiteView/1",10)) matched=YES;
                } else if (devDesc.idVendor==0x057e) {
                    // Horizon OS usb:ds zeros iInterface; match Nintendo Switch vendor + LiteView class/subclass/protocol.
                    matched=YES;
                }
                if (matched && !libusb_claim_interface(h,d->bInterfaceNumber)) {
                    found=h; *number=d->bInterfaceNumber; *epIn=endpoint; *epOut=inputEndpoint;
                    *home = inputEndpoint && devDesc.bcdDevice >= LVInputHomeRevision;
                } else libusb_close(h);
            }
        }
        libusb_free_config_descriptor(cfg);
    }
    if (list) libusb_free_device_list(list,1);
    return found;
}

static os_unfair_lock g_inputWakeLock = OS_UNFAIR_LOCK_INIT;
static dispatch_semaphore_t g_inputWake = nil;

void LVWakeUSBInput(void) {
    os_unfair_lock_lock(&g_inputWakeLock);
    dispatch_semaphore_t wake = g_inputWake;
    os_unfair_lock_unlock(&g_inputWakeLock);
    if (wake) dispatch_semaphore_signal(wake);
}

static BOOL matchUSBDescriptor(libusb_device *dev, struct libusb_device_descriptor *devDesc) {
    if (libusb_get_device_descriptor(dev, devDesc)) return NO;
    struct libusb_config_descriptor *cfg = NULL;
    if (libusb_get_active_config_descriptor(dev, &cfg)) return NO;
    BOOL match = NO;
    for (int j = 0; j < cfg->bNumInterfaces && !match; j++) {
        const struct libusb_interface *iface = cfg->interface + j;
        for (int k = 0; k < iface->num_altsetting && !match; k++) {
            const struct libusb_interface_descriptor *d = iface->altsetting + k;
            if (d->bAlternateSetting || d->bInterfaceClass != 0xff || d->bInterfaceSubClass != 0x4c ||
                d->bInterfaceProtocol != 1) continue;
            if (devDesc->idVendor == 0x057e || d->iInterface) match = YES;
        }
    }
    libusb_free_config_descriptor(cfg);
    return match;
}

BOOL LVUSBHasDevice(void) {
    libusb_context *ctx = NULL;
    if (libusb_init(&ctx)) return NO;
    libusb_device **list = NULL;
    ssize_t count = libusb_get_device_list(ctx, &list);
    BOOL found = NO;
    for (ssize_t i = 0; i < count && !found; i++) {
        struct libusb_device_descriptor devDesc;
        if (matchUSBDescriptor(list[i], &devDesc)) found = YES;
    }
    if (list) libusb_free_device_list(list, 1);
    libusb_exit(ctx);
    return found;
}

static void sendInput(libusb_device_handle *handle, uint8_t endpoint, atomic_bool *stop,
                      dispatch_semaphore_t wake, BOOL home, LVInputReport (^input)(void)) {
    LVInputReport lastSent = lvInputNeutral();
    CFTimeInterval nextHeartbeat = 0;
    do { @autoreleasepool {
        if (atomic_load(stop)) break;
        LVInputReport report = input();
        if (!home)
            for (unsigned i = 0; i < LVInputSlots; ++i) report.pads[i].buttons &= LVInputLegacyButtonMask;
        CFTimeInterval now = CACurrentMediaTime();
        BOOL changed = memcmp(&lastSent, &report, sizeof(report)) != 0;
        BOOL heartbeat = (report.active != 0) && (now >= nextHeartbeat);
        if (changed || heartbeat) {
            int sent = 0;
            int rc = libusb_bulk_transfer(handle, endpoint, (unsigned char *)&report, sizeof(report), &sent, 25);
            if (rc == LIBUSB_ERROR_NO_DEVICE) return;
            if (!rc && sent == sizeof(report)) {
                lastSent = report;
                nextHeartbeat = now + 0.25;
            }
        }
    }} while (!atomic_load(stop) &&
              (dispatch_semaphore_wait(wake, dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_MSEC)) == 0 ||
               !atomic_load(stop)));
    if (lastSent.active != 0) {
        LVInputReport neutral = lvInputNeutral();
        int sent;
        libusb_bulk_transfer(handle, endpoint, (unsigned char *)&neutral, sizeof(neutral), &sent, 25);
    }
}

NSString *LVReadUSB(LVActive active,LVPacket receive,void (^status)(NSString *, BOOL, BOOL),
                    LVInputReport (^input)(void)) {
    libusb_context *ctx=NULL; int rc=libusb_init(&ctx);
    if (rc) return [NSString stringWithUTF8String:libusb_error_name(rc)];
    int number=0; uint8_t ep=0, epOut=0;
    BOOL home=NO;
    libusb_device_handle *h=NULL;
    while (active() && !(h=openInterface(ctx,&number,&ep,&epOut,&home))) [NSThread sleepForTimeInterval:0.35];
    NSString *failure=nil;
    if (h) {
        int spd = libusb_get_device_speed(libusb_get_device(h));
        const char *spdName = (spd == LIBUSB_SPEED_SUPER || spd == LIBUSB_SPEED_SUPER_PLUS) ? "USB 3.0"
                            : (spd == LIBUSB_SPEED_HIGH) ? "USB 2.0" : "USB";
        NSString *msg = epOut
            ? [NSString stringWithFormat:@"%s подключён · видео и управление", spdName]
            : [NSString stringWithFormat:@"%s подключён · ожидание кадров", spdName];
        status(msg, epOut != 0, home);
        dispatch_group_t inputGroup = nil;
        dispatch_semaphore_t inputWake = nil;
        __block atomic_bool inputStop = false;
        if (epOut && input) {
            inputGroup = dispatch_group_create();
            inputWake = dispatch_semaphore_create(0);
            os_unfair_lock_lock(&g_inputWakeLock);
            g_inputWake = inputWake;
            os_unfair_lock_unlock(&g_inputWakeLock);
            dispatch_group_async(inputGroup, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
                sendInput(h, epOut, &inputStop, inputWake, home, input);
            });
        }
        LVParser *parser=[LVParser new]; unsigned char bytes[65536];
        while (active()) { @autoreleasepool {
            int received=0;
            rc=libusb_bulk_transfer(h,ep,bytes,sizeof(bytes),&received,100);
            if (received && ![parser push:[NSData dataWithBytes:bytes length:received] packet:receive]) {
                failure=@"Ошибка формата потока LV01"; break;
            }
            if (rc && rc!=LIBUSB_ERROR_TIMEOUT) {
                failure=[NSString stringWithFormat:@"USB · %s",libusb_error_name(rc)]; break;
            }
        }}
        if (inputGroup) {
            atomic_store(&inputStop, true);
            dispatch_semaphore_signal(inputWake);
            dispatch_group_wait(inputGroup, DISPATCH_TIME_FOREVER);
            os_unfair_lock_lock(&g_inputWakeLock);
            if (g_inputWake == inputWake) g_inputWake = nil;
            os_unfair_lock_unlock(&g_inputWakeLock);
        }
        libusb_release_interface(h,number); libusb_close(h);
    }
    libusb_exit(ctx); return failure;
}
