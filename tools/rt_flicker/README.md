# rt_flicker: is the picture stable while the camera moves?

A 60 fps screen recording of a scripted pad replay, reduced to per-cell luma and searched for
steps and pulses. Used for the ray-traced shadow work (docs/FINDINGS.md, 2026-12-28).

```sh
export RT_SCRATCH=/some/scratch/dir && mkdir -p $RT_SCRATCH/bin $RT_SCRATCH/runs
for t in winrect vidlum vidframe; do swiftc -O tools/rt_flicker/$t.swift -o $RT_SCRATCH/bin/$t; done
INI=/path/to/bbport.ini tools/rt_flicker/run.sh on BB_RT=on BB_RT_DEBUG=4   # the mask view
$RT_SCRATCH/bin/vidlum $RT_SCRATCH/runs/on.mov 32 18 > $RT_SCRATCH/runs/on.lum32
python3 tools/rt_flicker/pops.py on          # step statistics
python3 tools/rt_flicker/ev.py on 25         # the events, by time and cell
$RT_SCRATCH/bin/vidframe $RT_SCRATCH/runs/on.mov /tmp/f 18.63 18.70 18.78   # look at one
python3 tools/rt_flicker/sum.py on           # frame times and trace cost
```

- `run.sh <label> [VAR=value ...]`: the owner's-spot save copy (or `SAVE=`, or `ROUTE=1` for the
  benchmark route), `PAD=` replay (default `turn.pad`: 2 s still, a 30 s slow turn), a recording
  of the game window for `VID_SECS` (0: none), the ray tracer's CSV. Watchdogs as every game run.
- Record the mask (`BB_RT_DEBUG=4`), not the final picture, when hunting shadow pops: the final
  picture is dark, and particles and fog give as many events as the shadows do.
- Works on turns and slow moves. On the benchmark route the picture changes too fast for the
  step detector (every cut scores).
- The game window must be visible; the terminal needs the Screen Recording permission.
