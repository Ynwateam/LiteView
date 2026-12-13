import numpy as np,sys
def read(n):return np.memmap('suite/build/'+n+'.rgb','u1','r').reshape(-1,800,960,3)
def contrast(x):
 y=x[::2,::2,1].astype(float)
 return (abs(y-np.roll(y,1,1))+abs(y-np.roll(y,1,0))).reshape(20,20,24,20).mean((1,3))
for clip in sys.argv[1:2]:
 truth=read('base-'+clip+'-1'); real=np.stack([contrast(x) for x in truth])
 for stride in (2,3):
  for tag in sys.argv[2:]:
   name=f'{tag}-{clip}-{stride}'
   v=read(name)
   idx=[k for k in range(len(v)) if k%stride]
   diff=[];fl=[];dur=[];sight=[]
   logs=open('suite/build/'+name+'.log').readlines()
   for k in idx:
    e=abs(v[k].astype('i2')-truth[k]);diff.append([e.mean(),(e>65).mean()*100,e[612:670,200:760].mean(),e[280:320,460:500].mean()])
   res=np.stack([contrast(x) for x in v])-real[:len(v)]
   fl=abs(res[1:-1]-.5*(res[:-2]+res[2:])).mean()
   dur=[float(x.split()[-1]) for x in logs if len(x.split())==13 and x.split()[0].isdigit()]
   print(name,*np.round([*np.mean(diff,0),fl,*np.percentile(dur,[50,95])],3),flush=True)
