#import "Recorder.h"
#import "L10n.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <CoreMedia/CoreMedia.h>
#import <QuartzCore/QuartzCore.h>
#import <os/lock.h>
#import <stdatomic.h>

@implementation LVRecorder {
    os_unfair_lock _frameLock;
    CVPixelBufferRef _lastFrame;
    CIContext *_ciContext;

    dispatch_queue_t _queue;
    atomic_bool _recordingAtomic;
    BOOL _recording;
    NSURL *_currentURL;
    AVAssetWriter *_writer;
    AVAssetWriterInput *_videoInput;
    AVAssetWriterInputPixelBufferAdaptor *_adaptor;
    AVAssetWriterInput *_audioInput;
    BOOL _sessionStarted;
    double _startWall;
    double _lastVideoPts;
    double _lastAudioPts;
}

- (instancetype)init {
    if ((self = [super init])) {
        _frameLock = OS_UNFAIR_LOCK_INIT;
        _queue = dispatch_queue_create("LiteView.recorder", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)dealloc {
    if (_lastFrame) {
        CVPixelBufferRelease(_lastFrame);
        _lastFrame = NULL;
    }
}

- (BOOL)isRecording {
    return atomic_load(&_recordingAtomic);
}

- (NSURL *)currentURL {
    __block NSURL *url = nil;
    dispatch_sync(_queue, ^{ url = self->_currentURL; });
    return url;
}

+ (NSString *)timestampString {
    NSDateFormatter *fmt = [NSDateFormatter new];
    fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    fmt.dateFormat = @"yyyy-MM-dd-HHmmss";
    return [fmt stringFromDate:[NSDate date]];
}

- (void)pushVideoFrame:(CVPixelBufferRef)pixelBuffer {
    if (!pixelBuffer) return;

    CVPixelBufferRef retained = CVPixelBufferRetain(pixelBuffer);
    os_unfair_lock_lock(&_frameLock);
    CVPixelBufferRef prev = _lastFrame;
    _lastFrame = retained;
    os_unfair_lock_unlock(&_frameLock);
    if (prev) CVPixelBufferRelease(prev);

    if (!atomic_load(&_recordingAtomic)) return;

    CVPixelBufferRef copyRef = CVPixelBufferRetain(pixelBuffer);
    const double now = CACurrentMediaTime();
    dispatch_async(_queue, ^{
        @autoreleasepool {
            [self appendVideoOnQueue:copyRef wallTime:now];
            CVPixelBufferRelease(copyRef);
        }
    });
}

- (void)pushAudioPCM:(NSData *)pcm48kStereo16 {
    if (!atomic_load(&_recordingAtomic) || pcm48kStereo16.length < 4) return;
    const double now = CACurrentMediaTime();
    NSData *pcmCopy = [pcm48kStereo16 copy];
    dispatch_async(_queue, ^{
        @autoreleasepool {
            [self appendAudioOnQueue:pcmCopy wallTime:now];
        }
    });
}

- (BOOL)setupWriterWidth:(size_t)w height:(size_t)h wallTime:(double)now {
    if (!_currentURL || w == 0 || h == 0) return NO;
    [[NSFileManager defaultManager] removeItemAtURL:_currentURL error:nil];

    NSError *err = nil;
    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:_currentURL fileType:AVFileTypeMPEG4 error:&err];
    if (!writer || err) return NO;

    NSDictionary *videoSettings = @{
        AVVideoCodecKey: AVVideoCodecTypeH264,
        AVVideoWidthKey: @(w),
        AVVideoHeightKey: @(h),
        AVVideoCompressionPropertiesKey: @{
            AVVideoAverageBitRateKey: @(18000000),
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
        },
    };
    AVAssetWriterInput *vIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:videoSettings];
    vIn.expectsMediaDataInRealTime = YES;

    NSDictionary *srcAttrs = @{
        (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (NSString *)kCVPixelBufferWidthKey: @(w),
        (NSString *)kCVPixelBufferHeightKey: @(h),
    };
    AVAssetWriterInputPixelBufferAdaptor *adaptor =
        [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:vIn
                                                                        sourcePixelBufferAttributes:srcAttrs];

    NSDictionary *audioSettings = @{
        AVFormatIDKey: @(kAudioFormatMPEG4AAC),
        AVSampleRateKey: @(48000),
        AVNumberOfChannelsKey: @(2),
        AVEncoderBitRateKey: @(192000),
    };
    AVAssetWriterInput *aIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:audioSettings];
    aIn.expectsMediaDataInRealTime = YES;

    if (![writer canAddInput:vIn] || ![writer canAddInput:aIn]) return NO;
    [writer addInput:vIn];
    [writer addInput:aIn];

    if (![writer startWriting]) return NO;
    [writer startSessionAtSourceTime:kCMTimeZero];

    _writer = writer;
    _videoInput = vIn;
    _adaptor = adaptor;
    _audioInput = aIn;
    _sessionStarted = YES;
    _startWall = now;
    _lastVideoPts = -1.0;
    _lastAudioPts = -1.0;
    return YES;
}

- (void)appendVideoOnQueue:(CVPixelBufferRef)pb wallTime:(double)now {
    if (!_recording) return;
    if (!_writer) {
        size_t w = CVPixelBufferGetWidth(pb);
        size_t h = CVPixelBufferGetHeight(pb);
        if (![self setupWriterWidth:w height:h wallTime:now]) return;
    }
    if (_writer.status != AVAssetWriterStatusWriting || !_videoInput.isReadyForMoreMediaData) return;

    double pts = MAX(0.0, now - _startWall);
    if (pts <= _lastVideoPts) pts = _lastVideoPts + 0.001;
    _lastVideoPts = pts;

    [_adaptor appendPixelBuffer:pb withPresentationTime:CMTimeMakeWithSeconds(pts, 600)];
}

- (void)appendAudioOnQueue:(NSData *)pcm wallTime:(double)now {
    if (!_recording || !_sessionStarted || _writer.status != AVAssetWriterStatusWriting) return;
    if (!_audioInput.isReadyForMoreMediaData) return;

    const size_t bytesPerFrame = 4; // 16-bit stereo
    const CMItemCount frames = (CMItemCount)(pcm.length / bytesPerFrame);
    if (frames <= 0) return;

    AudioStreamBasicDescription asbd = {
        .mSampleRate = 48000.0,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = bytesPerFrame,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = bytesPerFrame,
        .mChannelsPerFrame = 2,
        .mBitsPerChannel = 16,
    };

    CMAudioFormatDescriptionRef fmt = NULL;
    if (CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &asbd, 0, NULL, 0, NULL, NULL, &fmt) != noErr || !fmt) {
        return;
    }

    CMBlockBufferRef block = NULL;
    const size_t byteLen = (size_t)frames * bytesPerFrame;
    if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, byteLen, kCFAllocatorDefault,
                                           NULL, 0, byteLen, 0, &block) != noErr || !block) {
        CFRelease(fmt);
        return;
    }
    if (CMBlockBufferReplaceDataBytes(pcm.bytes, block, 0, byteLen) != noErr) {
        CFRelease(block);
        CFRelease(fmt);
        return;
    }

    double pts = MAX(0.0, now - _startWall);
    if (pts <= _lastAudioPts) pts = _lastAudioPts + 0.0005;
    _lastAudioPts = pts;

    CMSampleBufferRef sbuf = NULL;
    OSStatus st = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        kCFAllocatorDefault, block, fmt, frames, CMTimeMakeWithSeconds(pts, 48000), NULL, &sbuf);
    CFRelease(block);
    CFRelease(fmt);
    if (st != noErr || !sbuf) return;

    [_audioInput appendSampleBuffer:sbuf];
    CFRelease(sbuf);
}

- (NSURL *)saveScreenshotError:(NSError **)error {
    os_unfair_lock_lock(&_frameLock);
    CVPixelBufferRef pb = _lastFrame ? CVPixelBufferRetain(_lastFrame) : NULL;
    os_unfair_lock_unlock(&_frameLock);

    if (!pb) {
        if (error) {
            *error = [NSError errorWithDomain:@"LiteViewRecorder" code:1 userInfo:@{
                NSLocalizedDescriptionKey: LVL(@"No video frame available yet", @"Нет доступного кадра для скриншота")
            }];
        }
        return nil;
    }

    NSURL *pics = [NSFileManager.defaultManager URLsForDirectory:NSPicturesDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *dir = [pics URLByAppendingPathComponent:@"LiteView" isDirectory:YES];
    if (![NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:error]) {
        CVPixelBufferRelease(pb);
        return nil;
    }

    NSString *name = [NSString stringWithFormat:@"LiteView-%@.png", [LVRecorder timestampString]];
    NSURL *outURL = [dir URLByAppendingPathComponent:name];

    if (!_ciContext) _ciContext = [CIContext contextWithOptions:nil];
    CIImage *ci = [CIImage imageWithCVPixelBuffer:pb];
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    BOOL ok = [_ciContext writePNGRepresentationOfImage:ci toURL:outURL format:kCIFormatRGBA8 colorSpace:cs options:@{} error:error];
    if (cs) CGColorSpaceRelease(cs);
    CVPixelBufferRelease(pb);
    return ok ? outURL : nil;
}

- (BOOL)startRecordingToDirectory:(NSURL *)dir error:(NSError **)error {
    if (atomic_load(&_recordingAtomic)) return NO;
    if (![NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:error]) {
        return NO;
    }

    NSString *name = [NSString stringWithFormat:@"LiteView-%@.mp4", [LVRecorder timestampString]];
    NSURL *url = [dir URLByAppendingPathComponent:name];

    dispatch_sync(_queue, ^{
        self->_currentURL = url;
        self->_writer = nil;
        self->_videoInput = nil;
        self->_adaptor = nil;
        self->_audioInput = nil;
        self->_sessionStarted = NO;
        self->_recording = YES;
        atomic_store(&self->_recordingAtomic, true);
    });
    return YES;
}

- (void)stopRecordingWithCompletion:(void (^)(NSURL * _Nullable, NSError * _Nullable))completion {
    atomic_store(&_recordingAtomic, false);
    dispatch_async(_queue, ^{
        self->_recording = NO;
        AVAssetWriter *writer = self->_writer;
        NSURL *url = self->_currentURL;
        AVAssetWriterInput *vIn = self->_videoInput;
        AVAssetWriterInput *aIn = self->_audioInput;
        self->_writer = nil;
        self->_videoInput = nil;
        self->_adaptor = nil;
        self->_audioInput = nil;
        self->_sessionStarted = NO;
        self->_currentURL = nil;

        if (!writer) {
            if (completion) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    NSError *err = [NSError errorWithDomain:@"LiteViewRecorder" code:2 userInfo:@{
                        NSLocalizedDescriptionKey: LVL(@"No video frames were captured", @"Не поступило ни одного кадра для записи")
                    }];
                    completion(nil, err);
                });
            }
            return;
        }

        [vIn markAsFinished];
        [aIn markAsFinished];
        [writer finishWritingWithCompletionHandler:^{
            NSError *err = (writer.status == AVAssetWriterStatusFailed) ? writer.error : nil;
            NSURL *finalURL = (writer.status == AVAssetWriterStatusCompleted) ? url : nil;
            if (completion) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(finalURL, err);
                });
            }
        }];
    });
}

@end
