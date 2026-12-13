#import "Screen.m"
#import "Stream.h"
#include <assert.h>
static NSUInteger idx, n[2];
static FILE *crops;
static int stride,slot;
@interface Quality : LVScreen
@end
@implementation LVScreen (Quality)
-(void)run:(CVPixelBufferRef)pix {
 dispatch_sync(_work, ^{
    LVImage *f=[LVImage new];
    f.pixels=(__bridge id)pix; f.generation=self.generation;
    f.seq=idx/stride; f.pts=idx*1000000/60; f.arrival=CACurrentMediaTime();
    _lastArrival=f.arrival-(stride/60.); // exclude synchronous readback from input spacing
    [self processFrameGen:f];
 });
}
@end
@implementation Quality
- (double)gpuSeconds { return 0; } // Offline comparison must synthesize every held-out frame.
- (BOOL)presentTexture:(id<MTLTexture>)tex commandBuffer:(id<MTLCommandBuffer>)cb frame:(LVImage *)frame inW:(int)inW inH:(int)inH outW:(int)w outH:(int)h actual:(NSString *)actual mode:(NSInteger)mode {
    [cb commit];[cb waitUntilCompleted];
    if(cb.error || w!=1920 || h!=1080){NSLog(@"%@ %@",actual,cb.error);exit(3);}
    int j=frame.synthetic;
    n[j]++;
    assert(j==(slot%stride!=0));
    if(slot==5)NSLog(@"%@",actual);
    if(j){
        float *v=frame.scene.contents;
        assert(v);
        fprintf(stderr,"%d %.1f %.1f %.3f %.3f %.3f %.3f %.4f %.4f %.3f %.3f %.3f %.3f\n",slot,v[0],v[1],v[2],v[6],v[7],v[8],v[4],v[5],v[14],v[9],v[15],(cb.GPUEndTime-cb.GPUStartTime)*1000);
    }
    id<MTLBuffer> data=[cb.device newBufferWithLength:w*h*8 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> copy=[cb.commandQueue commandBuffer];
    id<MTLBlitCommandEncoder> bl=[copy blitCommandEncoder];
    [bl copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(w,h,1) toBuffer:data destinationOffset:0 destinationBytesPerRow:w*8 destinationBytesPerImage:w*h*8];
    [bl endEncoding];[copy commit];[copy waitUntilCompleted];assert(!copy.error);
    _Float16 *pixels=data.contents;
    static unsigned char crop[800][960][3];
    int rows=getenv("LV_WIRES") ? 300 : 800;
    int originY=rows==300 ? 0 : 240;
    for(int y=0;y<rows;y++)for(int x=0;x<960;x++)for(int c=0;c<3;c++)
        crop[y][x][c]=lrintf(fminf(255,fmaxf(0,pixels[4*((y+originY)*w+(x+480))+c]*255.f)));
    assert(fwrite(crop,rows*sizeof(crop[0]),1,crops)==1);slot++;return YES;
}
@end
int main(int argc,char **argv){@autoreleasepool{
    [NSApplication sharedApplication];
    stride=atoi(argv[2]);assert(stride>=1 && stride<=3);
    crops=fopen(argv[3],"wb");assert(crops);
    Quality *s=[[Quality alloc]initWithFrame:NSMakeRect(0,0,1920,1080)];
    s.layer.contentsScale=1; ((CAMetalLayer*)s.layer).drawableSize=s.bounds.size;
    s.mode=1;s.frameGenEnabled=YES;s.refreshHz=60;
    if([s respondsToSelector:NSSelectorFromString(@"setTemporalSR:")])[s setValue:@YES forKey:@"temporalSR"];
    if(getenv("LV_BASE"))[s setValue:@NO forKey:@"protectForeground"];
    LVDecoder *d=[[LVDecoder alloc]initPreferringSoftware:NO];
    LVParser *parser=[LVParser new];
    [parser push:[NSData dataWithContentsOfFile:@(argv[1])] packet:^(uint8_t kind,uint64_t pts, NSData*b){
        @autoreleasepool {
        if(kind==1)[d configure:b];
        if(kind==2)[d decode:b pts:pts output:^(CVPixelBufferRef image){
            if(!(idx%stride))[s run:image];
            idx++;
        }];
        }
    }];
    fclose(crops);return idx!=90 || slot!=1+(89/stride)*stride;
}}
