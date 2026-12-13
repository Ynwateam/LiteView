"""Full, unsampled centre crop. Compute per-frame colour error and close matches."""
import numpy as np
from pathlib import Path
import sys

def pixels(tag, clip, stride):
    def read(name):
        return np.memmap(Path('suite/build')/(name+'.rgb'), 'u1','r').reshape(-1,800,960,3)
    ref = read(f'base-{clip}-1')
    img = read(f'{tag}-{clip}-{stride}')
    assert len(ref)==90 and len(img)==1+89//stride*stride
    data=[]
    for i,frame in enumerate(img):
        if not i%stride:
            continue
        e=np.abs(frame.astype('i2')-ref[i])
        worst=e.max(2)
        data.append((i,e.mean(),(worst<=10).mean()*100,(worst<=20).mean()*100,(worst>65).mean()*100))
    np.savetxt(f'{tag}-{clip}-{stride}.pixels',data,fmt='%.8f')

if __name__=='__main__':
    for clip in sys.argv[2:]:
        for tag in ('base',sys.argv[1]):
            for stride in (2,3):
                pixels(tag,clip,stride)
