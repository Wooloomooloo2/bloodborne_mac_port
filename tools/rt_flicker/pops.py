# pops.py <label>... : step/pulse events per recording. Grid luma from vidlum (32x18). For each cell
# s = |L[t+k] - 2 L[t] + L[t-k]| at k=5 frames (steps and short pulses; linear pans cancel).
import sys, numpy as np, os
R=os.path.join(os.environ['RT_SCRATCH'],'runs')
K=5
def load(label):
    a=np.loadtxt(os.path.join(R,label+'.lum32')); return a[:,0],a[:,1:]
for label in [x for x in sys.argv[1:] if not x.startswith('-')]:
    t,L=load(label)
    s=np.abs(L[2*K:]-2*L[K:-K]+L[:-2*K]); tt=t[K:-K]
    sel=(tt>1.0)&(tt<tt[-1]-0.5); s=s[sel]; tt=tt[sel]
    big=(s>4).sum(axis=1)       # cells with a step of more than 4 luma levels
    print(f"{label}: frames {len(tt)} | cell-step mean {s.mean():.3f} p99 {np.percentile(s,99):.2f} p99.9 {np.percentile(s,99.9):.2f} max {s.max():.1f} | frames with >=3 cells over 4: {(big>=3).sum()}  >=10 cells: {(big>=10).sum()} | total cell-events>4: {int(big.sum())} >8: {int((s>8).sum())}")
    if '-v' in sys.argv:
        # distinct events: local maxima of 'big' at least 0.5 s apart
        order=np.argsort(big)[::-1]; ev=[]
        for i in order:
            if big[i]<3: break
            if all(abs(tt[i]-e)>0.5 for e,_ in ev): ev.append((tt[i],big[i]))
            if len(ev)>=14: break
        print('   events (t, cells):',' '.join(f"{e:.2f}s:{n}" for e,n in sorted(ev)))
