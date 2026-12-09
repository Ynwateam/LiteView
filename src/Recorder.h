#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

@interface LVRecorder : NSObject
@property(nonatomic, readonly, getter=isRecording) BOOL recording;
@property(nonatomic, readonly, copy, nullable) NSURL *currentURL;

- (void)pushVideoFrame:(CVPixelBufferRef)pixelBuffer;
- (void)pushAudioPCM:(NSData *)pcm48kStereo16;

- (nullable NSURL *)saveScreenshotError:(NSError * _Nullable * _Nullable)error;
- (BOOL)startRecordingToDirectory:(NSURL *)dir error:(NSError * _Nullable * _Nullable)error;
- (void)stopRecordingWithCompletion:(void (^ _Nullable)(NSURL * _Nullable url, NSError * _Nullable error))completion;
@end

NS_ASSUME_NONNULL_END
