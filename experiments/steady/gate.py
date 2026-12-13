"""Per-scene acceptance checks. All tolerances are absolute, never a global average."""
from pathlib import Path
import numpy as np
import sys

tag = sys.argv[1]
summary = Path(sys.argv[2]).read_text().splitlines()
failures = []
count = 0

def check(name, reference, candidate, tolerance):
    global count
    a,b = np.asarray(reference),np.asarray(candidate)
    assert a.shape == b.shape == np.asarray(tolerance).shape
    assert np.isfinite(a).all() and np.isfinite(b).all()
    exceeded = np.flatnonzero(b - a > np.asarray(tolerance) + 1e-10)
    count += len(a)
    for k in exceeded:
        failures.append(f'{name}[{k}] {a[k]:.6g} -> {b[k]:.6g} (limit +{tolerance[k]})')

def metrics(name):
    lines = [row for row in summary if row.startswith(name+' ') and 'core thin' not in row]
    assert len(lines)==1, name
    return np.array(lines[0].split()[1:6],float)

def masked(name):
    x = np.loadtxt('build/'+name+'.stats')
    assert len(x)==(44 if name.endswith('-2') else 58)
    assert np.all(x[:,2]>0) and np.all(x[:,4]>0)
    return [100*x[:,1].sum()/x[:,2].sum(), 100*x[:,3].sum()/x[:,4].sum(),
            (100*x[:,1]/x[:,2]).max(), x[:,5].mean(), x[:,6].mean(), x[:,7].mean()]

def features(name):
    x = np.loadtxt(name+'.features')
    assert x.shape==((44 if name.endswith('-2') else 58),5)
    return [x[:,0].mean(),x[:,1].max(),x[:,2].max(),x[:,3].mean(),x[:,4].mean()]

for clip in 'tower skyline grove dusk canyon sight hud slats foreground'.split():
    for stride in (2,3):
        case=f'{clip}-{stride}'
        a,b='base-'+case,tag+'-'+case
        check(case,metrics(a),metrics(b),[.01,.005,.01,.01,.005])
        if clip in ('grove','dusk','canyon'):
            check('occlusion-'+case,masked(a),masked(b),[.001,.005,.005,.01,.01,.01])
        if clip in ('tower','skyline'):
            check('fine-'+case,features(a),features(b),[0,0,0,.001,.01])

if len(sys.argv)>3:
    suffix=sys.argv[3]
    for clip in ('canyon','city','fuji'):
        def film(prefix):
            x=np.loadtxt(prefix+suffix+clip+'.txt')
            assert x.shape==(180,5)
            return x.mean(0)[:4]
        check('pan-'+clip,film('base'),film('steady'),[.01,.005,.005,.01])
print('Checked',count,'individual limits. Failures:',len(failures))
for item in failures: print(item)
sys.exit(bool(failures))
