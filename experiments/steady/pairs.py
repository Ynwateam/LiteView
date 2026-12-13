"""Estimate how consistent the change is across scenes, keeping correlated frames together."""
import sys
import numpy as np

def measure(tag,clip,stride):
    rows=np.loadtxt(f'{tag}-{clip}-{stride}.pixels')
    assert rows.shape==((44 if stride==2 else 58),5)
    assert np.isfinite(rows).all()
    return rows[:,1:]

scenes='tower skyline grove dusk canyon sight hud slats foreground'.split()
rng=np.random.default_rng(1160)
for label,steps in [('30',(2,)),('20',(3,)),('all',(2,3))]:
    base=[];trial=[]
    for clip in scenes:
        for tag,lst in [('base',base),(sys.argv[1],trial)]:
            lst.append(np.vstack([measure(tag,clip,s) for s in steps]))
    a,b=np.array(base),np.array(trial)
    delta=(b-a).mean(axis=1)
    boot=delta[rng.integers(len(scenes),size=(10000,len(scenes)))].mean(axis=1)
    print(label,'frames',a.shape[0]*a.shape[1], 'MAE, within10%, within20%, over65%')
    print('base',a.mean((0,1)).round(6),'candidate',b.mean((0,1)).round(6))
    print('paired change',delta.mean(0).round(6),'95% scene bootstrap',np.percentile(boot,[2.5,97.5],axis=0).round(6))
    print('scene MAE lower/equal/higher',[(np.sign(delta[:,0])==k).sum().item() for k in (-1,0,1)])
