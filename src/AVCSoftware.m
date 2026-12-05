#import "AVCSoftware.h"
#import <libavcodec/avcodec.h>
#import <libavutil/mem.h>
#include <arm_neon.h>
#include <dlfcn.h>

typedef struct {
    __typeof__(&avcodec_find_decoder) findDecoder;
    __typeof__(&avcodec_alloc_context3) allocContext;
    __typeof__(&avcodec_open2) openCodec;
    __typeof__(&avcodec_free_context) freeContext;
    __typeof__(&avcodec_send_packet) sendPacket;
    __typeof__(&avcodec_receive_frame) receiveFrame;
    __typeof__(&av_packet_alloc) allocPacket;
    __typeof__(&av_packet_free) freePacket;
    __typeof__(&av_new_packet) newPacket;
    __typeof__(&av_packet_unref) unrefPacket;
    __typeof__(&av_frame_alloc) allocFrame;
    __typeof__(&av_frame_free) freeFrame;
    __typeof__(&av_frame_unref) unrefFrame;
    __typeof__(&av_mallocz) allocZeroed;
} LVFFmpeg;

static BOOL loadFFmpeg(LVFFmpeg *api) {
    static dispatch_once_t once;
    static BOOL available;
    static LVFFmpeg functions;
    dispatch_once(&once, ^{
        // Resolve only the installed ABI used by our build. Apple decode stays
        // available on Macs without the matching Homebrew library.
        NSString *library = [NSString stringWithFormat:
            @"/opt/homebrew/opt/ffmpeg/lib/libavcodec.%d.dylib", LIBAVCODEC_VERSION_MAJOR];
        void *handle = dlopen(library.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
        if (!handle) return;
#define LV_LOAD(member, symbol) \
        functions.member = (__typeof__(functions.member))dlsym(handle, #symbol); \
        if (!functions.member) { dlclose(handle); return; }
        LV_LOAD(findDecoder, avcodec_find_decoder);
        LV_LOAD(allocContext, avcodec_alloc_context3);
        LV_LOAD(openCodec, avcodec_open2);
        LV_LOAD(freeContext, avcodec_free_context);
        LV_LOAD(sendPacket, avcodec_send_packet);
        LV_LOAD(receiveFrame, avcodec_receive_frame);
        LV_LOAD(allocPacket, av_packet_alloc);
        LV_LOAD(freePacket, av_packet_free);
        LV_LOAD(newPacket, av_new_packet);
        LV_LOAD(unrefPacket, av_packet_unref);
        LV_LOAD(allocFrame, av_frame_alloc);
        LV_LOAD(freeFrame, av_frame_free);
        LV_LOAD(unrefFrame, av_frame_unref);
        LV_LOAD(allocZeroed, av_mallocz);
#undef LV_LOAD
        available = YES;
    });
    if (available) *api = functions;
    return available;
}

@implementation LVSoftwareDecoder {
    LVFFmpeg _api;
    AVCodecContext *_context;
    AVPacket *_packet;
    AVFrame *_frame;
    CVPixelBufferPoolRef _pool;
    int _poolWidth, _poolHeight;
    OSType _poolFormat;
}

+ (instancetype)newIfAvailable {
    LVSoftwareDecoder *decoder = [self new];
    if (!loadFFmpeg(&decoder->_api)) return nil;
    decoder->_packet = decoder->_api.allocPacket();
    decoder->_frame = decoder->_api.allocFrame();
    return decoder->_packet && decoder->_frame ? decoder : nil;
}

- (BOOL)isReady { return _context != NULL; }

- (void)reset {
    if (_context) _api.freeContext(&_context);
    if (_pool) { CFRelease(_pool); _pool = NULL; }
}

- (void)dealloc {
    [self reset];
    if (_packet) _api.freePacket(&_packet);
    if (_frame) _api.freeFrame(&_frame);
}

- (BOOL)configure:(NSData *)sets {
    [self reset];
    const uint8_t *input = sets.bytes;
    size_t spsSize = (input[0] << 8) | input[1];
    size_t ppsSize = sets.length - spsSize - 4;
    const AVCodec *codec = _api.findDecoder(AV_CODEC_ID_H264);
    if (!codec) return NO;
    _context = _api.allocContext(codec);
    if (!_context) return NO;

    // The stream has a complete picture per packet and zero B-frames.
    // Avoid the added frame queue from frame-based decode threading.
    _context->thread_count = 1;
    _context->thread_type = FF_THREAD_SLICE;
    _context->flags |= AV_CODEC_FLAG_LOW_DELAY;
    _context->err_recognition = AV_EF_EXPLODE;
    _context->pkt_timebase = (AVRational){1, 1000000};
    static const uint8_t prefix[] = {0, 0, 0, 1};
    size_t length = spsSize + ppsSize + 2 * sizeof(prefix);
    uint8_t *config = _api.allocZeroed(length + AV_INPUT_BUFFER_PADDING_SIZE);
    if (config) {
        memcpy(config, prefix, sizeof(prefix));
        memcpy(config + sizeof(prefix), input + 2, spsSize);
        memcpy(config + sizeof(prefix) + spsSize, prefix, sizeof(prefix));
        memcpy(config + 2 * sizeof(prefix) + spsSize, input + 4 + spsSize, ppsSize);
        _context->extradata = config;
        _context->extradata_size = (int)length;
        if (_api.openCodec(_context, codec, NULL) >= 0) return YES;
    }
    [self reset];
    return NO;
}

- (CVPixelBufferRef)newPixelBuffer {
    int w = _frame->width, h = _frame->height;
    if (w < 1 || h < 1 || w > 1920 || h > 1080) return NULL;
    if (_frame->format != AV_PIX_FMT_YUV420P && _frame->format != AV_PIX_FMT_YUVJ420P) return NULL;
    BOOL fullRange = _frame->color_range == AVCOL_RANGE_JPEG || _frame->format == AV_PIX_FMT_YUVJ420P;
    OSType format = fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                              : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    if (!_pool || _poolWidth != w || _poolHeight != h || _poolFormat != format) {
        if (_pool) { CFRelease(_pool); _pool = NULL; }
        NSDictionary *attrs = @{
            (id)kCVPixelBufferWidthKey:@(w), (id)kCVPixelBufferHeightKey:@(h),
            (id)kCVPixelBufferPixelFormatTypeKey:@(format),
            (id)kCVPixelBufferIOSurfacePropertiesKey:@{},
            (id)kCVPixelBufferMetalCompatibilityKey:@YES
        };
        CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)attrs, &_pool);
        _poolWidth = w; _poolHeight = h; _poolFormat = format;
    }
    CVPixelBufferRef buffer = NULL;
    if (!_pool || CVPixelBufferPoolCreatePixelBuffer(NULL, _pool, &buffer)) return NULL;
    if (CVPixelBufferLockBaseAddress(buffer, 0)) { CFRelease(buffer); return NULL; }

    uint8_t *y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0);
    uint8_t *uv = CVPixelBufferGetBaseAddressOfPlane(buffer, 1);
    size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0);
    size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1);
    for (int row = 0; row < h; row++) {
        const uint8_t *input = _frame->data[0] + (ptrdiff_t)row * _frame->linesize[0];
        memcpy(y + row * yStride, input, (size_t)w);
    }
    for (int row = 0; row < (h + 1) / 2; row++) {
        const uint8_t *u = _frame->data[1] + (ptrdiff_t)row * _frame->linesize[1];
        const uint8_t *v = _frame->data[2] + (ptrdiff_t)row * _frame->linesize[2];
        uint8_t *dst = uv + row * uvStride;
        int col = 0, cw = (w + 1) / 2;
        for (; col + 16 <= cw; col += 16) {
            uint8x16x2_t chroma = {vld1q_u8(u + col), vld1q_u8(v + col)};
            vst2q_u8(dst + 2 * col, chroma);
        }
        for (; col < cw; col++) { dst[2 * col] = u[col]; dst[2 * col + 1] = v[col]; }
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    if (_frame->colorspace == AVCOL_SPC_BT709) {
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey,
            kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    } else if (_frame->colorspace == AVCOL_SPC_SMPTE170M || _frame->colorspace == AVCOL_SPC_BT470BG) {
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey,
            kCVImageBufferYCbCrMatrix_ITU_R_601_4, kCVAttachmentMode_ShouldPropagate);
    }
    return buffer;
}

- (BOOL)decode:(NSData *)avcc pts:(uint64_t)pts output:(void (^)(CVPixelBufferRef))output {
    if (!_context || _api.newPacket(_packet, (int)avcc.length) < 0) return NO;
    memcpy(_packet->data, avcc.bytes, avcc.length);
    for (size_t offset = 0; offset < avcc.length;) {
        uint8_t *p = _packet->data + offset;
        uint32_t count = ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
        p[0] = p[1] = p[2] = 0; p[3] = 1;
        offset += 4 + count;
    }
    _packet->pts = (int64_t)pts;
    int status = _api.sendPacket(_context, _packet);
    _api.unrefPacket(_packet);
    if (status < 0 || _api.receiveFrame(_context, _frame) < 0) return NO;
    CVPixelBufferRef buffer = (_frame->flags & AV_FRAME_FLAG_CORRUPT) ? NULL : [self newPixelBuffer];
    _api.unrefFrame(_frame);
    if (!buffer) return NO;
    output(buffer);
    CFRelease(buffer);
    return YES;
}
@end
