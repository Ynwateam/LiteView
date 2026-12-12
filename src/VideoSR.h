#pragma once
#import <VideoToolbox/VideoToolbox.h>

// Owned solely by the serial render queue, including its bounded destination pool.
@interface LVVideoSR : NSObject
- (CVPixelBufferRef)copyScaled:(CVPixelBufferRef)source CF_RETURNS_RETAINED;
@end
@implementation LVVideoSR {
    id _processor;
    CVPixelBufferPoolRef _pool;
    BOOL _failed;
    int64_t _sequence;
    OSType _format;
}
- (void)dealloc {
    if (@available(macOS 26.0,*)) [(VTFrameProcessor *)_processor endSession];
    if(_pool) CVPixelBufferPoolRelease(_pool);
}
- (CVPixelBufferRef)copyScaled:(CVPixelBufferRef)source {
    if (@available(macOS 26.0,*)) {
        if (_failed || CVPixelBufferGetWidth(source)!=1280 || CVPixelBufferGetHeight(source)!=720) return NULL;
        OSType format=CVPixelBufferGetPixelFormatType(source);
        if(!_processor){
            if(!VTLowLatencySuperResolutionScalerConfiguration.isSupported ||
               ![[VTLowLatencySuperResolutionScalerConfiguration supportedScaleFactorsForFrameWidth:1280 frameHeight:720] containsObject:@1.5]){
                _failed=YES;
                return NULL;
            }
            VTLowLatencySuperResolutionScalerConfiguration *config =
                [[VTLowLatencySuperResolutionScalerConfiguration alloc] initWithFrameWidth:1280 frameHeight:720 scaleFactor:1.5];
            if(![config.frameSupportedPixelFormats containsObject:@(format)]){_failed=YES; return NULL;}
            _format=format;
            NSMutableDictionary *attrs=[config.destinationPixelBufferAttributes mutableCopy];
            attrs[(id)kCVPixelBufferPixelFormatTypeKey]=@(format);
            attrs[(id)kCVPixelBufferWidthKey]=@1920;
            attrs[(id)kCVPixelBufferHeightKey]=@1080;
            attrs[(id)kCVPixelBufferIOSurfacePropertiesKey]=@{};
            attrs[(id)kCVPixelBufferMetalCompatibilityKey]=@YES;
            VTFrameProcessor *proc=[VTFrameProcessor new];
            NSError *error=nil;
            if(CVPixelBufferPoolCreate(NULL,NULL,(__bridge CFDictionaryRef)attrs,&_pool)!=kCVReturnSuccess ||
               ![proc startSessionWithConfiguration:config error:&error]){
                _failed=YES;
                NSLog(@"Video SR unavailable %@",error);
                return NULL;
            }
            _processor=proc;
        }
        if(_format!=format)return NULL;
        CVPixelBufferRef out=NULL;
        NSDictionary *aux=@{(id)kCVPixelBufferPoolAllocationThresholdKey:@5};
        if(CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(NULL,_pool,(__bridge CFDictionaryRef)aux,&out))return NULL;
        CMTime t=CMTimeMake(++_sequence,60);
        VTFrameProcessorFrame *src=[[VTFrameProcessorFrame alloc] initWithBuffer:source presentationTimeStamp:t];
        VTFrameProcessorFrame *dst=[[VTFrameProcessorFrame alloc] initWithBuffer:out presentationTimeStamp:t];
        NSError *err=nil;
        if(src && dst && [(VTFrameProcessor *)_processor processWithParameters:
            [[VTLowLatencySuperResolutionScalerParameters alloc] initWithSourceFrame:src destinationFrame:dst] error:&err]){
            CVBufferPropagateAttachments(source,out);
            return out;
        }
        NSLog(@"Video SR failed %@",err);
        _failed=YES;
        CVPixelBufferRelease(out);
    }
    return NULL;
}
@end
