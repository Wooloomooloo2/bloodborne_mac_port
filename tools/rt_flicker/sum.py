# sum.py <label>...: frame times from the benchmark CSV and trace cost from the RT CSV.
import csv,sys,statistics as st,os
R=os.path.join(os.environ['RT_SCRATCH'],'runs')
def p(x,q): x=sorted(x); return x[int(q*(len(x)-1))] if x else float('nan')
for v in sys.argv[1:]:
    lines=[l for l in open(f'{R}/{v}.csv') if not l.startswith('#')]
    rows=list(csv.DictReader(lines))
    keys=rows[0].keys()
    ft=[float(r['frame_ms']) for r in rows if r.get('frame_ms')] if 'frame_ms' in keys else []
    gk=[k for k in keys if 'gpu' in k.lower()]
    gpu=[float(r[gk[0]]) for r in rows if r.get(gk[0])] if gk else []
    out=f"{v:16s} frames {len(rows)}"
    if ft: out+=f" | frame avg {st.mean(ft):.2f} p99 {p(ft,.99):.2f} >20ms {sum(1 for x in ft if x>20)} >30ms {sum(1 for x in ft if x>30)}"
    if gpu: out+=f" | gpu avg {st.mean(gpu):.2f} p95 {p(gpu,.95):.2f}"
    try:
        rt=[r for r in csv.DictReader(open(f'{R}/{v}-rt.csv')) if None not in r.values() and r['live']=='1' and float(r['trace_ms'])>=0]
        f=lambda k:[float(r[k]) for r in rt]
        if rt: out+=f" | inst {st.mean(f('instances')):.0f} kept {st.mean(f('kept_offscreen')):.0f} trace avg {st.mean(f('trace_ms')):.2f} p95 {p(f('trace_ms'),.95):.2f} max {max(f('trace_ms')):.1f} tlas avg {st.mean(f('tlas_ms')):.2f} blas p95 {p(f('blas_ms'),.95):.2f} max {max(f('blas_ms')):.1f} keep_us {st.mean(f('keep_us')):.0f} skip {sum(f('skipped_late')):.0f}"
    except FileNotFoundError: pass
    print(out)
