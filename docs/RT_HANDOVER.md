# Ray tracing 0.8: handover (2026-12-27)

Read this first when picking up the ray tracing work. Then read the design
(`docs/superpowers/specs/2026-12-26-ray-tracing-0.8-design.md`), the plan
(`docs/superpowers/plans/2026-12-27-ray-tracing-0.8.md`), `docs/FINDINGS.md` (sections
"Ray tracing 0.8" and the owner-fix rounds of 2026-12-27) and the Ray tracing items in
`docs/MACOS_BACKLOG.md`.

## 2026-12-28 update

- **The flashing in motion is fixed** (0b9b664): the traced shadow's weight no longer follows the
  missing triangles (`RtFade`: a ramp in once per area). FINDINGS "2026-12-28".
- **`tools/rt_flicker/`** records the game window during a pad replay and finds flashes and pops;
  use the mask view (`BB_RT_DEBUG=4`). Look at the frames before believing a number.
- Measured and dropped: single-traversal shadow rays (slower), default-quality builds (no
  effect), keeping every caster (trace 5 / 14.5 ms avg / p95 on the route).
- **Accumulation over frames** (`rt_accumulate`, 2aac3ab) and **ambient occlusion** (traced at the
  game's occlusion composite draw `a291c498`, multiplied into its SSAO texture's red channel) are
  in. FINDINGS "the trace over frames, and ray-traced ambient occlusion" and "where the game's
  lights take occlusion from".
- `tools/rt_flicker/run.sh` (like `run.sh`) rebuilds before each run: do not edit sources while
  runs are queued.
- **Shadows for the game's local lights** (7adece7; `rt_lights`, written into the SSAO texture's
  red before the frame's first local-light draw). FINDINGS "the game's local lights".
- **The traced moon shadow is combined with the game's, not put in its place** (2026-12-28,
  owner's report of the scene lighting up while standing): the mask gets min(game, traced);
  `BB_RT_SHADOW_MIN=0` is the old replace. The game's mask holds shadows from casters the traced
  scene never saw. And kept casters no longer leave 1800 frames after they were drawn: only
  frames in view yet undrawn count (`unseen_frames`). FINDINGS "the whole scene lit up while
  standing". The renderer test runs its older cases in replace mode (`SetShadowMin(false)`).
- **Lamp shadows are cast by actors only** (2026-12-28, the owner's carriage that went dark
  with the camera): a skinned draw that has moved from its place (`Track::walked`, mask bit
  `RtMaskActor`). Scenery and props do not block a local light: the lamps sit inside them.
  `BB_RT_LIGHTS_STATIC=1` = the first version; `BB_RT_LIGHTS_REACH_MIN` / `_MAX` leave lights
  out by reach (debug). FINDINGS "the carriage that went dark". The owner's rule for all of
  this: an effect that flickers with the camera does not ship. A traced effect may add to the
  game's lighting where the traced scene is sure, and must not take the game's light away on
  what it happens to hold.
- **Screenshots of a test run:** capture the game window by id (`screencapture -l`), not a
  screen region: the owner may have other windows in front.
- **Quality levels are a ladder now:** Low = moon only; Medium = moon + ambient occlusion +
  local-light shadows at half resolution; High = the same at full resolution; one moon ray
  everywhere. The quality table further down this file is the old one. Costs: FINDINGS "what
  each ray-traced effect costs on the route". A larger kept set (512, 1024) was measured and
  dropped.
- **Reflections and bounce light were built and are off** (`BB_RT_REFLECT=1` fill / `2`
  replace, `BB_RT_GI=1`; in no quality level). The game has its own screen-space reflections
  (the ambient draw's image 6), and traced ones with only a lit-scene copy for the hit colour
  are no better; one bounce of diffuse light is about 5 % of the game's diffuse light: right
  and not visible. FINDINGS "the game's own reflections, traced reflections and bounce light".
  Better reflections need the material at the hit and geometry that was never drawn.
- The late-frame skip is relative now (over 1.3 x the usual interval between frame starts): the
  fixed 17.5 ms fired on a quarter of steady 60 FPS frames and left moving things a frame old.
  FINDINGS "the late-frame skip fired on a quarter of steady frames".
- Debug tools: `BB_RT_DEBUG=9` + `BB_RT_VIEW_TEX=...` shows any input texture of a light draw
  (or `bounce`); `BB_RT_AB=<ao|lights|reflect|gi>:<frames>` switches an effect within one run.
  Route replays do not land on the same place at different frame rates: compare within a run.

## Where things are

- **Branch:** `release-0.8` in the worktree `/Users/markhall/Developer/GitHub/bb-rt`, cut from master
  e19d438 (0.7.0 with online play). About 51 commits ahead of master, head c6982e3.
  **Local only: not pushed, not tagged.** Never push or tag without the owner.
- **Test app:** `/Users/markhall/Developer/GitHub/bb-rt/Bloodborne.app` symlinks to the `out/` binaries.
  Launch it with `open -n …/bb-rt/Bloodborne.app`, otherwise macOS may bring up
  `/Applications/Bloodborne.app`, which is the old 0.5.17. About shows 0.7.0-NN-g…, because 0.8 is not tagged.
- **Progress record (git-ignored, local):** `.superpowers/sdd/2026-12-27-ray-tracing-0.8/`
  - `progress.md`: the ledger, with every task, ruling (A–Y) and deferred minor;
  - `task-N-brief.md` / `task-N-report.md`;
  - `owner-fix-report.md`: owner-fix rounds 1–5 and fix rounds 1–2, with numbers;
  - `review-*.diff`.
- **Evidence:** `out/rt-owner-spot/` (round1 … round5, fix1, fix2) holds screenshots,
  contact sheets and CSVs.
- **Owner's save copy for tests:** `out/macdata-owner-spot-20261227` (savedata + bbport.ini), at
  the spot the owner reported. Snapshots are in `out/save-snapshots/`. The owner's real save in
  `~/Library/Application Support/Bloodborne` was only read: never test against it.

## What 0.8 is

Ray-traced moonlight shadows in the native Metal renderer, on M3 and newer (Apple9 GPU family).
It is the only ray-traced effect.

- **Architecture:** the arm64 GPU host (bbgpu-host) captures the game's draws and builds one
  BLAS per object, kept in a cache. It rebuilds the TLAS every frame, traces a half-resolution
  shadow mask from the G-buffer depth toward the moon, and writes it into the game's
  shadow mask before the moonlight pass.
  - Characters (skinned) are refit every frame.
  - BLAS building has a per-frame time budget.
  - New geometry fades in.
  - Frames that are already late skip new work (`BB_RT_SKIP_LATE`).
- **Moon direction:** the world-space moon comes from the scene constants (cbSceneParam floats
  80–82). It must agree with cascade 0 (|cos| ≥ 0.99). With no valid moon, the game's own mask is
  left alone.
- **Where the trace goes:** into the shadowed draw's mask (pixel shader d92266b9), never into the
  1x1 ambient target (3fe9e964).
- **Alpha-tested draws** (fragment discard or `DB_SHADER_CONTROL.KILL_ENABLE`: foliage, grass
  cards, fences) are in the TLAS under `RtMaskAlpha`. Pixels shadowed only by them keep the
  game's cascade shadow.
- **Persistent scene:** casters off screen stay in the TLAS while their moon-direction shadow sweep
  can reach the visible receivers. The cap is 256, ranked by screen coverage with a total,
  deterministic order (coverage, then "kept last frame", then draw group, then distance, then the
  full key). The receivers bound resets on an area change or a camera jump of more than 50 units.
  - Defaults: `DefaultKeepRadius` 200, `DefaultKeepMax` 256.
  - Environment overrides: `BB_RT_KEEP_RADIUS`, `BB_RT_KEEP_MAX`, `BB_RT_KEEP_FRAMES`.
- **Settings:**
  - bbport.ini `ray_tracing=auto|on|off` and `ray_tracing_quality=low|medium|high` (default and
    unknown values: low); the environment variable `BB_RT`.
  - bbport.ini `ray_tracing_ao` and `ray_tracing_lights` = `auto|on|off` (ambient occlusion, the
    lamps' shadows): auto follows the level (`BbSettings::ResolveRtEffect`), on/off hold at any
    level; `ray_tracing_ao_strength` 0-1 (0.80). All live. Picking a level in the launcher or the
    overlay sets both switches back to auto, so a level is always what its hint says.
    `BB_RT_AO`, `BB_RT_LIGHTS`, `BB_RT_AO_STRENGTH` go over the settings.
  - Auto turns it on only on Pro/Max/Ultra chips; base M3/M4 are offered it but start off, and M1/M2 have it greyed out.
  - F10 and the ⌘, overlay toggle it live. The on/off state is not saved; the quality, the two
    switches and the strength are (overlay Ray tracing card, launcher Ray tracing section).
  - The launcher has a Ray tracing section under Effects.
- **Quality table (scale, rays, budget ms, occlusion, local lights):** low {2,1,0.75,off,off}, medium {2,1,1.0,on,on}, high {1,1,1.5,on,on}.
- **Code:**
  - `gpu/shadps4/video_core/renderer_metal/mtl_ray_tracing.{mm,h}`
  - `mtl_ray_tracing_shaders.h`
  - `mtl_rt_cache_policy.h` (pure, unit-tested functions)
  - `vk_rasterizer.cpp` (KILL_ENABLE classification)
  - `gpu/shim/bbport_rt_support.h` and `bbport_settings.cpp`
  - launcher `GameSettings.swift`
  - tests in `tests/test_rt_metal.mm` (rt-metal-test, rt-renderer-test)
- **Diagnostics:**
  - `BB_RT_CSV`: per-frame columns including omitted, kept, kept_churn, unbounded, build_us and skipped_late. The missing-caster columns need `BB_RT_WATCH_BOX`.
  - `BB_RT_DEBUG` views 3–7.

## History in one paragraph

Tasks 1–7 of the plan were done with a review per task. Task 8's performance sign-off was
voided (Ruling U): the trace result never reached the image.

The owner's first play test found three faults:
- the "moon" was a point light in view space;
- the trace went to a 1x1 target;
- all visible shadows were the game's.

Owner-fix rounds 1–3 fixed these and passed review. Round 2 also stopped grass cards from
counting as solid casters.

The owner's re-test found shadows popping when the camera turned, because off-screen casters
were dropped. Keeping every possible caster removed the pops but cost about 1,100 frames over
30 ms on the route. Round 5 traced that cost to the size of the kept set (about 1,000 entries,
5–8 M triangles, mostly distinct geometry). It capped the set at 256 by shadow coverage, which
passes every cost gate and fixes the reported door and sandbag pop. Fix rounds 1–2 made the cap
deterministic and the receivers bound safe after cuts.

## Latest numbers (M4 Max, Medium, Central Yharnam route, `out/benchmark`)

| | Keep 256 (default) | Keep off | RT off |
|---|---|---|---|
| Frames over 30 ms (round 5 pairs, alternated) | 16 / 34 | 23 / 54 | 8 / 10 |
| Fix round 1 pair (single) | 41 | 30 | – |
| GPU p95 (ms) | 17.4–18.5 | 17.8–18.2 | ~13.4 |
| blas_ms max (ms) | 4.3–4.7 | 4.4 | – |

At the owner's spot, during a 360° turn, casters are still left out: 336 on average, 799 at most.
These are the low-coverage ones, so small pops on distant objects may remain. The cap
trade-off curve is in FINDINGS (512 → 108 / 384 omitted but 84 frames over 30 ms, single run).

## Owner decisions (2026-12-27)

- **All objects cast shadows** (the full caster set, not only the game's). This is already the case
  for drawn and kept casters. Alpha-tested casters still use the game's shadow until 0.8.1.
- **Default quality Low.** Done 2026-12-28 (`BbSettings::RtDefaultQuality`, the launcher's
  `GameSettings`, the tests). An ini that already says `ray_tracing_quality=medium` keeps it: the
  launcher wrote the key on every save, so the owner's own ini still says medium.
- **Reflections and bounce light stay as experiments** (owner, 2026-12-28): off, environment
  variables only, not removed.
- **0.8 ships as a full release** once it's good enough. Still ask before tagging, and release with
  `-R Wooloomooloo2/bloodborne_mac_port`.
- **0.8.1 = ray-traced ambient occlusion + leaf and grass shadows** (alpha test at the hit UV); see
  the backlog.
- The persistent scene is on by default for M3 Pro and up; F10 toggles it.

## Next steps, in order

1. **Owner play test** of the current build (c6982e3) at the owner's spot and after loading
   screens. If pops remain, the next options are a near-plane clip for ScreenCoverage (better
   ranking among the ties; backlog) or a cap of 512 (costs stutter).
2. ~~Default quality Low~~ and the settings for ambient occlusion and lamp shadows: done
   2026-12-28.
3. **Re-run the Task 8 performance sign-off** with the real trace: alternating RT off/on route
   runs at Low and Medium, plus the throughput stand. Update README "Coming in 0.8", FINDINGS and
   the launcher's High hint (minor deferred: High is not for 60 FPS traversal).
4. **Final whole-branch review** (most capable model, master..release-0.8). Triage the deferred
   minors in the ledger, for example:
   - IdleEvictions allocations;
   - ShadowRay double traversal;
   - dithered fades;
   - the setBlendColor leftover;
   - no refit for skinned meshes on skipped frames;
   - pause-gap skips;
   - FINDINGS "twice" → 3–4.6x;
   - README "don't stutter" wording;
   - kill_enable field name;
   - debug-view hygiene;
   - known_ps_seen never resets;
   - skipping the build when there is no moon;
   - the remaining Task 2–6 minors.
5. Delete the `.superpowers/sdd/…` workspace once the review is clean, then finish the branch: merge
   into master, after asking the owner.
6. Release: ask the owner, tag `mac-v0.8.0`, and let CI build; fix the release title, notes and Latest flag by hand.

## Rules that bit before

- Run `pgrep -fl bb-rt` before any build: never build under a running game, and never kill a
  game you didn't start.
- Every game run uses `BB_GPU_WATCHDOG_MS=3000` plus an outer `kill -KILL` watchdog. A Metal hang
  once crashed the Mac.
- Never send signals to guest threads. Never attach lldb or debugserver to the Rosetta game and kill it.
- Tests run with a scratch `BB_DATA_DIR` and `online=0`.
- After game runs, `build_macos.sh --test` can fail the MSL pipeline-cache check: delete
  `out/macdata/user/cache` first.
- Performance comparisons use alternating runs. Single runs on the route vary by ±20 frames over 30 ms.
- The owner's iOS Simulator may be running: leave it alone, and note it in measurements.
- `gpu/third_party/fsr-vulkan` shows a submodule change that isn't ours: never commit it.
- Commits end with the Co-Authored-By and Claude-Session trailers.
