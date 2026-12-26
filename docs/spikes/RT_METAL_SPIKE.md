# Spike: hardware ray tracing in the native Metal renderer (throwaway)

Branch `spike-rt-metal`. Question: are ray-traced moon shadows affordable at 60 FPS on Apple M3+
GPUs? Everything is behind `BB_RT=1`; with it unset nothing changes (no allocation, no pass, the
same object-motion selection and capacities).

The approach follows Joao vitor alves' Vulkan path tracer for the Windows port (GPL-2.0,
github.com/Joaovitor404silva/bloodborne-pc-path-tracing: `rt/rt_geometry.h`, `rt_gather.comp`):
gather the frame's G-buffer triangles from the clip positions object motion already stores,
convert clip -> view as `(x / xs, y / ys, w)`, one acceleration structure per frame, a debug
view whose edges must sit on the rasterised edges. The Metal side is our own.

## Iteration 2 (current): BLAS cache, refits, render-pass composite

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
| `BB_RT_SHADOW_MAX` | `500` | Shadow-ray length. |
| `BB_RT_FLIP_Y` | unset | `1` mirrors the gathered geometry vertically (if view 1 is upside down). |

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
- Everything is opaque: alpha-tested foliage casts card-shaped shadows.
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

# 1. Alignment: grey distance view blended over the scene (stand still to judge edges).
BB_DATA_DIR=$PWD/out/macdata BB_GAME_DIR=/Users/markhall/Bloodborne/CUSA03173 \
  BB_UPSCALER=metalfx BB_RT=1 BB_RT_DEBUG=1 BB_FRAME_STATS=1 bash run.sh

# 2. Shadows toward a fixed view-space light (default high, slightly right/ahead).
BB_DATA_DIR=$PWD/out/macdata BB_GAME_DIR=/Users/markhall/Bloodborne/CUSA03173 \
  BB_UPSCALER=metalfx BB_RT=1 BB_RT_DEBUG=2 BB_FRAME_STATS=1 bash run.sh
#    world-fixed light instead (shadows stay put when turning): add BB_RT_LIGHT_WORLD=0,1,0
#    half-resolution trace: add BB_RT_SCALE=2; build cost only: BB_RT_DEBUG=0

# run.sh prints to stdout: tee it, then
#   grep "Ray tracing:\|Object motion:\|Frame stats" <log>
```

What to look for: the `Ray tracing: on (...)` and `camera check` lines; every ~5 s the stats line
(`BLAS+TLAS` and `trace` ms, hits/misses/refits; let it settle ~1 s after load, the cache fills at
the build budget); FPS with and without `BB_RT`; view 1 edges on the rasterised edges, no
vertical mirror (else `BB_RT_FLIP_Y=1`) and no swimming of static geometry when turning (a wrong
instance transform); a `debug view not composited` line means the scene colour is not a render
target (timings still valid).

## Phase 2 notes (not built)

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
