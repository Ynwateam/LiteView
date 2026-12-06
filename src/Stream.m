#import "Stream.h"
#import "L10n.h"
#import "H264.h"
#import "AVCSoftware.h"
#import <libusb.h>
#import <QuartzCore/QuartzCore.h>
#import <os/lock.h>
#import <stdatomic.h>

@implementation LVParser {
    NSMutableData *_pending;
}
- (instancetype)init {
    if ((self = [super init])) _pending = [NSMutableData dataWithCapacity:512 * 1024];
    return self;
}
- (BOOL)atBoundary { return !_pending.length; }
- (BOOL)push:(NSData *)chunk packet:(LVPacket)receive {
    return [self pushBytes:(const uint8_t *)chunk.bytes length:chunk.length packet:receive];
}
- (BOOL)pushBytes:(const uint8_t *)bytes length:(NSUInteger)len packet:(LVPacket)receive {
    if (!len || !bytes) return YES;
    const uint8_t *src = bytes;
    NSUInteger total = len;
    BOOL usingPending = (_pending.length > 0);
    if (usingPending) {
        [_pending appendBytes:bytes length:len];
        src = (const uint8_t *)_pending.bytes;
        total = _pending.length;
    }
    NSUInteger offset = 0;
    while (total - offset >= 20) {
        const uint8_t *p = src + offset;
        uint32_t length; uint64_t pts;
        memcpy(&length, p + 8, 4); memcpy(&pts, p + 12, 8);
        length = CFSwapInt32LittleToHost(length); pts = CFSwapInt64LittleToHost(pts);
        if (memcmp(p, "LV01", 4) || p[4] < 1 || p[4] > 5 || !length || length > 8 * 1024 * 1024 ||
            (p[4] == 3 && (length % 4 || length > 19200)) || (p[4] == 4 && length > 4096)) return NO;
        if (total - offset - 20 < length) break;
        receive(p[4], pts, [NSData dataWithBytes:p + 20 length:length]);
        offset += 20 + length;
    }
    if (usingPending) {
        if (offset == total) {
            [_pending setLength:0];
        } else if (offset > 0) {
            memmove(_pending.mutableBytes, src + offset, total - offset);
            [_pending setLength:total - offset];
        }
    } else if (offset < total) {
        [_pending appendBytes:src + offset length:total - offset];
    }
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
static void lvReleaseNSDataBlock(void *refCon, void *doomedMemoryBlock, size_t sizeInBytes) {
    (void)doomedMemoryBlock; (void)sizeInBytes;
    if (refCon) CFRelease(refCon);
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
    void *retained = (__bridge_retained void *)avcc;
    CMBlockBufferCustomBlockSource src = {0, NULL, lvReleaseNSDataBlock, retained};
    OSStatus err=CMBlockBufferCreateWithMemoryBlock(NULL,(void *)avcc.bytes,size,NULL,&src,0,size,0,&block);
    if (err && retained && !block) CFRelease(retained);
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
static libusb_device_handle *openInterface(libusb_context *ctx,int *number,uint8_t *epIn,uint8_t *epOut,BOOL *home,BOOL *motion) {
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
                    *motion = inputEndpoint && devDesc.bcdDevice >= LVInputMotionRevision;
                } else libusb_close(h);
            }
        }
        libusb_free_config_descriptor(cfg);
    }
    if (list) libusb_free_device_list(list,1);
    return found;
}

static os_unfair_lock g_inputWakeLock = OS_UNFAIR_LOCK_INIT;
static libusb_context *g_inputContext;
static bool g_inputWoken;

void LVWakeUSBInput(void) {
    os_unfair_lock_lock(&g_inputWakeLock);
    if (g_inputContext && !g_inputWoken) {
        g_inputWoken = true;
        libusb_interrupt_event_handler(g_inputContext);
    }
    os_unfair_lock_unlock(&g_inputWakeLock);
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

// Receive callbacks and input completions run on the same USB event thread.
// A single transfer keeps the OUT endpoint ordered and bounds pending input.
typedef struct {
    struct libusb_transfer *transfer;
    LVInputReport buttons, sentButtons;
    LVInputMotion motion, sentMotion;
    uint8_t bytes[sizeof(LVInputReport)];
    bool inFlight, sendingMotion, buttonsPending, motionPending;
    CFTimeInterval nextPoll, nextMotion, buttonsHeartbeat, motionHeartbeat;
} LVUSBInput;

static void LIBUSB_CALL onUSBInput(struct libusb_transfer *t) {
    LVUSBInput *out = t->user_data;
    out->inFlight = false;
    if (t->status != LIBUSB_TRANSFER_COMPLETED || t->actual_length != sizeof(out->bytes)) return;
    const CFTimeInterval refresh = CACurrentMediaTime() + 0.25;
    if (out->sendingMotion) {
        memcpy(&out->sentMotion, out->bytes, sizeof(out->sentMotion));
        out->motionHeartbeat = refresh;
    } else {
        memcpy(&out->sentButtons, out->bytes, sizeof(out->sentButtons));
        out->buttonsHeartbeat = refresh;
    }
}

static void submitInput(LVUSBInput *out) {
    if (out->inFlight) return;
    if (out->buttonsPending) {
        out->buttonsPending = false;
        out->sendingMotion = false;
        memcpy(out->bytes, &out->buttons, sizeof(out->bytes));
    } else if (out->motionPending) {
        out->motionPending = false;
        out->sendingMotion = true;
        memcpy(out->bytes, &out->motion, sizeof(out->bytes));
    } else return;
    out->inFlight = libusb_submit_transfer(out->transfer) == 0;
}

static void pumpInput(LVUSBInput *out, BOOL home, LVInputReport (^input)(void), LVInputMotion (^motion)(void)) {
    if (out->inFlight) return;
    const CFTimeInterval now = CACurrentMediaTime();
    if (!out->buttonsPending && !out->motionPending && now >= out->nextPoll) {
        out->nextPoll = now + 0.008;
        os_unfair_lock_lock(&g_inputWakeLock);
        g_inputWoken = false;
        os_unfair_lock_unlock(&g_inputWakeLock);
        out->buttons = input();
        if (!home) {
            for (unsigned i = 0; i < LVInputSlots; ++i) out->buttons.pads[i].buttons &= LVInputLegacyButtonMask;
        }
        out->buttonsPending = memcmp(&out->sentButtons, &out->buttons, sizeof(out->buttons)) ||
                              (out->buttons.active && now >= out->buttonsHeartbeat);
        if (motion) {
            out->motion = motion();
            const bool flagsChanged = out->sentMotion.motion_mask != out->motion.motion_mask ||
                                      out->sentMotion.rumble_mask != out->motion.rumble_mask;
            if (flagsChanged || now >= out->nextMotion) {
                out->nextMotion = now + 0.015;
                out->motionPending = memcmp(&out->sentMotion, &out->motion, sizeof(out->motion)) ||
                    ((out->motion.motion_mask || out->motion.rumble_mask) && now >= out->motionHeartbeat);
            }
        }
    }
    submitInput(out);
}

enum { LVUSBTransferCount = 4, LVUSBTransferBytes = 256 * 1024 };

typedef struct {
    LVParser *parser;
    __unsafe_unretained LVPacket receive;
    BOOL formatError;
    BOOL stopping;
    int inFlight;
    NSString *errorText;
} LVUSBRxCtx;

static enum libusb_error mapTransferError(enum libusb_transfer_status st) {
    switch (st) {
        case LIBUSB_TRANSFER_NO_DEVICE: return LIBUSB_ERROR_NO_DEVICE;
        case LIBUSB_TRANSFER_STALL: return LIBUSB_ERROR_PIPE;
        case LIBUSB_TRANSFER_OVERFLOW: return LIBUSB_ERROR_OVERFLOW;
        default: return LIBUSB_ERROR_IO;
    }
}

static void LIBUSB_CALL onUSBRxTransfer(struct libusb_transfer *t) {
    LVUSBRxCtx *rx = (LVUSBRxCtx *)t->user_data;
    rx->inFlight--;
    @autoreleasepool {
        if (!rx->stopping) {
            if (t->actual_length > 0 &&
                (t->status == LIBUSB_TRANSFER_COMPLETED || t->status == LIBUSB_TRANSFER_TIMED_OUT)) {
                if (![rx->parser pushBytes:t->buffer length:(NSUInteger)t->actual_length packet:rx->receive]) {
                    rx->formatError = YES;
                    rx->stopping = YES;
                }
            }
            if (!rx->stopping && t->status != LIBUSB_TRANSFER_COMPLETED &&
                t->status != LIBUSB_TRANSFER_TIMED_OUT && t->status != LIBUSB_TRANSFER_CANCELLED) {
                rx->errorText = [NSString stringWithFormat:@"USB · %s", libusb_error_name(mapTransferError(t->status))];
                rx->stopping = YES;
            }
            if (!rx->stopping) {
                int sub = libusb_submit_transfer(t);
                if (sub == 0) {
                    rx->inFlight++;
                } else {
                    rx->errorText = [NSString stringWithFormat:@"USB · %s", libusb_error_name(sub)];
                    rx->stopping = YES;
                }
            }
        }
    }
}

NSString *LVReadUSB(LVActive active,LVPacket receive,void (^status)(NSString *, BOOL, BOOL, BOOL),
                    LVInputReport (^input)(void), LVInputMotion (^motion)(void)) {
    libusb_context *ctx=NULL; int rc=libusb_init(&ctx);
    if (rc) return [NSString stringWithUTF8String:libusb_error_name(rc)];
    int number=0; uint8_t ep=0, epOut=0;
    BOOL home=NO, advanced=NO;
    libusb_device_handle *h=NULL;
    while (active() && !(h=openInterface(ctx,&number,&ep,&epOut,&home,&advanced))) [NSThread sleepForTimeInterval:0.35];
    NSString *failure=nil;
    if (h) {
        int spd = libusb_get_device_speed(libusb_get_device(h));
        const char *spdName = (spd == LIBUSB_SPEED_SUPER || spd == LIBUSB_SPEED_SUPER_PLUS) ? "USB 3.0"
                            : (spd == LIBUSB_SPEED_HIGH) ? "USB 2.0" : "USB";
        NSString *msg = epOut
            ? [NSString stringWithFormat:LVL(@"%s connected · video & input", @"%s подключён · видео и управление"), spdName]
            : [NSString stringWithFormat:LVL(@"%s connected · waiting for frames", @"%s подключён · ожидание кадров"), spdName];
        LVUSBInput out = {.sentButtons = lvInputNeutral(), .sentMotion = lvInputMotionNeutral()};
        if (epOut && input) out.transfer = libusb_alloc_transfer(0);
        if (out.transfer) {
            libusb_fill_bulk_transfer(out.transfer, h, epOut, out.bytes, sizeof(out.bytes), onUSBInput, &out, 25);
            os_unfair_lock_lock(&g_inputWakeLock);
            g_inputWoken = false;
            g_inputContext = ctx;
            os_unfair_lock_unlock(&g_inputWakeLock);
        }
        status(msg, out.transfer != NULL, home && out.transfer, advanced && out.transfer);

        LVUSBRxCtx rxCtx = {
            .parser = [LVParser new],
            .receive = receive,
            .formatError = NO,
            .stopping = NO,
            .inFlight = 0,
            .errorText = nil,
        };
        struct libusb_transfer *xfers[LVUSBTransferCount] = {0};
        uint8_t *bufs[LVUSBTransferCount] = {0};
        for (int i = 0; i < LVUSBTransferCount; i++) {
            bufs[i] = malloc(LVUSBTransferBytes);
            xfers[i] = libusb_alloc_transfer(0);
            if (!bufs[i] || !xfers[i]) { rxCtx.stopping = YES; break; }
            libusb_fill_bulk_transfer(xfers[i], h, ep, bufs[i], LVUSBTransferBytes, onUSBRxTransfer, &rxCtx, 100);
            int sub = libusb_submit_transfer(xfers[i]);
            if (sub == 0) {
                rxCtx.inFlight++;
            } else {
                rxCtx.errorText = [NSString stringWithFormat:@"USB · %s", libusb_error_name(sub)];
                rxCtx.stopping = YES;
                break;
            }
        }
        while (active() && !rxCtx.stopping && rxCtx.inFlight > 0) {
            if (out.transfer) pumpInput(&out, home, input, advanced ? motion : nil);
            struct timeval tv = {0, out.transfer ? 8000 : 20000};
            int eh = libusb_handle_events_timeout_completed(ctx, &tv, NULL);
            if (eh && eh != LIBUSB_ERROR_INTERRUPTED) {
                rxCtx.errorText = [NSString stringWithFormat:@"USB · %s", libusb_error_name(eh)];
                break;
            }
        }
        os_unfair_lock_lock(&g_inputWakeLock);
        if (g_inputContext == ctx) g_inputContext = NULL;
        os_unfair_lock_unlock(&g_inputWakeLock);
        rxCtx.stopping = YES;
        for (int i = 0; i < LVUSBTransferCount; i++) {
            if (xfers[i]) libusb_cancel_transfer(xfers[i]);
        }
        // If the device is still connected, release any buttons before closing.
        if (out.transfer && (out.sentButtons.active || out.inFlight)) {
            const CFTimeInterval deadline = CACurrentMediaTime() + 0.05;
            while (out.inFlight && CACurrentMediaTime() < deadline) {
                struct timeval tv = {0, 4000};
                libusb_handle_events_timeout_completed(ctx, &tv, NULL);
            }
            if (!out.inFlight && out.sentButtons.active) {
                out.buttons = lvInputNeutral();
                out.buttonsPending = true;
                submitInput(&out);
                while (out.inFlight && CACurrentMediaTime() < deadline) {
                    struct timeval tv = {0, 4000};
                    libusb_handle_events_timeout_completed(ctx, &tv, NULL);
                }
            }
            if (out.inFlight) libusb_cancel_transfer(out.transfer);
        }
        // libusb may deliver a cancellation callback after the transfer timeout.
        // These transfers still reference this stack until every callback arrives.
        while (rxCtx.inFlight || out.inFlight) {
            struct timeval tv = {0, 20000};
            libusb_handle_events_timeout_completed(ctx, &tv, NULL);
        }
        for (int i = 0; i < LVUSBTransferCount; i++) {
            if (xfers[i]) libusb_free_transfer(xfers[i]);
            free(bufs[i]);
        }
        if (out.transfer) libusb_free_transfer(out.transfer);
        if (rxCtx.formatError) failure = LVL(@"LV01 stream format error", @"Ошибка формата потока LV01");
        else if (rxCtx.errorText) failure = rxCtx.errorText;

        libusb_release_interface(h,number); libusb_close(h);
    }
    libusb_exit(ctx); return failure;
}
