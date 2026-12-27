# Spike: hardware ray tracing in the native Metal renderer (throwaway)

> **Shipped in 0.8.** This document is the spike's history. The measurements of what shipped
> (quality levels, the sign-off A/B, what is still open) are in [FINDINGS](../FINDINGS.md),
> "2026-12-27: Ray tracing 0.8", and the open items in [MACOS_BACKLOG](../MACOS_BACKLOG.md).

Branch `spike-rt-metal`. Question: are ray-traced moon shadows affordable at 60 FPS on Apple M3+
GPUs? Everything is behind `BB_RT=1`; with it unset nothing changes (no allocation, no pass, the
same object-motion selection and capacities).

The approach follows Joao vitor alves' Vulkan path tracer for the Windows port (GPL-2.0,
github.com/Joaovitor404silva/bloodborne-pc-path-tracing: `rt/rt_geometry.h`, `rt_gather.comp`):
gather the frame's G-buffer triangles from the clip positions object motion already stores,
convert clip -> view as `(x / xs, y / ys, w)`, one acceleration structure per frame, a debug
view whose edges must sit on the rasterised edges. The Metal side is our own.

## Results (final, iteration 8 with order keys; the spike stops here)

M4 Max, 1440p MetalFX quality, moon shadow on (`BB_RT=1 BB_RT_SHADOWS=1`), half-res trace.

| Run | GPU avg | GPU p95 | frames > 20 ms | max frame | trace avg / p95 | BLAS avg / p95 / max |
| --- | --- | --- | --- | --- | --- | --- |
| Traversal (Central Yharnam, 60 FPS fixed, ~130 s), baseline | 11.01 | 12.35 | 14 (10 > 30 ms) | | | |
| Traversal, `BB_RT_KEY=order` (now the default) | 13.56 | 17.84 | 24 | 86.6 | 0.56 / 1.07 | 0.71 / 1.98 / 4.18 |
| Traversal, `BB_RT_KEY=place` | 14.42 | 17.56 | 48 | 50.1 | 0.57 / 1.23 | 1.09 / 2.25 / 3.97 |

Order keys: misses 7, 6, 7, 4, 5 per frame by fifth of the route, `miss_moved` ~0.05,
`miss_evicted` 1-4.5, `blend` 0.95-0.97. Place keys: misses ~20 flat, `miss_moved` 10-13 a frame.

Standing (iteration 5, full-res trace, throughput stands): Central +2.3 ms GPU (10.67 -> 12.95),
Hunter's Dream +2.5 ms (10.98 -> 13.51).

**Worked:** the BLAS cache (static geometry built once, refits for skinned draws); per-draw
capture (the vertex-only motion variant only for draws whose positions are wanted, baseline
pipelines otherwise: the ~1.4 ms fixed cost gone); world-space acceleration structures (identity
instances: full-res trace on the route avg 2.09 -> 1.76 ms, p95 5.98 -> 3.69 ms); half-resolution trace (trace avg 0.56,
p95 ~1.1 ms); a time budget for builds and refits (learned cost, bounded fill budget, capped
oversized builds); variants warmed in the background and used once ready (compile wait 216 ->
~0 ms); the fade toward the game's mask while geometry is missing; trees classified as foliage
(staggered refits).

**Didn't work:** rebuilding the acceleration structure every frame (iteration 1); view-space
BLASes instanced with `view_now * inv_view_built` (loose, overlapping instance boxes while the
camera moves); keys by place (the model-constant translation is not stable for static draws: 10-13
"moved" misses a frame, twice the long frames of order keys); unbudgeted "load frames" (builds of
20+ ms).

**Open:** `miss_evicted` churn (1-4.5 a frame: eviction after 120 frames while moving); ~10 extra
frames over 30 ms per 130-s route versus the baseline; ray length tied to the game's cascade range
(cascade 3 reaches ~400 x 656 units; the 400-unit far rays are a guess); alpha-tested foliage not
handled (leaves cast solid-triangle shadows: untested); the look not yet judged by eye in play; M3
Pro (and other Apple9 GPUs) untested.

## Iteration 8: bounded fill budget, stable keys, fade-in, half-res default

**Live result of iteration 7** (traversal, 60 FPS fixed, 1440p MetalFX): full res 108 frames over
20 ms (baseline 14), GPU p95 20.92, trace avg 1.76 / p95 3.69; **half res** 38 frames over 20 ms,
p99 16.78, GPU p95 16.24, trace p95 0.96. The remaining long frames (150, 69-83 ms) are
build-heavy (BLAS max 22 ms) on "load frames" that ignored the budget. Misses per frame by fifth of
the route: 35, 50, 15, 63, 43. Cascades: `[0] 28.7 x 38.5; [1] 110.9 x 152.4; [2] 195.3 x 280.5;
[3] 401.0 x 656.1`.

Reading the iteration-7 CSV (`t7-rt.csv`): misses are almost all `deferred` for budget
(`over_budget` ~ `deferred`, `nopos` 2-3, fallbacks 0): about 2.4 builds (~11k tris) a frame fit
after the character/foliage refits (~100-130k tris), while 30-60 draws wait. Whether those are
the same objects under new keys was not measurable then; it is now (below).

### 1. No unbounded frames; fade instead of pop

- The "load frame" bypass is gone. While the cache fills (more than `BB_RT_FILL_MISSES` = 8
  misses in the previous frame) the budget is `BB_RT_FILL_MS` (4.0 ms) instead of
  `BB_RT_BUDGET_MS` (1.0); otherwise 1.0. CSV `load_frame` = 1 on fill frames.
- Oversized builds (one every `BB_RT_OVERSIZE_EVERY` = 8 frames) are capped at
  `BB_RT_OVERSIZE_MS` (6 ms estimated); bigger draws are never built (`too_large` column), so
  no single frame pays more than ~6 ms + the budget for builds.
- Fade: each frame the triangles of draws still without a BLAS are summed (`missing_tris`); the
  traced shadow's weight in the mask (`blend`, the replace blend colour) moves toward
  `1 - missing_tris / BB_RT_MISS_TRIS` (300k) by at most 1/15 per frame. 0 = the game's own
  cascade shadow, 1 = fully traced. So while an area streams in, the game's shadow shows and the
  traced one fades in over ~0.25 s instead of popping. (`BB_RT_SHADOW_MIN=1` mode is not faded.)

### 2. Why misses do not settle: reasons, and keys by place

New CSV columns, per frame, for each miss: `miss_new` (key never seen), `miss_waiting` (seen in an
earlier frame and still not built: budget backlog), `miss_evicted` (was cached, evicted),
`miss_moved` (the same mesh, i.e. the same `Motion::Draw`, is cached under another key: order or
place changed). Plus `too_large`.

Fix for the most likely key problem: the key's occurrence number (the n-th draw of the same mesh
in the frame) shifts when other copies are culled, so a static copy got a new key and was built
again. Static draws (no character skeleton) with model constants are now keyed by their **place**:
the model translation (rows 0-2 `.w` of the 416-byte constants, world space as read; the
classifier's vote found it static for static draws), quantised to 1/64 unit, plus a counter only
among copies at the same place. Skeleton draws keep the order. `BB_RT_KEY=order` = the old keys.
**Result: failed, so order keys are the default again** (`BB_RT_KEY=place` keeps this mode): the
translation changes for static draws (10-13 "moved" misses a frame against ~0.05 with order keys).
A prop moved by its model matrix (door, lift) gets a new key per position (built again, the old
one evicted after 120 frames): acceptable for the spike, visible as `miss_new` while it moves.

### 3. `BB_RT_SHADOW_SCALE` default 2

Half-resolution trace by default; `BB_RT_SHADOW_SCALE=1` for full res.

### 4. Ray length by distance

The cascades reach ~400 units (cascade 3, 401 x 656). Chosen: `BB_RT_SHADOW_RAY` 150 units near,
growing with view depth (`BB_RT_SHADOW_RAY_PER_DEPTH` = 1.0: a pixel 300 units away gets 300-unit
rays) up to `BB_RT_SHADOW_RAY_FAR` = 400 (cascade 3's short side). Far pixels are few, so the long
rays cost little; near pixels keep short rays. `BB_RT_SHADOW_RAY_FAR=0` = 150 everywhere.

### 5. Chunk merging

Skipped for now, as asked: decide after the full-res trace p95 with (1)-(2).

### Commands and CSV columns

```bash
P="BB_DATA_DIR=$PWD/out/macdata BB_GAME_DIR=/Users/markhall/Bloodborne/CUSA03173 BB_UPSCALER=metalfx BB_FRAME_STATS=1"
env $P BB_RT=1 BB_RT_SHADOWS=1 BB_RT_CSV=$PWD/out/rt8.csv bash run.sh                       # half res (default)
env $P BB_RT=1 BB_RT_SHADOWS=1 BB_RT_CSV=$PWD/out/rt8-full.csv BB_RT_SHADOW_SCALE=1 bash run.sh
env $P BB_RT=1 BB_RT_SHADOWS=1 BB_RT_CSV=$PWD/out/rt8-order.csv BB_RT_KEY=order bash run.sh  # old keys
```

Check: `miss_moved` + `miss_new` against `BB_RT_KEY=order` (if keys were the cause, they drop);
`miss_waiting` (budget backlog: should clear on fill frames); `blas_ms` max at most ~4 ms + one
oversized build (~6 ms); `too_large`; `blend` (near 1 in a settled area, dips while streaming);
`missing_tris`.

## Iteration 7: world-space structures, shorter shadow rays, oversized builds

**Live result of iteration 6** (traversal, 60 FPS fixed, 1440p MetalFX): frames over 20 ms 202 ->
176 (baseline 14), compile wait 216 -> 7 ms, `variant_compiles` 0; RT CSV: BLAS avg 0.59 (p95
1.24), TLAS 0.47, **trace avg 2.09, p95 5.98, max 9.2 ms** (0.5 ms standing). With
`BB_RT_SHADOW_SCALE=2`: 70 frames over 20 ms, p99 16.81, trace p95 2.09. So while moving the
trace is the cost.

### 1. World space (`BB_RT_SPACE`, default `world`)

Until now each BLAS was in the view space of the frame that built it and instanced with
`view_now * inv_view_built`. Standing still those are identities; moving, every instance
is rotated, so its TLAS box is the rotated BLAS box, loose and overlapping ~300-450 others,
and the trace walks many of them per ray. That fits "0.5 ms standing, 2-9 ms moving" and trace
time rising with instance count in the iteration-6 CSV.

Now the gather moves each vertex to world space with the inverse view of the frame whose
positions it reads (`GatherParams::to_world`); every TLAS instance has the identity transform,
and the trace makes its rays in view space as before (depth, normal, light) and moves origin and
direction to world space (`TraceParams::to_world` = this frame's inverse view; the camera check
measured view * inv_view = I to 1.8e-5). A cached static BLAS stays valid for any camera. Tested:
`rt-metal-test` gathers through a rotation + translation of 250 units and traces with the same
transform, and gets the view-space results (hard shadow centre/corner, primary distance).
`BB_RT_SPACE=view` = the old way, for A/B. Float precision at Bloodborne's world coordinates
(hundreds of units) is ~1e-4 units, far under the 0.02 ray bias.

### 2. Fewer, shorter rays

- Already skipped without a ray: sky (depth at the far plane) and pixels whose
  depth-derived normal faces away from the moon (N·L <= 0, written as shadowed).
- Ray length: new `BB_RT_SHADOW_RAY`, default **150** units (was 500; `BB_RT_SHADOW_MAX` still
  read). The game's cascade range is not known yet: `BB_RT_LOG_LIGHT=1` now prints once the
  cbSceneParam cascade block (floats 112-179, four matrices plus floats 176-179, which read "2,
  8, 15, 0" in the upscaler notes: maybe splits) with each cascade's ortho extent. If the last
  cascade covers e.g. 100 units, set the ray to about that.

### 3. Merging small static BLASes (not done)

Only if (1)+(2) leave trace p95 above ~1.5 ms. Plan: static entries (hits, no palette) that have
gone unchanged for N frames (e.g. 120) are grouped by world-space cell (e.g. 32-unit grid on
their bounds' centres); a cell with more than ~8 small entries gets one BLAS built from their
soups (one gather pass of the member draws, budgeted like a build); members drop out of the TLAS
while the chunk is valid; any member rebuilt, evicted or missing invalidates the chunk (members
return until it is rebuilt). With world space and identity transforms, a chunk needs no transform
either. Expected effect: instances ~400 -> ~100, tighter top-level tree; cost: memory for
duplicated geometry while chunks rebuild.

### 4. Budget: big draws never got in

From the iteration-6 traversal CSV (`t6-rt.csv`, split into tenths): `misses` stay at 9-48 a
frame and `deferred` 4-44 through the whole route, while only 55-75 % of the budget is used. The
learned `k` is 2.6-4.0 ns per unit (the bench's 1.4 was optimistic), so 1 ms is ~250-290k units =
~40k built triangles: a bigger draw can never fit and stayed missing (no shadow, positions
stored every frame for nothing). Now one build over the budget is allowed every
`BB_RT_OVERSIZE_EVERY` frames (default 8; `0` = never), counted in the new CSV column
`oversize`. The budget stays 1.0 ms (characters and refits fit in it); an oversized build of a
100k-triangle draw costs ~2-2.5 ms in its frame, at most every 8 frames.

### Commands

```bash
P="BB_DATA_DIR=$PWD/out/macdata BB_GAME_DIR=/Users/markhall/Bloodborne/CUSA03173 BB_UPSCALER=metalfx BB_FRAME_STATS=1"
env $P BB_RT=1 BB_RT_SHADOWS=1 BB_RT_LOG_LIGHT=1 BB_RT_CSV=$PWD/out/rt7.csv bash run.sh   # traversal
env $P BB_RT=1 BB_RT_SHADOWS=1 BB_RT_CSV=$PWD/out/rt7-view.csv BB_RT_SPACE=view bash run.sh # old space
env $P BB_RT=1 BB_RT_SHADOWS=1 BB_RT_CSV=$PWD/out/rt7-500.csv BB_RT_SHADOW_RAY=500 bash run.sh
env $P BB_RT=1 BB_RT_SHADOWS=1 BB_RT_CSV=$PWD/out/rt7-noover.csv BB_RT_OVERSIZE_EVERY=0 bash run.sh
```

## Iteration 6: per-frame CSV, time budget, no RT-triggered compile stalls

**Live result of iteration 5** (1440p MetalFX quality, GPU ms): Central stand baseline 10.68 /
10.66, `STAGES=0` 11.42 / 11.30 (+0.7), shadows 13.03 / 12.88 (+2.3); Dream stand baseline 10.94 /
11.02, shadows 13.55 / 13.47. Traversal benchmark (Central Yharnam, 60 FPS fixed): baseline GPU avg
11.01, p95 12.35, 14 frames over 20 ms; shadows avg 15.18, p95 23.17, 202 frames over 20 ms,
frame p99 33.3 ms, while the 5-s stats said BLAS+TLAS 0.69-1.44 ms.

Likely causes of the traversal gap (not measured yet; the CSV below separates them):
- **Compile stalls**: motion vertex shaders are never preloaded (they embed this session's buffer
  addresses), so every draw switching to its variant in play compiled it on first use, and the
  default `balanced` shader-compile mode waits up to 6 ms a frame for it (or skips the draw).
- **Build bursts**: misses built under a 250k-triangle budget (~2+ ms in one frame), and every
  character refit came on top with no limit tied to time.

### 1. `BB_RT_CSV=<path>`: one row per frame

`rt_frame,unix_ms,blas_ms,tlas_ms,trace_ms,built_tris,refit_tris,char_refit_tris,builds,refits,
misses,deferred,nopos,staggered,stale,over_budget,load_frame,instances,want,switches,
variant_compiles,warm_compiles,fallbacks,budget_units,units,k_ns_per_unit`

- `blas_ms` (builds + refits), `tlas_ms`, `trace_ms` (the moon-shadow trace): GPU time from
  the frame's timestamps; `-1` = not timed (all 40 timing slots busy), `0` = stage did not run.
  The gather kernel runs in the renderer's encoder and is not timed separately.
- `unix_ms`: wall clock when the frame's recording ended; to line up with the benchmark CSV,
  compare it with that file's `# started=` (Unix seconds) + `t_ms`. Rows can lag in the file
  by up to 120 frames (written once their timestamps resolve) and are flushed every 60 frames.
- `want` = draws given the vertex-only variant this frame, `switches` = how many of those did not
  have it last frame; `variant_compiles` = variants compiled because a draw wanted them
  (should be ~0 with warming), `warm_compiles` = compiled ahead in the background, `fallbacks` = a
  wanted variant not ready yet, so the baseline pipeline was used (no wait, no skipped draw).
- `units` / `budget_units`: budget used / available (see 2), `over_budget` = refits or builds
  pushed to a later frame, `load_frame` = 1 when the budget was ignored.

### 2. Time budget: `BB_RT_BUDGET_MS` (default 1.0)

Builds and refits share a per-frame budget in "units": a refit triangle = 1, a built triangle =
`BB_RT_BUILD_WEIGHT` (6.5, the build/refit ratio measured in `--bench`). Milliseconds per unit
(`k`) start at the bench value (1.4 ns) and follow the measured BLAS time of frames with more than
20k units (moving average; the CSV's `k_ns_per_unit`). Order within the frame: character refits,
other refits (foliage, palettes), misses, refreshes. A draw that does not fit waits (refits keep the
old BLAS, misses retry next frame). The budget is ignored only on a **load frame**: empty cache,
or more than half the frame's draws missing. A single draw larger than the whole budget (e.g. a
150k-tri build at 1 ms) is therefore only built on a load frame; watch `misses`/`deferred` for
draws that never get in. `BB_RT_BUDGET_MS=0` = the old triangle budgets (`BB_RT_BUILD_BUDGET`,
`BB_RT_REFIT_BUDGET`). The TLAS (~0.4-0.5 ms) is outside the budget.

### 3. No RT-triggered compiles in play

- **Warm** (`BB_RT_WARM`, default on): the first time a G-buffer baseline pipeline is used in the
  session (prepared or not), its vertex-only variant is selected once more and handed to the
  creation pool to compile in the background. This costs one extra selection (with a
  shader recompile on the GPU thread) per unique pipeline per session: CPU time at startup
  and in new areas, no GPU time.
- **Only when ready**: a draw the ray tracer wants takes its variant only if that pipeline is
  ready; otherwise this frame uses the baseline pipeline (counted as `fallbacks`) and the ray
  tracer keeps the old BLAS / retries next frame. A prepared variant still compiling is treated
  the same way.
- The binary archive cannot help here: motion vertex shaders embed the session's buffer
  addresses, so they are never stored or preloaded (`vk_pipeline_serialization.cpp`).

### 4. Half-resolution trace

`BB_RT_SHADOW_SCALE` already exists (1..4, default 1): the trace runs at 1/N per axis and the
mask pass's 3x3 depth-aware filter reads the low-resolution result per scene pixel. Not made a
default; measure `BB_RT_SHADOW_SCALE=2` (`trace_ms` in the CSV) and judge edges in a screenshot.

### Commands

```bash
P="BB_DATA_DIR=$PWD/out/macdata BB_GAME_DIR=/Users/markhall/Bloodborne/CUSA03173 BB_UPSCALER=metalfx BB_FRAME_STATS=1"
# traversal with the per-frame RT CSV (plus the usual BB_BENCHMARK=traversal setup)
env $P BB_RT=1 BB_RT_SHADOWS=1 BB_RT_LOG_REFITS=1 BB_RT_CSV=$PWD/out/rt-frames.csv bash run.sh
# A/B: no warming (iteration 5 behaviour for compiles), old triangle budgets, half-res trace
env $P BB_RT=1 BB_RT_SHADOWS=1 BB_RT_CSV=$PWD/out/rt-nowarm.csv BB_RT_WARM=0 bash run.sh
env $P BB_RT=1 BB_RT_SHADOWS=1 BB_RT_CSV=$PWD/out/rt-tribudget.csv BB_RT_BUDGET_MS=0 bash run.sh
env $P BB_RT=1 BB_RT_SHADOWS=1 BB_RT_CSV=$PWD/out/rt-half.csv BB_RT_SHADOW_SCALE=2 bash run.sh
```

## Iteration 5: baseline pipelines per draw, trees are not characters

**Live result of iteration 4** (Central throughput stand, 1440p MetalFX quality, GPU ms): baseline
10.59 / 10.66 / 10.60; `BB_RT=1 BB_RT_DEBUG=0 BB_RT_STAGES=0` 12.23 / 12.13; with
`BB_RT_OFF=0x1f BB_RT_CAP=default` 12.01 (~1.4 ms left with every switch off); `BB_RT_SHADOWS=1`
13.72 / 13.62 (BLAS+TLAS 0.84, trace 0.45, refit 196k tris: characters 168k). Hunter's Dream:
baseline 11.09 / 10.96, shadows 15.18 / 15.20 (refit 1.13M tris, of which "characters" 867k: the
largest were `vs 3eaa5555` single-instance skeleton draws of 75-99k tris, i.e. the trees).

### 1. The remaining ~1.4 ms: the vertex-only variant on every bone-palette draw

With `BB_RT=1`, object motion allocates its buffers, so `positions_address != 0` and pipeline
selection gave **every** draw with a bone palette (character skeletons and the ~1000 small
palettes of static map pieces) the motion variant (`motion_vectors = 2`: vertex shader with 4
atomic exchanges per vertex, a different pipeline from the baseline one), whatever the ray tracer
needed. The baseline has object motion off, so none of these exist there.

Now (`BB_RT_PERDRAW`, default on with positions-only and `BB_RT_CAPTURE=2`): pipeline selection
asks `RayTracing::WantsVariant(vs hash, index base, index count, instances)`; the answer comes from
a set the ray tracer publishes at each frame start (mutex-guarded `shared_ptr`, so the
draw-preparation workers can read it) from the previous frame's draws:

- a draw with no BLAS yet (miss, deferred, went without positions) wants positions;
- a changing draw (skeleton, or a palette that changed) wants them on its refit frame
  (`RefitDue` for the next frame: characters every frame, foliage every `BB_RT_FOLIAGE_EVERY`);
- a cached static draw wants them only when `BB_RT_REFRESH` is due;
- everything else (and every draw the ray tracer has never seen) gets **the exact baseline
  pipeline**.

So with `BB_RT_STAGES=0` (nothing built) the set is empty and every draw uses the baseline
pipeline. A new draw is seen once without positions and takes the variant the frame after (one
frame later into the BLAS cache). Capture frames are gone in this mode (`BB_RT_CAPTURE_EVERY` still
forces all). Switching a draw to its variant for the first time compiles that variant (cached
after; in the "skip" shader-compile mode the draw is skipped that one frame).

Object motion's per-frame work with no vectors: `ObjectMotion::OnFrameStart` no longer records its
`MotionHistory` order barrier when the previous frame stored nothing (the ray tracer's gather
orders its own reads). The params ring is only touched by draws that store. Still done per
frame on the CPU: the stream hash/index range/key of each G-buffer draw for `AddDraw`
(`BB_RT_OFF=0x4` removes it) and history bookkeeping; no GPU work.

**Old behaviour for A/B: `BB_RT_PERDRAW=0`** (variant on every bone-palette draw, capture frames,
barrier every frame).

### 2. Trees vs characters

The bone palette is in model space (the 416-byte model constants follow the camera, the palette
does not: docs/motion_vectors.md), so a walking character's palette root does not move either.
The signal used: the translation of the draw's **model constants** (the 416-byte stride-16 VS
buffer, rows 0-2 `.w`), read in the rasterizer for skeleton draws. Which space it is in (as read,
or camera-relative) is decided by vote: on frames where the camera moved, every tracked draw whose
translation stayed put in a space votes for it (static things dominate); the chosen space's
per-frame change is the draw's `d`. A single-instance skeleton draw is a **character** while `d`
exceeded `BB_RT_CHAR_EPS` (0.01) within the last `BB_RT_CHAR_HOLD` (90) frames (a new draw starts
as a character); everything else is **foliage**: refit every `BB_RT_FOLIAGE_EVERY` (now default
**4**) frames, staggered by key. A standing character turns into foliage after 1.5 s (its shadow
then lags up to 3 frames: invisible standing still) and back on its first step.

Overrides: `BB_RT_FOLIAGE_VS=3eaa5555[,..]` forces foliage, `BB_RT_CHARACTER_VS=...` forces
characters (vertex shader hash, low 32 bits, hex); `BB_RT_CLASSIFY=0` = iteration 4 (every
single-instance skeleton is a character). A skeleton draw without model constants stays a
character.

Verify with `BB_RT_LOG_REFITS=1`: each refit entry now reads
`vs 3eaa5555 98822 tris x1 skeleton 87 bones foliage d=0.000;`, and a second line gives the
skeleton draws per frame by class, the chosen space with its votes, and how many draws wanted
positions. If the trees show `CHARACTER` with large `d` (or everything shows `d=0`), the model
translation is not the signal (e.g. a projection matrix); use `BB_RT_FOLIAGE_VS=3eaa5555` and send
the line.

### 3. A/B commands (alternate runs; same prefix as before)

```bash
P="BB_DATA_DIR=$PWD/out/macdata BB_GAME_DIR=/Users/markhall/Bloodborne/CUSA03173 BB_UPSCALER=metalfx BB_FRAME_STATS=1"
env $P bash run.sh                                                   # baseline
env $P BB_RT=1 BB_RT_DEBUG=0 BB_RT_STAGES=0 bash run.sh              # goal: baseline +-0.2 ms
env $P BB_RT=1 BB_RT_DEBUG=0 BB_RT_STAGES=0 BB_RT_PERDRAW=0 bash run.sh   # iteration 4 (old)
env $P BB_RT=1 BB_RT_SHADOWS=1 BB_RT_LOG_REFITS=1 bash run.sh        # city and Dream
env $P BB_RT=1 BB_RT_SHADOWS=1 BB_RT_LOG_REFITS=1 BB_RT_CLASSIFY=0 bash run.sh  # old classes
```

## Iteration 4: the fixed overhead, bisect switches, staggered foliage refits

**Live result of iteration 3** (alternating runs; the baseline is ~10.5 ms, the first 7.08 was an
outlier): baseline 10.42 / 10.66 / 10.78 ms (95.5 / 93.6 / 92.4 FPS); `BB_RT=1 BB_RT_DEBUG=0
BB_RT_STAGES=0` 14.04 / 13.86 / 13.97 ms (`BB_RT_TIMING=0` no change); `BB_RT_SHADOWS=1` 14.24 /
14.33 ms (BLAS+TLAS 0.88, trace 0.45, positions for 52 draws, 0 % capture frames). Hunter's Dream:
baseline 10.69 vs shadows 17.83 ms (2.79M tris in 255 instances, refit 1.39M tris in 107 draws a
frame, BLAS 1.5 + TLAS 0.46, trace 0.6); shadows soft and clean in a screenshot.

### What BB_RT=1 changes with BB_RT_STAGES=0 (everything, from reading the code)

1. **Object motion is switched on at all.** The menu's object motion defaults to off
   (`bbport_settings.h`, and the benchmark ini does not set it), so the baseline has *no* object
   motion: no motion pipeline variants, no RGBA32F motion attachment (colour 7), no position
   stores, a compose pass without object vectors. `BB_RT=1` forced it on (`ObjectMotion`'s
   constructor): every pipeline with a bone palette got the motion variant (vertex stores +
   loads, a fragment output into a 16-byte-per-pixel attachment loaded and stored by every
   G-buffer pass that has such a draw), and with STAGES=0 every G-buffer pipeline did (item 2).
   This is also why the earlier `BB_OBJECT_MOTION_ALL=1` comparison measured nothing: without
   `BB_OBJECT_MOTION=1` object motion stays off and that variable has no effect.
2. **STAGES=0 made every frame a capture frame** (my bug): with BLAS builds off every miss was
   "deferred", deferrals request a capture frame, so all G-buffer pipelines took the motion
   variant and stored positions every frame. The STAGES=0 number was capture-everything, not
   the bare overhead. Fixed: with builds off nothing asks for positions or capture frames.
3. Object motion's capacities raised to 8M positions / 32768 draws (a 256 MB device-local
   positions buffer, an 8 MB host parameter ring; allocation and residency only, no per-frame
   GPU work).
4. Per draw on the CPU: stream hashing and `MotionCapable` for G-buffer draws without the
   variant, the index range lookup, `AddDraw` (cache lookup), `NoteGBufferTarget`.
5. Light-pass hook per light draw (~300 a frame): reads the fragment buffer sizes and the bound
   texture list; at the shadowed directional draw (shadows on) one `EndRendering` (the light
   accumulation pass splits once) and the mask detection (Objective-C texture properties).
6. Encoders: none with STAGES=0 (no gather, BLAS, TLAS or trace is recorded); `ComputeEncoder`'s
   new argument defaults to the old behaviour. Residency: the BLASes are separate allocations
   used through `useResource` on the trace encoder and the TLAS build (not in the queue's
   residency set); none exist with STAGES=0.
7. Timestamps (none recorded with STAGES=0; `BB_RT_TIMING=0` showed no difference).

**Best guess, and the fix:** item 1 (plus item 2 for the STAGES=0 run). The ray tracer only needs
positions, never vectors. Now, when the menu's object motion is off (`RayTracing::PositionsOnly`,
unless `BB_RT_VECTORS=1`), pipelines take a **vertex-only motion variant** (pipeline key
`motion_vectors = 2`: vertex stores, no fragment output, no motion attachment, no colour 7), object
motion stores only where the ray tracer asks (`AddDraw` true: misses, refits due, refreshes) and
never loads history. Standing still that is the ~52 draws that refit; everything else draws with
the baseline's pipelines. MetalFX sees exactly the baseline's motion (camera only). With the menu's
object motion on, behaviour is as in iteration 3 (vectors for bone-palette draws).

Expected: the STAGES=0 run close to the baseline (CPU work only); with shadows, about BLAS + TLAS +
trace + the stores of the refit draws. Needs a live run.

### Bisect switches (all with BB_RT=1)

| Switch | Turns off / changes |
| --- | --- |
| `BB_RT_OFF=0x1` | capture frames (no motion variant for draws without a bone palette, ever) |
| `BB_RT_OFF=0x2` | tracking of G-buffer draws without the motion variant (no key, no instance) |
| `BB_RT_OFF=0x4` | the rasterizer hands no draw to the ray tracer (no AddDraw / NoteGBufferTarget) |
| `BB_RT_OFF=0x8` | the light-pass hook (no game moon, no moon shadow, no light-pass split) |
| `BB_RT_OFF=0x10` | position stores requested by the ray tracer |
| `BB_RT_CAP=default` | object motion's original capacities (4M positions, 8192 draws) |
| `BB_RT_VECTORS=1` | iteration 3's full object motion (vectors, attachment) instead of positions only |
| `BB_RT_STAGES=n` | bit 1 BLAS builds/refits, 2 TLAS, 4 trace (as before; 0 no longer forces captures) |
| `BB_RT_TIMING=0` | no GPU timestamps |
| `BB_RT_CAPTURE=0/1` | iteration 2 capture (every draw every frame) / motion variant always, stores on demand |

Bits combine (`BB_RT_OFF=0x1f`). `BB_RT_OFF=0x1f BB_RT_STAGES=0 BB_RT_CAP=default` leaves only
object motion's construction (the positions buffer, the parameter ring and its frame-start
barrier) and the variant selection for bone-palette draws.

### Foliage refits (Hunter's Dream: 1.39M tris in 107 draws a frame)

Character-size skeletons (`BufferRole::Skeleton`, constant buffers of 640..16384 bytes) count as
"skinned"; wind-animated foliage is likely that (or a small palette changing every frame). Chosen:
draws that are **not characters** (a character = skeleton with one instance; everything else that
changes: small palettes, instanced skinned draws) are refit every `BB_RT_FOLIAGE_EVERY` frames
(default 2), staggered by their key so the load spreads evenly; in between they keep their last
BLAS (logged as `staggered`) and store no positions. Characters still refit every frame (their
shadows must follow the pose). If the Dream's foliage turns out to be single-instance skeletons,
the log will show it under `characters`: `BB_RT_LOG_REFITS=1` prints, with each stats line, the 8
largest refits of a frame (vertex shader hash, triangles, instances, skeleton or palette), which
settles it; a vertex-shader or triangle-count rule can follow. The stats line now splits refit
triangles into `characters` and `other`.

The MSL check failure in `build_macos.sh --test` on this worktree is explained:
`vk_pipeline_serialization.cpp` never preloads motion vertex shaders (they embed this session's
buffer addresses), and the RT runs stored hundreds of motion pipelines in this worktree's cache
(259 of 790 keys load now). Not a bug; delete `out/macdata/user/cache` to make the check pass.

## Iteration 3: no drain, capture on demand, the game's moon, live moon shadow

**Live result of iteration 2** (supervisor, same stand: 1440p output, MetalFX quality, scene
1708x960, uncapped; GPU ms = frame average from the benchmark CSV): baseline 101.6 FPS / 7.08
ms; `BB_OBJECT_MOTION_ALL=1` without RT 93.8 FPS / 10.60 ms (capturing every draw: +3.5 ms);
`BB_RT=1 BB_RT_DEBUG=0` 68.8 FPS / 14.53 ms with `BLAS+TLAS 0.94 ms (gather 0.05, BLAS 0.38,
TLAS 0.51)`, 2676887 tris in 463 instances, all hits, refit 223k tris/frame; `DEBUG=2` 64.8 FPS
/ 15.42 ms (trace 0.35 ms); `DEBUG=1` 46.5 FPS (trace 6.18 ms: primary rays through 463
overlapping instances, debug only). Camera check `1.76e-05`: the game's view / inverse view are
a true pair, the distance view lines up exactly with the raster. So about 3 ms of GPU time in
`DEBUG=0` was unaccounted for (14.53 - 10.60 - 0.94).

### 1. The ~3 ms: what it most likely was, and what changed

Iteration 2 ordered the gather with an **isolated write** (`e.ComputeEncoder(Access::Write)`, a
1-thread kernel). In mtl_order.h an isolated write gets *full barriers before and after*: the
sync encoder waited for every encoder in flight (the whole frame so far drained before it could
start), and every encoder opened after it waited for it as well (a second drain point at the
temporal upscaler, every frame). GPU timestamps on our own encoders only measure the encoders
themselves, so the bubbles around them never showed in `BLAS+TLAS`. The other difference to the
`BB_OBJECT_MOTION_ALL` run: twice the position capacity (8M vs 4M vertices) and our encoders
sampling timestamps (Metal notes that sampling can stop adjacent encoders overlapping).

Now: the gather runs **in the renderer's own compute encoder**, opened with `Access::Read` for
guest memory and `Access::Read` for object motion's class after an `OrderBarrier(MotionHistory)`
(new `motion` argument of `Encoder::ComputeEncoder`). That encoder waits only for the end of the
passes that stored positions (long finished at that point), takes an ordinary slot, and nothing
after it waits for it; our fence (and the tracked soup) orders the BLAS encoder after it. The
1-thread kernel is gone. No full barrier is left. When nothing needs gathering (standing still
with no refits) there is no gather encoder at all; BLAS/TLAS encoders on the same command buffer
only touch our own tracked resources.

Needs a live run to confirm. Bisect switches: `BB_RT_STAGES` (bit 1 BLAS builds/refits, 2 TLAS,
4 trace; `0` = capture and CPU work only), `BB_RT_TIMING=0` (no timestamp sampling),
`BB_RT_CAPTURE=0` (iteration 2's capture of every draw every frame).

### 2. Capture cost: positions only where needed

Before, every G-buffer pipeline took the object-motion variant and every draw stored its
positions every frame (as `BB_OBJECT_MOTION_ALL=1`). Now (`BB_RT_CAPTURE=2`, default):

- `RayTracing::AddDraw` returns whether the draw's positions are wanted this frame: a cache miss,
  a skinned draw (refit), a changed small palette (refit), a refresh. Cache hits of static draws
  get object motion's parameter 0 (no stores, no loads), exactly as without ray tracing.
- Pipelines take the motion variant only as they do without ray tracing (bone palettes) except on
  **capture frames** (`RayTracing::CaptureAll`, read by the pipeline cache): the frame after one
  where a draw wanted positions it did not have (a miss on a pipeline without the variant, or a
  deferred build), and every `BB_RT_CAPTURE_EVERY` frames if set. Draws without the variant still
  get their key and a TLAS instance (`PipelineCache::MotionCapable` marks them; the rasterizer
  hashes their streams like a motion draw's).
- Standing still: no capture frames; only skinned draws (and small skeletons while their palette
  changes) store positions, as in the baseline. While the cache fills (area change) frames are
  capture frames until every draw has a BLAS (~11 frames for 2.7M triangles at 250k a frame).
- `BB_RT_CAPTURE=1` keeps the variant on every G-buffer pipeline but stores only on demand (to
  split the attachment bandwidth from the vertex stores in an A/B).

What MetalFX loses: nothing compared with no ray tracing (static draws have always had camera
motion only, skinned and moving-palette draws keep their object motion). Compared with
`BB_OBJECT_MOTION_ALL` it loses object motion on static draws, where it equals camera motion
anyway, and on props that move without a bone palette (doors, lifts), which the baseline also
lacks. The log's `positions stored for N draws` and `% capture frames` show it working.

### 3. The game's moon direction

> **Corrected 2026-12-27 (owner's report, FINDINGS "moon shadows at the owner's spot"):** on the
> Mac the shadowed draw's `cbLight` is all zero when it is recorded; set 0 of whatever 288-byte
> buffer came last was a point light's view-space position (moon-coloured street lamps, the
> character's lamp). The moon now comes from the scene constants (`cbSceneParam` floats 80-82,
> world space, checked against the game's cascade matrices: `MoonFromSceneParams`). The
> description below is the first version, kept for the history.

`Rasterizer::Draw` hands every light accumulation draw (vertex shader `GXLightAcc.vpo`,
`8747a367`, as on the PC) to `RayTracing::OnLightDraw` before its pass: its fragment constant
buffers (size, guest data) and its bound textures. A buffer whose size is a multiple of 288 (not
864) is `cbLight` (225 `LightSetParam` sets of 288 bytes live); float4 `[0]` of set
`BB_RT_LIGHT_SET` (0, the moon in the PC tracer's runs) is the world-space direction toward the
light (dotted with the world normal), rotated into view space with `CameraMotion::CurrentView`
for every trace that frame (also the debug view 2). `BB_RT_LIGHT_NEGATE=1` flips it if the
shadows fall toward the moon; without a light draw this frame (or `BB_RT_LIGHT_GAME=0`) the
`BB_RT_LIGHT_DIR` / `BB_RT_LIGHT_WORLD` fallback is used. `BB_RT_LOG_LIGHT=1` logs each light
pixel shader once (hash, buffer sizes, textures with size / format / usage, `gbuffer` marks)
and the moon's world/view direction and colour every 300 frames. The log's `game light N%`
says how often the game's direction was available.

### 4. The live moon shadow (`BB_RT_SHADOWS=1`)

> **Corrected 2026-12-27:** the ambient light draw (`3fe9e964`) binds `cbSceneParam` too and
> comes first; its 1x1 RGBA16F target was taken as the mask. The shadowed draw is now the one
> with `cbLight` and the scene constants (or `BB_RT_LIGHT_PS`), and the mask must be
> screen-sized.

The shadowed directional draw is recognised by its 864-byte `cbSceneParam` (only the shadowed
variant binds it), or by `BB_RT_LIGHT_PS` (default `d92266b9`, the PC hash of
`DDirLightShadowed1`). Before its render pass:

1. `Build` runs there (cache decisions, gather, BLAS, TLAS) instead of at the upscaler.
2. Among the draw's textures: the depth (a depth format) and the shadow mask: the colour render
   target with a blue channel that no G-buffer pass wrote this frame (G-buffer targets are noted
   at every motion-capable draw). `BB_RT_SHADOW_MASK=n` picks texture n of the draw by hand
   (indices as `BB_RT_LOG_LIGHT=1` prints them). A one-time line gives the mask and depth found.
3. `rt_trace` mode 3: per pixel `BB_RT_SHADOW_RAYS` (2) rays toward the moon spread over its disc
   (`BB_RT_SHADOW_DISC`, 1.5 degrees across; Vogel spiral rotated by interleaved gradient noise
   per pixel and frame), visibility = fraction unblocked, at 1/`BB_RT_SHADOW_SCALE` resolution.
4. `rt_mask`: a fullscreen render pass into the mask that writes **blue only** (`.z`, the cascade
   shadow `DDirLightShadowed1` reads; `.x` SSAO and `.w` untouched), through a 3x3 filter that
   stays on the pixel's surface (neighbours whose view depth differs by more than
   `BB_RT_SHADOW_DEPTH_TOL`, 2 %, are left out). The game's cascade value is replaced
   (`BB_RT_SHADOW_STRENGTH` blends, by the blend colour), or with `BB_RT_SHADOW_MIN=1` the
   darker of both is kept. MetalFX then accumulates the noise temporally, as the stock shadow.

Timing: the trace is the `trace` ms of the log (the first trace of the frame; the mask pass is
not timed separately). The synthetic bench puts 2 rays at about 2x one hard ray.

### 5. Live toggle

**F10** (in the GPU process window, `gpu/shim/window.cpp`, consumed before the overlay and the
game; unbound in the default controls) flips `RayTracing::ToggleShadows`; the next frame logs
`Ray tracing: shadows on` / `off`. Off keeps everything current (capture, BLAS, TLAS every frame)
and skips only the trace and the mask write, so switching is instant and the A/B differs by the
trace alone. On Mac keyboards F10 needs fn unless "Use F1, F2, etc. keys as standard function
keys" is set. The ⌘, overlay can drive the same switch later: `Vulkan::RayTracing::SetShadows`
/ `ShadowsOn` (atomics, any thread; e.g. a checkbox in `gpu/shim/bbport_overlay.cpp`).

New variables (iteration 3): `BB_RT_SHADOWS`, `BB_RT_SHADOW_RAYS` (2), `BB_RT_SHADOW_DISC`
(1.5), `BB_RT_SHADOW_SCALE` (1), `BB_RT_SHADOW_DEPTH_TOL` (0.02), `BB_RT_SHADOW_STRENGTH` (1),
`BB_RT_SHADOW_MIN`, `BB_RT_SHADOW_MASK`, `BB_RT_LIGHT_SET` (0), `BB_RT_LIGHT_PS` (`0xd92266b9`),
`BB_RT_LIGHT_NEGATE`, `BB_RT_LIGHT_GAME` (`0` = environment light), `BB_RT_LOG_LIGHT`,
`BB_RT_CAPTURE` (2), `BB_RT_CAPTURE_EVERY` (0), `BB_RT_STAGES` (7), `BB_RT_TIMING` (`0` off).
`BB_RT_DEBUG` now defaults to 0 when `BB_RT_SHADOWS=1` (else 2).

Log line (every ~5 s, per-frame averages): `Ray tracing: N tris in N TLAS instances (N draws, N
skipped, N deferred, N without positions); cache N entries (N MB), N hits, N misses, N stale,
rebuilt N tris (N builds), refit N tris (N), N refreshed, N evicted, N failed; positions stored
for N draws, N% capture frames; BLAS+TLAS X ms (BLAS X, TLAS X), trace X ms; moon shadow N% of
frames, game light N%; ...` (the gather now runs in the renderer's encoder and is not timed: 0.05
ms live in iteration 2).

Gaps added in iteration 3: the mask is found by elimination (verify with `BB_RT_LOG_LIGHT=1`);
the light set is assumed to be 0 for every pixel (the game picks it per pixel from the G-buffer
alpha); a pipeline prepared by a worker thread may use the previous frame's capture choice
(harmless: a later capture frame); the bb-rt worktree's own pipeline cache now fails
`build_macos.sh --test`'s MSL check (219 of 451 stored keys load; the same binary passes on the
main checkout's cache), so delete `out/macdata/user/cache` there or check against another cache.

## Iteration 2: BLAS cache, refits, render-pass composite

**Live result of iteration 1** (supervisor, benchmark throughput stand, Central Yharnam start,
2560x1440 output, MetalFX quality, scene 1708x960, uncapped): baseline 101.6 FPS, GPU 7.08
ms/frame; `BB_RT=1 BB_RT_DEBUG=1` 23.5 FPS with `2676887 tris in 463 draws (14 skipped, 0
dropped), gather+build 31.47 ms, trace 0.55 ms; gather 0.50 + build 30.97`. The per-frame full
build is the whole cost; the trace is cheap. The debug view was not visible: the scene colour at
the hook is RGBA8Unorm (format 70) with usage ShaderRead | RenderTarget (5), not shader-writable.

What changed:

1. **Composite**: the R16F trace result goes into the scene colour through a fullscreen-triangle
   render pass (`rt_fs_vertex` / `rt_composite`, RGB write mask so the alpha the post reads is
   kept): view 1 blends `(grey | dark blue, 0.5)` over (src alpha / one minus src alpha), view 2
   multiplies (dst * src, 0.35 where shadowed). One pipeline pair per colour pixel format, made
   at first use. Still before the upscaler.
2. **BLAS cache** (after the PC tracer's `rt_blas_cache.h`): each accepted draw is keyed by
   object motion's identity (`Motion::Draw`: vertex shader hash, vertex streams, index address,
   index topology hash, index count, instances, first instance, vertex range) plus its
   occurrence in the frame. Its BLAS is built once, in the view space of the frame that built it
   (gathered from that frame's positions), and kept with that frame's `inv_view`. Every frame
   each draw with a BLAS becomes one TLAS instance with transform `view_now * inv_view_built`
   (`RtSpike::InstanceTransform`, packed as `MTLPackedFloat4x3`); the trace kernel uses an
   `instance_acceleration_structure` and `intersector<instancing>`.
   - **World space**: I kept the BLAS in its build view and compose with the game's own pair
     (`CameraMotion::CurrentView` world->view, `CurrentInvView` view->world from the scene
     constants, offsets 8 and 180), as the PC tracer does; camera motion vectors already depend
     on that pair (`previous.view * current.inv_view`). The first traced frame logs
     `Ray tracing: camera check: |view * inv_view - I| max X` to confirm it is a true inverse.
     Gathering straight into world space would be the same maths with `inv_view` applied in the
     gather; no reason to prefer it for the spike.
   - **Updates**: draws with a character-size bone palette (`skinned`, the rasterizer's
     `BufferRole::Skeleton`) and draws whose small bone palette hash changed are *refit* in place
     (`MTLAccelerationStructureUsageRefit`, `refitAccelerationStructure:... destination:nil`),
     about 7x cheaper than a build on this GPU; a draw seen changing for the first time gets one
     refittable rebuild. Non-skinned moving props are not detected (no probe; see gaps);
     `BB_RT_REFRESH=N` rebuilds cached BLASes older than N frames with the budget left.
   - **Budget**: new BLAS builds are capped at `BB_RT_BUILD_BUDGET` triangles per frame (250k;
     the first build of a frame always goes); misses past it are deferred (no instance this
     frame, retried next frame), changed draws past it keep their old BLAS (`stale`). Refits have
     their own budget (`BB_RT_REFIT_BUDGET`, 2M). Each build/refit gets its own range of one
     scratch buffer (`BB_RT_SCRATCH_MB`, 256).
   - **Pool / eviction**: one `MTLAccelerationStructure` per entry, sized exactly; entries unused
     for `BB_RT_EVICT_FRAMES` (120) are evicted, and least recently used ones when the pool
     passes `BB_RT_BLAS_MB` (1536). Replaced and evicted BLASes are released 10 frames later
     (the draw-slot ring waits for the GPU 8 frames back, command buffers do not retain).
   - **Order per frame** (one scheduler command at the upscaler): sync kernel + fence (only when
     something is gathered), gather of the rebuilt/refit draws, one BLAS encoder (builds +
     refits), one TLAS encoder (fast build, up to 8192 instances, sized once), trace (with
     `useResource` on every instanced BLAS), composite render pass.
3. **Log** every ~5 s (per-frame averages):

   `Ray tracing: N tris in N TLAS instances (N draws, N skipped, N deferred); cache N entries
   (N MB), N hits, N misses, N stale, rebuilt N tris (N builds), refit N tris (N), N refreshed,
   N evicted, N failed; BLAS+TLAS X ms (gather X, BLAS X, TLAS X), trace X ms; N frames (N timed),
   N without geometry`

   `BLAS+TLAS` = gather + BLAS encoder + TLAS encoder GPU time (timestamps at each encoder's start
   and end); `trace` excludes the composite pass.

Expected standing still on the stand: cache hits for the static world (~450 draws), refits for
the characters only, a TLAS of ~460 instances. Synthetic costs on this M4 Max (`out/rt-metal-test
--bench`, random triangles): refit 0.7 ms per 0.5M triangles, 1.4 ms per 1M; build 4.6 ms per
0.5M, 9.2 ms per 1M. So ~1.5 ms needs the refit triangles per frame under ~1M and no builds; the
first seconds in an area fill the cache at 250k triangles a frame (~11 frames for 2.7M).

New variables (iteration 2): `BB_RT_BUILD_BUDGET` (250000), `BB_RT_REFIT_BUDGET` (2097152),
`BB_RT_REFRESH` (0 = off), `BB_RT_EVICT_FRAMES` (120), `BB_RT_SCRATCH_MB` (256), `BB_RT_BLAS_MB`
(1536). `BB_RT_TRIANGLES` (4M) now caps only the triangles gathered in one frame (rebuilt + refit
draws); draws bigger than it are skipped.

## What was built (iteration 1; the build, blend and log are superseded above)

Per frame, only while `BB_RT=1` and the device can trace:

1. **Device check** (`RayTracing` constructor, `renderer_metal/mtl_ray_tracing.mm`):
   `supportsRaytracing` and `MTLGPUFamilyApple9` (M3 or newer, hardware RT). Otherwise one line
   `Ray tracing: off (<reason>)`. On: `Ray tracing: on (<GPU>; debug view N, scale 1/N, N
   triangles: soup X MB, acceleration structure X MB, scratch X MB; light ...)`. Also off (with a
   line) when object motion is off, i.e. with no upscaler selected.
2. **Capture**: with ray tracing active every motion-capable G-buffer draw (5+ colour targets,
   depth, VS-only pipeline: `vk_pipeline_cache.cpp` `motion_possible`) gets the motion variant and
   stores its clip positions, as `BB_OBJECT_MOTION_ALL=1` (no skeleton gate). The object-motion
   menu setting is not needed, but an upscaler is (object motion is gated on it). Capacities grow
   under RT: 32768 draw parameters and `BB_RT_POSITIONS` (8M) vertices per frame.
3. **Draw list** (`RayTracing::AddDraw`, called in `Rasterizer::DrawRecord` right after
   `ObjectMotion::PrepareDraw`): triangle lists with a store base become 40-byte records
   (index GPU address, first soup triangle, triangles per instance, store base, index -> slot
   bias, vertices, instances, flags) in a host-visible ring (8 frames x 32768 records).
   Other topologies and draws without stored positions are counted as skipped; draws that would
   pass `BB_RT_TRIANGLES` are dropped (counted in triangles).
4. **Trace** (`RayTracing::Trace`, called from `TemporalUpscaler::Run` and `RunScaled` right
   before `CameraMotion::RecordMotion`, i.e. at the scene-finished/post-not-started point the PC
   tracer also used): one scheduler command that
   - opens the renderer's compute encoder as an isolated write (`Encoder::ComputeEncoder
     (Access::Write)`: full fence barrier after every earlier encoder, mtl_order.h) and runs a
     1-thread kernel that updates our `MTLFence`; this orders us after the G-buffer passes'
     vertex stores into the untracked positions buffer;
   - gather encoder (waits on the fence; `useResource` on the frame's index buffers): one thread
     per soup triangle, binary search for the draw, index -> slot -> clip -> view; rejected
     triangles (restart marker, slot out of range, non-finite) become NaN = inactive;
   - acceleration-structure encoder: one `MTLPrimitiveAccelerationStructure` over the frame's
     triangle count (PreferFastBuild; AS and scratch sized once from the capacity; all our
     buffers hazard-tracked, so gather -> build -> trace order themselves);
   - trace encoder (MSL `intersector<>`, `primitive_acceleration_structure`): `rt_trace` writes an
     R16F result at scene size / `BB_RT_SCALE`, then `rt_blend` composites it into the scene
     colour (when it is a shader-writable 2D colour texture; else one log line and the trace
     still runs for timing).
   Kernels are MSL source compiled at startup (`renderer_metal/mtl_ray_tracing_shaders.h`,
   safe math so the NaN/finite tests are not folded); no SPIRV-Cross.
5. **Timing**: GPU timestamps at the start/end of the gather, build and trace encoders
   (`Metal::TimestampBuffer`, pass descriptors' sample buffer attachments), resolved when the
   command buffer's completion handler marked the frame done; ticks -> ns with
   `TimestampBuffer::Correlate`. Every ~5 s one line (averages per traced frame):

   `Ray tracing: N tris in N draws (N skipped, N dropped), gather+build X.XX ms, trace X.XX ms;
   gather X + build Y, N frames (N timed), skipped: N not triangle lists, N without positions;
   N frames without geometry`

   `trace` includes the blend. Not included: the GPU bubble of the isolation barrier (the
   renderer's queue drains up to our sync kernel), which shows up only in the frame time.

### Debug views

- `BB_RT_DEBUG=1`: primary rays from the camera; grey = `exp(-hit distance / BB_RT_RANGE)`, dark
  blue = miss, blended 50 % over the scene colour (before the upscaler). Edges must sit on the
  rasterised edges; a vertically mirrored image means the clip y convention is the other way
  round (try `BB_RT_FLIP_Y=1`).
- `BB_RT_DEBUG=2` (default): per pixel, view position from the scene depth (as
  `camera_motion.comp`), normal from depth differences (the neighbour with the smaller depth step
  on each axis), origin offset `BB_RT_BIAS * (1 + 0.01 z)` along it, one any-hit shadow ray toward
  the light up to `BB_RT_SHADOW_MAX`; shadowed (or facing away) pixels are multiplied by 0.35.
- `BB_RT_DEBUG=0`: gather + build only (build cost without a trace).

## Environment variables

**0.8 (release-0.8, Task 3):** the ray tracer is now the product. It is created on every Apple9
GPU; `ray_tracing=auto|on|off` in bbport.ini (or `BB_RT=1/0`) sets whether the shadows start on,
`ray_tracing_quality=low|medium|high` picks the trace scale, rays and build budget
(`QualityFor`), and F10 / the overlay flip them live (the scene stays built while off).
`BB_RT_SHADOWS` is gone (shadows = the on/off state). Removed spike switches: `BB_RT_OFF`,
`BB_RT_KEY`, `BB_RT_SPACE` (world space only), `BB_RT_STAGES`, `BB_RT_DEBUG=2` (only `0`/`1`
remain; `1` shows while the shadows are on), `BB_RT_LIGHT_DIR`/`_WORLD`/`_SET`/`_PS`/`_NEGATE`/
`_GAME`. `BB_RT_SHADOW_SCALE`, `BB_RT_SHADOW_RAYS` and `BB_RT_BUDGET_MS` now override the quality
table when set. The CSV gained a `live` column. The table below is the spike's.

| Variable | Default | Meaning |
| --- | --- | --- |
| `BB_RT` | unset | `1` turns the spike on. Needs an upscaler (object motion). |
| `BB_RT_FORCE` | unset | `1` runs on a GPU without Apple9 (M1/M2: Metal RT without hardware support). |
| `BB_RT_DEBUG` | `2` | `0` build only, `1` primary-ray distance view, `2` shadow-ray view. |
| `BB_RT_SCALE` | `1` | Trace at 1/N resolution (1..4), upsampled nearest in the blend. |
| `BB_RT_TRIANGLES` | `4194304` | Soup / acceleration-structure capacity (triangles per frame). |
| `BB_RT_POSITIONS` | `8388608` | Object motion's position capacity per frame while RT is on. |
| `BB_RT_LIGHT_DIR` | `0.25,0.9,0.35` | Direction to the light in **view space** (x right, y up, z forward), normalised. |
| `BB_RT_LIGHT_WORLD` | unset | Direction to the light in **world space**; rotated by the game's view matrix each frame (`CameraMotion::CurrentView`). Overrides `BB_RT_LIGHT_DIR`. Axis convention of the game's world unverified (try `0,1,0` first). |
| `BB_RT_RANGE` | `50` | Distance scale of view 1 (view-space units). |
| `BB_RT_BIAS` | `0.02` | Shadow-ray origin offset along the estimated normal (grows 1 % per unit of depth). |
| `BB_RT_SHADOW_MAX` | `150` | Shadow-ray length (see `BB_RT_SHADOW_RAY`). |
| `BB_RT_FLIP_Y` | unset | `1` mirrors the gathered geometry vertically (if view 1 is upside down). |
| `BB_RT_CSV` | unset | Path: one CSV row per frame (GPU ms per stage, triangles, budget, variant events). |
| `BB_RT_BUDGET_MS` | `1.0` | Build + refit time budget per frame (`0`: triangle budgets). |
| `BB_RT_BUILD_WEIGHT` | `6.5` | Cost of a built triangle in refit triangles. |
| `BB_RT_WARM` | on | `0`: no background compile of motion variants (compiled on first want). |
| `BB_RT_SPACE` | `world` | `view`: BLASes in the building frame's view space, instanced with view_now * inv_view_built. |
| `BB_RT_SHADOW_RAY` | `150` | Shadow-ray length (world units; `BB_RT_SHADOW_MAX` is the old name). |
| `BB_RT_OVERSIZE_EVERY` | `8` | One build over the time budget per N frames (`0`: never). |
| `BB_RT_FILL_MS` / `BB_RT_FILL_MISSES` | `4.0` / `8` | Budget while more than N misses were outstanding last frame. |
| `BB_RT_OVERSIZE_MS` | `6.0` | Largest estimated single build; bigger draws are never built. |
| `BB_RT_MISS_TRIS` | `300000` | Missing triangles at which the traced shadow is faded out to the game's mask. |
| `BB_RT_SHADOW_RAY_FAR` / `_PER_DEPTH` | `400` / `1.0` | Ray length grows with view depth up to this (0: fixed). |
| `BB_RT_KEY` | order | `place`: static draws keyed by model translation (iteration 8; unstable, worse). |
| `BB_RT_SHADOW_SCALE` | `2` | Moon-shadow trace at 1/N resolution (`1`: full). |
| `BB_RT_PERDRAW` | on | `0`: iteration 4's selection (motion variant on every bone-palette draw, capture frames). |
| `BB_RT_FOLIAGE_EVERY` | `4` | Refit cadence of non-character changing draws (staggered). |
| `BB_RT_CLASSIFY` | on | `0`: every single-instance skeleton draw is a character. |
| `BB_RT_CHAR_EPS` / `BB_RT_CHAR_HOLD` | `0.01` / `90` | Model translation change per frame that counts as moving; frames a mover stays a character. |
| `BB_RT_FOLIAGE_VS` / `BB_RT_CHARACTER_VS` | unset | Hex vertex shader hashes (comma list) forced to a class. |
| `BB_RT_LOG_REFITS` | unset | `1`: largest refits (bones, class, `d`) and the classification line every 5 s. |

## Where the hooks are

- `gpu/shadps4/video_core/renderer_metal/mtl_ray_tracing.{h,mm}`: the spike (resources, per-frame
  records, scheduler command, timings, log).
- `gpu/shadps4/video_core/renderer_metal/mtl_ray_tracing_shaders.h`: MSL kernels and records.
- `renderer_vulkan/vk_rasterizer.{h,cpp}`: construction before `ObjectMotion`, `OnFrameStart` at
  the display pass, `AddDraw` after `PrepareDraw`, no skeleton gate while RT is active.
- `renderer_vulkan/vk_pipeline_cache.cpp`: motion variant for every motion-capable draw.
- `renderer_vulkan/vk_object_motion.{h,cpp}`: capacities from `RayTracing::*PerFrame`, menu
  setting bypassed under RT, `LastParam()` (CPU copy of the parameter just written).
- `renderer_vulkan/vk_camera_motion.h`: `HasCamera`, `CurrentProjection`, `CurrentView`.
- `renderer_vulkan/vk_temporal_upscaler.cpp`: `Trace` in `Run` and `RunScaled`.
- `tests/test_rt_metal.mm` (`out/rt-metal-test`, also in `build_macos.sh --test`): the kernels on
  plain Metal with a hand-built frame (16-bit indices with bias and a restart marker, a
  non-indexed instanced draw): soup vs CPU clip -> view, primary-ray distances, shadow and blend,
  timestamp sampling on build/compute encoders. `out/rt-metal-test --bench`: synthetic build and
  trace cost.

## First numbers (synthetic, `out/rt-metal-test --bench`, M4 Max, macOS 27)

Random small triangles spread over the view volume (not the game's geometry), PreferFastBuild,
shadow view at 2560x1440 against a depth plane, GPU time per command buffer, medians of 7:

| Triangles | Build | AS / scratch | Shadow trace 1440p |
| --- | --- | --- | --- |
| 0.5M | 4.5 ms | 44 / 22 MB | 0.7 ms |
| 1M | 8.9 ms | 92 / 45 MB | 1.2 ms |
| 2M | 20.4 ms | 184 / 91 MB | 1.2 ms |
| 4M | 44.6 ms | 369 / 181 MB | 1.5 ms |

So the trace is cheap; a full rebuild of the whole frame every frame is not (roughly 9-11 ms
per million triangles). If the game's frames carry ~1M+ G-buffer triangles, phase 2 needs the PC
tracer's BLAS cache (per-mesh BLAS reused across frames + a per-frame TLAS, or refits), not a
per-frame soup. The live log gives the real triangle counts and times.

## Known gaps (spike)

- BLAS cache: moving objects without a bone palette (doors, lifts, vertex animation, buffers
  rewritten in place) keep their first BLAS: the PC tracer's per-instance probe (compare a few
  vertices with the stored fingerprint) is not ported; `BB_RT_REFRESH` is the blunt fallback.
  Draw-order swaps between equal keys also go unnoticed.
- A skinned draw over the refit budget, or a changed draw over the build budget, keeps its
  stale BLAS for that frame; deferred misses are missing from the TLAS for a few frames.
- One `MTLAccelerationStructure` allocation per new BLAS (no heap, no compaction).
- Only on-screen geometry of the frame's G-buffer draws: shadows of off-screen occluders
  (behind the camera, outside the frustum) are missing and pop with the camera.
- Tessellated draws (the city's ground), strips/fans and indirect draws are not gathered
  (non-VS-only pipelines are not motion-capable; strips are counted as skipped).
- No alpha test in the tracer. Since 0.8 Task 7, draws whose pixel shader discards are traced under
  their own instance mask, and where only they block a shadow ray the pixel keeps the game's
  cascade shadow (no card-shaped shadows; see FINDINGS 2026-12-27 "Ray tracing 0.8").
- Draw capacity 32768 per frame; position capacity 8M vertices; whole draws are dropped past
  `BB_RT_TRIANGLES`.
- Memory at the defaults: soup 151 MB + AS ~370 MB + scratch ~180 MB + positions 256 MB.
- More pipeline variants compile on first sight (every G-buffer draw takes the motion variant):
  expect extra stutter at first.
- The gather reads index buffers by GPU address after the frame's draws; uploads of the next
  frame are not ordered after it (low risk, unhandled).
- The blend writes the scene colour before the upscaler: temporal upscalers smear the debug
  view in motion. Judge alignment standing still.
- The trace runs only where the temporal upscaler runs (`Run`/`RunScaled`); frames without it
  log `no frame traced in 5 s`.

## Test commands (for the supervisor; watchdogs as usual)

Builds: `bash build_macos.sh` (both sides) or `bash build_macos.sh --test` (with tests).
Isolated data dir in this worktree (scratch saves only, never the real save):

```bash
cd /Users/markhall/Developer/GitHub/bb-rt
mkdir -p out/macdata/user        # seed with a scratch save snapshot as usual
cp ../bloodborne_mac_port/out/macdata/bench-metalfx-quality.ini out/macdata/bbport.ini  # upscaler=metalfx

# 0. Baseline: no "Ray tracing:" line, unchanged frame times.
BB_DATA_DIR=$PWD/out/macdata BB_GAME_DIR=/Users/markhall/Bloodborne/CUSA03173 \
  BB_FRAME_STATS=1 bash run.sh

# 1. Moon shadow, live A/B with F10 (fn+F10 on Mac keyboards); log the light draws once.
BB_DATA_DIR=$PWD/out/macdata BB_GAME_DIR=/Users/markhall/Bloodborne/CUSA03173 \
  BB_UPSCALER=metalfx BB_RT=1 BB_RT_SHADOWS=1 BB_RT_LOG_LIGHT=1 BB_FRAME_STATS=1 bash run.sh
#    cost of the acceleration structures alone: start with the shadows off (F10 turns them on)
#    or BB_RT_STAGES=3; capture/CPU only: BB_RT_STAGES=0; no timestamps: BB_RT_TIMING=0;
#    iteration 2's capture: BB_RT_CAPTURE=0; softer/cheaper: BB_RT_SHADOW_RAYS=1|4,
#    BB_RT_SHADOW_SCALE=2; keep the game's cascades too: BB_RT_SHADOW_MIN=1;
#    shadows toward the moon instead of away: BB_RT_LIGHT_NEGATE=1

# 2. Debug views (as before): distance (1) or hard shadow toward the game's moon (2).
BB_DATA_DIR=$PWD/out/macdata BB_GAME_DIR=/Users/markhall/Bloodborne/CUSA03173 \
  BB_UPSCALER=metalfx BB_RT=1 BB_RT_DEBUG=2 BB_FRAME_STATS=1 bash run.sh
#    build cost only, no trace: BB_RT_DEBUG=0

# run.sh prints to stdout: tee it, then
#   grep "Ray tracing:\|Object motion:\|Frame stats" <log>
```

What to look for: the `Ray tracing: on (...)` and `camera check` lines; every ~5 s the stats line
(`BLAS+TLAS` and `trace` ms, hits/misses/refits; let it settle ~1 s after load, the cache fills at
the build budget); FPS with and without `BB_RT`; view 1 edges on the rasterised edges, no
vertical mirror (else `BB_RT_FLIP_Y=1`) and no swimming of static geometry when turning (a wrong
instance transform); a `debug view not composited` line means the scene colour is not a render
target (timings still valid).

## Phase 2 notes (written before iteration 3, which builds the moon direction and the mask replacement)

- **Projection** is already the game's (CameraMotion reads the 864-byte scene constants:
  `proj = (m[52], m[57], m[62], m[63])`), not an env var. The gather assumes `clip.w = view z`
  and no off-centre terms (true for the camera_motion maths); view 1 verifies it.
- **Moon direction from the game**: the PC tracer parses the directional light sets
  (`LightSetParam`, 288-byte sets, 225 of them in a 64800-byte `cbLight`) bound on the
  `DDirLightShadowed1` light draw (PC: pixel shader `d92266b9`); float4 `[0]` of a set is the
  world-space light direction (dotted with the world-space G-buffer normal), `[1]` its colour;
  the pixel picks its set by `int(gbuffer.a * 255)`, the moon is set 0 in their runs. Here it
  would be read in `Rasterizer::BindResources` for that draw (identify it by
  `pipeline->GetStage(Fragment).pgm_hash`, like `upscaler->OnDraw` uses the VS hash) and rotated
  into view space with `CameraMotion::CurrentView` (the `BB_RT_LIGHT_WORLD` path already does the
  rotation).
- **Replacing the stock shadow**: the game's moon shadow is a screen-space cascade mask
  (`GXScreenSpaceCascadedShadow_{PCF4,PCF9,Soft}`, combined with SSAO by
  `GXRend_CompositeShadowMask`); `DDirLightShadowed1` samples it as `g_ShadowTexture`: `.x` SSAO,
  cascade shadow `.z * mix(1, .w, FC_ShadowColor)` (`FC_ShadowColor` at `cbSceneParam + 304`),
  applied to light 1's diffuse only. Phase 2 would write the traced visibility into the mask's
  `.z` (keep `.x`) right before the `DDirLightShadowed1` draw: a rasterizer hook on that draw
  (before its fragment images are bound), building the AS earlier than the upscaler (the G-buffer
  is complete at the light pass). The PC tracer's lessons: off-screen canopy vanishes from the AS
  (they kept the game's mask by default for that reason), alpha-tested cards need an any-hit
  alpha test, and a soft moon cone plus temporal filtering hides the per-frame noise.

## After merging master (2026-12-27, release-0.8)

Merged `spike-rt-metal` into master e19d438 (online play) with no conflicts.
`build_macos.sh --test`: all suites pass, including `rt-metal-test` (MSL cache check on a fresh cache).
Traversal (scratch harness, `BB_RT=1 BB_RT_SHADOWS=1`, 7816 frames):

| run | frames >20 ms | GPU avg ms | GPU p95 ms |
| --- | --- | --- | --- |
| iteration 8, order keys, RT (reference) | 24 | 13.56 | 17.84 |
| iteration 8 baseline (reference) | 14 | 11.01 | 12.35 |
| merged, RT | 17 | 9.56 | 12.91 |
| merged, baseline | 7 | 8.20 | 11.72 |

Both merged runs are faster than the reference (the Mac was in a different state); the RT cost over
baseline (+1.4 ms avg, +1.2 ms p95) is smaller than in the spike (+2.5 / +5.5). No regression from the merge.

## Persistent scene (0.8 Task 5, 2026-12-27)

The game draws only what the camera sees, but shadows come from behind it too. Cache entries not
drawn this frame now stay in the TLAS when `RtCachePolicy::KeepInTlas` (`mtl_rt_cache_policy.h`,
pure, tested in `rt-metal-test`) says so: static (not a character: off-screen poses are stale;
swaying foliage counts as static), drawn within the last 1800 frames (30 s at 60), within 200
world units of the camera (the inverse view's translation) measured to the entry's world-space
bounds centre, and drawn since the last area change. They go in as built (world space, identity
transform, no refit), nearest first if the 8192-instance TLAS is full. The bounds come from the
gather kernel (per-draw atomic min/max on order-preserving uints, one set per SIMD group when the
group gathers one draw) and are read back once the GPU has finished that frame.

Eviction: not kept and unused for 120 frames (`BB_RT_EVICT_FRAMES`); under pool pressure in the
policy's order (previous area, then not kept, then kept; oldest first, then farthest) down to the
cap minus 1/16, never an entry drawn this frame (a pre-pass marks this frame's hits first). Pool
cap = min(768 MiB, 4% of physical memory) (`BB_RT_BLAS_MB` still overrides; 0.8: 1536 MiB, and idle
entries stay until the pool passes 3/4 of the cap, FINDINGS 2026-12-27). Area change: more than
60% of at least 32 drawn keys never seen before (not within 60 frames of the last one), or no
G-buffer draws for more than 30 frames (a loading screen). Debug knobs: `BB_RT_KEEP_RADIUS`,
`BB_RT_KEEP_FRAMES`. CSV columns `kept_offscreen`, `pool_mib`, `area_change`.

Traversal (scratch harness, RT on by itself on the M4 Max, 7816 frames; t3 = Task 3, t4tog = Task 4
with 91 live toggles):

| run | >20 ms | >30 ms | GPU avg | GPU p95 | TLAS ms | trace ms avg/p95 | misses | miss_evicted |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| t3 | 32 | 31 | 9.76 | 12.00 | 0.49 | 0.63 / 1.40 | 44,396 | 27,828 |
| t4tog | 14 | 14 | 9.62 | 12.13 | 0.53 | 0.66 / 1.16 | 26,988 | 13,856 |
| t5 (this) | 18 | 18 | 10.08 | 14.01 | 0.76 | 0.94 / 2.38 | 24,645 | 10,571 |

Kept off screen: 1,038 average, 1,538 max (by fifth of the route 527 / 960 / 1,284 / 1,284 /
1,133); the pool reaches the 768 MiB cap (max 768.0) and holds there. Misses per frame by fifth
6.0 / 3.7 / 1.3 / 1.2 / 3.0 (t3: 7.0 / 5.8 / 3.5 / 4.5 / 6.8), miss_evicted 0.35 / 2.0 / 0.79 /
1.1 / 2.3 (t3: 1.2 / 3.9 / 2.3 / 4.2 / 5.6). One area change, at RT frame 30 (the loading screen
before the save is in; the route itself has no loading screen and the 60% rule never fired on
it). The cost: TLAS +0.27 ms and trace +0.31 ms on average from ~3.4x the instances (backlog,
Performance). Single runs; Task 8 does alternating A/Bs.

**Shadow-reach test (fix, same day).** An undrawn entry is now kept in the TLAS only if its shadow
can reach the view: its world box swept away from the moon by `BB_RT_SHADOW_RAY_FAR` (400) must not
lie wholly outside any of the 6 frustum planes (`RtCachePolicy::CanShadowView`, conservative
AABB-vs-plane; far plane 4000 view units; no moon seen lately: nothing off screen kept). Near
entries failing it stay cached (not evicted early) for when the camera turns. The distance is now to
the nearest point of the box, not its centre.

| run | >20 ms | >30 ms | GPU avg | GPU p95 | TLAS ms | trace ms avg/p95 | kept avg/max | misses | miss_evicted |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| t5 | 18 | 18 | 10.08 | 14.01 | 0.76 | 0.94 / 2.38 | 1,038 / 1,538 | 24,645 | 10,571 |
| t5b (shadow test) | 39 | 36 | 10.40 | 13.76 | 0.70 | 1.01 / 2.41 | 634 / 1,382 | 36,879 | 16,239 |

The test drops ~40% of the kept instances, but the trace cost does not fall: the dropped entries are
the ones shadow rays never reached anyway, and the cost is in the kept ones that do lie on the shadow
paths. Misses rose (the nearest-point distance retains more entries, so the pool sits at its cap
with more of them); >20 ms frames and GPU avg moved the wrong way in this single run, which looks
like route noise as much as the change. Needs alternating A/Bs (Task 8).

**Duplicates, a cap, and the verdict (same day).** Coordinator A/Bs at 682bc42 (radius 0 vs 200,
two pairs) showed +4 ms GPU p95 and 10+ extra frames over 30 ms with persistence on. Two more
filters: a kept candidate that duplicates a drawn entry (world-box IoU >= 0.5: another LOD or an
old occurrence at the same place; `RtCachePolicy::OverlapsDrawn`, found through a 16-unit grid of
the drawn boxes, since IoU >= 0.5 needs the candidate's centre inside the drawn box) is dropped
(CSV `kept_overlap`), and at most `BB_RT_KEEP_MAX` (128) of the nearest are kept. Alternating
A/Bs, off = `BB_RT_KEEP_RADIUS=0`, on = 200:

| pass | >30 ms | >20 ms | GPU avg / p95 | trace avg / p95 | TLAS | kept avg / max | overlap avg / max | misses | miss_evicted |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| off1 | 15 | 17 | 10.20 / 12.83 | 0.65 / 1.41 | 0.54 | 18 / 84 | 1 / 30 | 5.15 | 3.02 |
| on1 | 28 | 32 | 10.76 / 13.32 | 0.87 / 2.04 | 0.57 | 121 / 128 | 83 / 203 | 5.11 | 1.92 |
| off2 | 31 | 31 | 12.84 / 15.60 | 0.70 / 1.51 | 0.52 | 26 / 86 | 3 / 31 | 6.43 | 3.72 |
| on2 | 54 | 54 | 12.43 / 16.11 | 0.79 / 2.06 | 0.51 | 108 / 128 | 53 / 194 | 3.29 | 1.28 |

About 40% of the candidates duplicated a drawn entry (the coordinator's guess was right). GPU p95
on - off: +0.49 and +0.51 ms (within the +1 ms acceptance); frames over 30 ms: +13 and +23 (average
+18, acceptance +5): not met. The spikes are GPU frames of 20-70 ms whose RT stages (BLAS + TLAS +
trace) are only ~2.6 ms, so their cause is not clear from these CSVs. "off" still kept ~20
entries: with the distance to the nearest point of the box, radius 0 kept boxes the camera stood
inside. Fixed: radius 0 now keeps nothing. **Persistence is off by default** (`DefaultKeepRadius`
0); `BB_RT_KEEP_RADIUS=200` turns it on. The code stays.
