"""Measure masked errors and artificial flicker against an actual 60 Hz render.
Run in source. No metric is used as input to the Metal shaders."""
import sys, numpy as np
from pathlib import Path
from scipy.ndimage import minimum_filter
def read(n,ch=3):
 if ch==4:return np.memmap('build/'+n,'u1','r').reshape(-1,512,800,ch)
 return np.memmap('suite/build/'+n,'u1','r').reshape(-1,800,960,ch)[:,112:624,80:880]
def luminance(q):
 return q[:,:,0]*.2126+q[:,:,1]*.7152+q[:,:,2]*.0722
def tile(x):return x.reshape(16,32,25,32).mean((1,3))
def edges(x):
 y=luminance(x)
 return tile(abs(y-np.roll(y,1,1))+abs(y-np.roll(y,1,0)))
def score(clip,tags):
 plate=read(clip+'.mask',4);truth=read('base-'+clip+'-1.rgb')
 region=plate[...,3];inside=minimum_filter((region==1).astype('u1'),(1,9,9))>0
 # Ignore tiles touching the object at any of the three presentation times
 sky=np.array([tile(m>0)==0 for m in region])
 spatial=np.array([edges(r) for r in truth])
 for stride in (2,3):
    for tag in tags:
        name=f'{tag}-{clip}-{stride}'
        if not Path('suite/build/'+name+'.rgb').exists():continue
        v=read(name+'.rgb')
        assert len(v)==89//stride*stride+1
        stats=[];g=[];freq=[];detail=[]
        for i in range(len(v)):
            z=v[i].astype('i2');o=truth[i].astype('i2')
            g.append(edges(z))
            if i%stride==0:continue
            under=plate[i,:,:,:3].astype('i2')
            e=abs(z-o).max(2);b=abs(under-z).max(2)
            dist=abs(under-o).max(2)
            detectable=(dist>=40)
            wrong=(e>30)&(b<e)&detectable
            core=inside[i]
            twig=region[i]==2
            rim=(region[i]==1)&~core
            other=region[i]==0
            stats.append([i,(wrong&core).sum(),(detectable&core).sum(),(wrong&twig).sum(),(detectable&twig).sum(),e[core].mean(),e[rim].mean(),e[twig].mean(),e[other].mean(),e.mean(),(e>60).mean()*100,(core&(e>30)).sum()])
        s=np.array(stats);g=np.array(g)
        # Compare temporal change of local contrast with the same change in the reference.
        # A fixed blur also loses the sharpness score. Exercise both insert phases.
        residual=g-spatial[:len(v)]
        valid=sky[1:len(v)-1]&sky[:len(v)-2]&sky[2:len(v)]
        den=spatial[1:len(v)-1][valid].mean()
        flicker=abs(residual[1:-1]-.5*(residual[:-2]+residual[2:]))[valid].mean()/den
        ratio=g[1:-1][valid].mean()/den
        print(name,'core thin %',np.round([100*s[:,1].sum()/s[:,2].sum(),100*s[:,3].sum()/s[:,4].sum()],3),'flicker %.2f ratio %.3f'%(flicker*100,ratio),'mean core rim thin bg full bad%',s[:,5:11].mean(0).round(2),'worst',s[s[:,1].argsort()[-3:],0].astype(int))
        np.savetxt('build/'+name+'.stats',s,fmt='%.5f')
if __name__=='__main__':
 for c in sys.argv[1].split(','):score(c,sys.argv[2:])
