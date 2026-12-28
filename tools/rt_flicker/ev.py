import sys, numpy as np, os
import os; R=os.path.join(os.environ['RT_SCRATCH'],'runs'); K=5
label=sys.argv[1]; thr=float(sys.argv[2]) if len(sys.argv)>2 else 4
a=np.loadtxt(f'{R}/{label}.lum32'); t=a[:,0]; L=a[:,1:]
s=np.abs(L[2*K:]-2*L[K:-K]+L[:-2*K]); tt=t[K:-K]
sel=(tt>1.0)&(tt<tt[-1]-0.5)
idx=np.argwhere((s>thr)&sel[:,None])
# cluster by time (0.4 s) 
ev=[]
for f,c in idx:
    for e in ev:
        if abs(tt[f]-e['t'])<0.4:
            e['n']+=1
            if s[f,c]>e['m']: e['m']=s[f,c]; e['t']=tt[f]; e['c']=c
            e['cells'].add(c); break
    else: ev.append({'t':tt[f],'n':1,'m':s[f,c],'c':c,'cells':{c}})
ev.sort(key=lambda e:-e['m'])
for e in ev[:20]:
    c=e['c']; print(f"t={e['t']:.2f}s max {e['m']:.1f} at col {c%32} row {c//32}; {len(e['cells'])} cells, {e['n']} cell-frames; luma before/at/after {L[int(np.searchsorted(t,e['t']))-K,c]:.1f}/{L[int(np.searchsorted(t,e['t'])),c]:.1f}/{L[int(np.searchsorted(t,e['t']))+K,c]:.1f}")
print(len(ev),'events')
