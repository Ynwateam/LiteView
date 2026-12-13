"""Measure fine wires, reticle visibility and subtitle errors independently of full-frame scores."""
import sys
import numpy as np

def load(tag,clip,stride,strip):
    root,rows=('wires',300) if strip else ('suite/build',800)
    return np.memmap(f'{root}/{tag}-{clip}-{stride}.rgb','u1','r').reshape(-1,rows,960,3)

def wire_contrast(frame,y,x):
    green=frame[:,:,1].astype(float)
    center=np.minimum.reduce([green[y+dy,x] for dy in range(-2,3)])
    return .5*(green[y-6,x]+green[y+6,x])-center

def wire(clip,tag,stride):
    ref=load('base',clip,1,True)
    image=load(tag,clip,stride,True)
    assert len(image)==1+89//stride*stride
    data=[]
    for i,frame in enumerate(image):
        if i%stride==0: continue
        x=np.arange(960)
        u=(x+480+586+5.24*min(i,38)-6.76*max(i-47,0)+.65*np.sin(i*.27))%334
        row=278+65*np.sin(u*np.pi/334)-135-16*np.sin(i*.12)-.5*i
        points=gaps=0
        longest=0
        for line in range(3):
            y=(row+17*line).round().astype(int)
            expected=wire_contrast(ref[i],y,x)
            measured=wire_contrast(frame,y,x)
            valid=(expected>25)&(u>8)&(u<326)
            missing=valid&(measured<expected*.45)
            points+=valid.sum()
            gaps+=missing.sum()
            edges=np.flatnonzero(np.diff(np.r_[False,missing,False]))
            longest=max(longest,(edges[1::2]-edges[::2]).max(initial=0))
        assert points>0
        data.append((100*gaps/points,longest))
    return np.array(data)

def overlay(clip,tag,stride):
    ref=load('base',clip,1,False)
    image=load(tag,clip,stride,False)
    assert len(image)==1+89//stride*stride
    data=[]
    y,x=np.ogrid[-20:20,-20:20]
    target=((abs(y)<=1)&(abs(x)>=4)&(abs(x)<=17))|((abs(x)<=1)&(abs(y)>=4)&(abs(y)<=17))
    for i,frame in enumerate(image):
        if i%stride==0: continue
        actual=frame[280:320,460:500,1].astype(float)
        original=ref[i,280:320,460:500,1].astype(float)
        ink=target&(original>195)
        assert ink.sum()>60
        lost=100*(actual[ink]<original[ink]*.65).mean()
        extra=100*((actual>195)&(original<115)&~target).mean()
        subtitle=np.abs(frame[612:670,200:760].astype('i2')-ref[i,612:670,200:760])
        data.append([lost,extra,subtitle.mean()])
    return np.array(data)

if __name__=='__main__':
    for clip in ('tower','skyline'):
        for stride in (2,3):
            for tag in sys.argv[1:]:
                v=wire(clip,tag,stride)
                h=overlay(clip,tag,stride)
                print(tag,clip,stride,'wire lost %, max gap px, reticle lost % worst, extra %, subtitle MAE',
                      np.round([v[:,0].mean(),v[:,1].max(),h[:,0].max(),*h[:,1:].mean(0)],5))
                np.savetxt(f'{tag}-{clip}-{stride}.features',np.column_stack([v,h]))
