#!/bin/bash
# rv.sh <label> [VAR=value ...]: the owner's spot (copy of the owner's save), a pad replay (PAD),
# a screen recording of the window for VID_SECS from "benchmark: measuring", RT CSV.
# SAVE=<savedata dir> and ROUTE=1 (benchmark save + route.pad) switch the scene.
# GPU watchdog + outer kill -KILL watchdog. Never touches ~/Library/Application Support/Bloodborne.
set -u
W=${W:-/Users/markhall/Developer/GitHub/bb-rt}
P=${RT_SCRATCH:?set RT_SCRATCH to a scratch directory}
H=$(cd "$(dirname "$0")" && pwd)
OUT=${OUT:-$P/runs}
label=$1; shift
mkdir -p "$OUT" "$W/out/macdata/user"
if pgrep -f "bb-probe|bbgpu-host" >/dev/null; then echo "a game is already running"; pgrep -lf "bb-probe|bbgpu-host"; exit 1; fi
tmp=$(mktemp -d "$P/pass-$label-XXXX")
M=/Users/markhall/Developer/GitHub/bloodborne_mac_port
if [ "${ROUTE:-0}" = 1 ]; then
  cp -R "$M/out/benchmark/savedata" "$tmp/savedata"; PAD=${PAD:-$M/out/benchmark/route.pad}
else
  cp -R "${SAVE:-$W/out/macdata-owner-spot-20261227/user/savedata}" "$tmp/savedata"
fi
cp "${INI:?set INI to a bbport.ini for the run}" "$tmp/bbport.ini"
[ -n "${QUALITY:-}" ] && sed -i '' "s/^ray_tracing_quality=.*/ray_tracing_quality=$QUALITY/" "$tmp/bbport.ini"
log="$OUT/$label.log"
rm -f "$OUT/$label.mov" "$OUT/$label-rt.csv" "$OUT/$label.csv"
cd "$W"
env BB_DATA_DIR="$W/out/macdata" BB_GAME_DIR=/Users/markhall/Bloodborne/CUSA03173 \
    BB_BENCHMARK=traversal BB_PAD_REPLAY="${PAD:-$H/turn.pad}" BB_BENCH_OUT="$OUT/$label.csv" \
    BB_RT_CSV="$OUT/$label-rt.csv" \
    BB_SAVE_DIR="$tmp/savedata" BB_CONFIG="$tmp/bbport.ini" BB_FPS=60 BB_ONLINE=0 \
    BB_FRAME_STATS=1 BB_GPU_WATCHDOG_MS=3000 \
    "$@" bash run.sh > "$log" 2>&1 &
pid=$!
start=$(date +%s); rec=0
VID_SECS=${VID_SECS:-34}
while kill -0 $pid 2>/dev/null; do
    t=$(( $(date +%s) - start ))
    if [ $rec = 0 ] && grep -q "benchmark: measuring" "$log"; then
        rec=1
        if [ "$VID_SECS" != 0 ]; then
          set -- $($P/bin/winrect)
          if [ -n "${2:-}" ]; then
            python3 -c 'import time;print("%.3f"%time.time())' > "$OUT/$label.t0"
            screencapture -x -v -V "$VID_SECS" -R"$2" "$OUT/$label.mov" >/dev/null 2>&1 &
          fi
        fi
    fi
    sleep 0.2
    if [ $t -gt 100 ] && ! grep -q "Frame stats" "$log"; then echo "watchdog: no frame stats after $t s"; break; fi
    if [ $t -gt ${CAP:-240} ]; then echo "watchdog: over cap"; break; fi
done
if kill -0 $pid 2>/dev/null || pgrep -f "bb-probe|bbgpu-host" >/dev/null; then
    pkill -KILL -f "$W/out/bb-probe"; pkill -KILL -f "$W/out/bbgpu-host"; sleep 1; echo "killed"
fi
wait 2>/dev/null
rm -rf "$tmp"
echo "exit after $(( $(date +%s) - start )) s"
grep -E "Ray tracing: (moon|on|off|quality|shadows)|Crash|STOP|ERROR|result=|benchmark" "$log" | tail -8
ls -la "$OUT/$label.mov" 2>/dev/null
