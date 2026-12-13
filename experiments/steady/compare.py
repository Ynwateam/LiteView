import sys
from pathlib import Path
import numpy as np
import subprocess as sp
import os
sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'motion'))
from bake import draw, r, world
def tiles(x):
 g=x[180:780,20:1060,1].astype(float)
 e=abs(g[1:,1:]-g[:-1,1:])+abs(g[1:,1:]-g[1:,:-1])
 return e[:580,:1020].reshape(29,20,51,20).mean((1,3))
def frames(tag,n,scene):
 cmd=['./'+tag, n+'.lv', '2']
 shape=(1080,1920,3)
 p=sp.Popen(cmd,stdout=sp.PIPE,stderr=open(tag+'full'+n+'.log','w'))
 for i in range(361):
  x=np.frombuffer(p.stdout.read(np.prod(shape)),'u1').reshape(shape)
  yield x[60:1020,420:1500]
 assert p.wait()==0
tags=['base','steady']
for j,name in enumerate(['canyon','city','fuji']):
 world.layers=[];r.seed(45);getattr(world,name)()
 streams=[frames(tag,name,j) for tag in tags]
 z=[];prev=[];windows={};regions=[];differences=[]
 for i,images in enumerate(zip(*streams,strict=True)):
  if i%2==0:assert np.array_equal(*images)
  truth=np.asarray(draw(i,name))[60:1020,420:1500]
  ref=tiles(truth)
  prev.append(np.stack([tiles(x)-ref for x in images]))
  if i%2==1:
   e=np.stack([abs(x[::4,::4].astype('i2')-truth[::4,::4]) for x in images])
   differences.append(np.stack([e.mean((1,2,3)),(e.max(3)>65).mean((1,2))*100],axis=1))
  elif i:
   residual=abs(prev[1]-.5*(prev[0]+prev[2]))
   z.append(np.stack([residual.mean((1,2)),np.percentile(residual,99,axis=(1,2)),prev[1].mean((1,2))],axis=1))
   prev=prev[-1:]
  if name=='fuji' and 120<(u:=850-3*(i-180))<962 and i<300:
   windows[i]=np.stack([[x[y-39:y-15,u-100:u+100,1] for y in range(692,363,-82)] for x in images]).astype(float)
 scores=np.concatenate([np.array(differences[:len(z)]),np.array(z)],axis=2)
 for k,tag in enumerate(tags):
  np.savetxt(tag+'-all-'+name+'.txt',scores[:,k])
  print(name,tag,'n, RGB MAE, >65%, flicker, fl99, contrast bias',len(z),scores[:,k].mean(0).round(5),flush=True)
 if windows:print('windows',np.mean([abs(windows[i]-.5*(windows[i-1]+windows[i+1])) for i in windows if i%2 and i-1 in windows and i+1 in windows],(0,2,3,4)),flush=True)
