# Ray tracing 0.8 (moon shadows) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Ship 0.8.0 with ray-traced moonlight shadows in the native Metal renderer on M3+ Macs: on by default on Pro/Max/Ultra chips, switched in the launcher, toggled live with F10 and the ⌘, overlay, with a persistent scene so objects behind the player still cast shadows.

**Architecture:** The spike's `Vulkan::RayTracing` (gpu/shadps4/video_core/renderer_metal/mtl_ray_tracing.{h,mm}) becomes the product: a per-object BLAS cache fed by the rasterizer, a TLAS per frame, a half-resolution shadow trace written into the game's shadow mask before its moonlight pass. Settings flow like every other graphics option: bbport.ini → `BbSettings` atomics (gpu/shim/bbport_settings.*) → read live by the renderer, the overlay and F10; the launcher writes the ini. Spike-only switches (bisect bits, place keys, view space, CSV-only paths) are removed or kept as `BB_RT_*` debug overrides.

**Tech Stack:** C++20 / Objective-C++ (Metal, MSL intersection queries), SDL3 (keys), Dear ImGui (overlay), Swift/SwiftUI (launcher), bash test runners.

**Spec:** `docs/superpowers/specs/2026-12-26-ray-tracing-0.8-design.md` (approved 2026-12-27). Spike results: `docs/spikes/RT_METAL_SPIKE.md`.

**Scope:** Goal 1 (moon shadows) plus goal 4 (launcher + live toggle) and the hybrid persistent scene. Goal 2 (ray-traced AO, one-bounce light, reflections) gets its own plan after 0.8.0; nothing here may block it (keep the scene/TLAS usable by other trace passes).

## Global Constraints

- Metal renderer only (`renderer=metal`); with the MoltenVK renderer the option is greyed with the reason.
- Apple9 GPU family (M3+) required; M1/M2: option shown greyed with the reason "needs an M3 or newer".
- Default: on for M3 Pro, M3 Max and newer Pro/Max/Ultra chips; off (player can opt in) on base M3/M4-class chips; not offered before M3.
- Live toggle: F10 in game plus an entry in the ⌘, overlay; the launcher option sets the starting state.
- Toggling is instant: the scene stays cached while off (no rebuild on turn-on).
- No frame over 30 ms caused by ray tracing (builds within a per-frame time budget, never unbounded).
- No popping: while geometry is missing the traced shadow blends toward the game's own mask (spike iteration 8 fade).
- Any acceleration-structure or pipeline failure turns RT off for the session with one log line, never a crash.
- Memory: the BLAS pool stays well under 1 GB on 18 GB Macs (spike used ~1.5 GB on 48 GB).
- Every game run in tests uses `BB_GPU_WATCHDOG_MS=3000` plus an outer `kill -KILL` watchdog; never against the user's save (scratch `BB_DATA_DIR`).
- No builds while a game from the worktree runs (`pgrep -f bb-rt` first).
- Purely visual: stays on in online play.
- GPL-2 code adapted from the PC tracers is credited in the file header and README.
- Don't commit the `gpu/third_party/fsr-vulkan` submodule change. Commits end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Review Focus

1. **Turning RT off and on repeatedly mid-play** (F10 spam, overlay clicks): expect no leak growth, no hitch over 30 ms, and the game's own shadows exactly restored while off. Test in Task 4.
2. **Loading screens and fast travel** (lamp → Dream → lamp): the cache must not keep the old area's objects past the memory cap, and must not show the old area's shadows in the new one. Test in Task 5.
3. **Chips with unknown names** (future "Apple M6 Pro", "Apple M5", a VM's "Apple Paravirtual device"): Pro/Max/Ultra in the name → on; Apple9 without those → off but offered; not Apple9 → not offered. Test in Task 2.
4. **Settings from an older bbport.ini** (no `ray_tracing` key) and hand-edited bad values (`ray_tracing=yes`): fall back to `auto`, never crash, and keep the line on rewrite. Test in Task 2.
5. **RT on with an upscaler off or with a resolution change live** (output_res changed in the overlay): the half-res mask textures are re-created at the new size; no stale-size reads. Test in Task 4.

---

### Task 1: Branch release-0.8 from master and bring the spike over

**Files:**
- Branch `release-0.8` from `origin/master` (e19d438, includes online play) in worktree `/Users/markhall/Developer/GitHub/bb-rt`.
- Merge `spike-rt-metal` (a1be51e and the plan commit) into it.

**Interfaces:**
- Produces: a building branch with the spike behaviour unchanged (`BB_RT=1 BB_RT_SHADOWS=1`).

- [ ] **Step 1:** `git -C ../bb-rt switch -c release-0.8 origin/master && git merge --no-ff spike-rt-metal`. Resolve conflicts keeping both sides (master's online-play changes and the spike's renderer hooks). Expected conflict areas: `build_macos.sh`, `gpu/shim/window.cpp`, `vk_rasterizer.cpp`.
- [ ] **Step 2:** `pgrep -f bb-rt` (expect nothing), delete `out/macdata/user/cache`, then `bash build_macos.sh --test`. Expected: all suites pass including `rt-metal-test` (the MSL cache check passes on a fresh cache).
- [ ] **Step 3:** Traversal run with the scratch harness (`rttrav.sh`, `BB_RT=1 BB_RT_SHADOWS=1`): numbers within noise of spike iteration 8 with order keys (GPU p95 ≈ 17.8 ms, >20 ms frames ≈ 24). Record in `docs/spikes/RT_METAL_SPIKE.md` under "After merging master".
- [ ] **Step 4:** Commit the merge (message "0.8: start from master with the ray tracing spike").

### Task 2: Settings and chip classification

**Files:**
- Modify: `gpu/shim/bbport_settings.h`, `gpu/shim/bbport_settings.cpp` (keys list line ~39, parser ~66-130, writer ~327-370, env map ~189)
- Create: `gpu/shim/bbport_rt_support.h` (pure, no Metal)
- Test: `tests/test_rt_settings.cpp` (new suite wired into `build_macos.sh --test` as `rt-settings-test`)

**Interfaces:**
- Produces:
  - `enum class RtSupport { Unsupported, Offered, Recommended };`
  - `RtSupport ClassifyRtChip(std::string_view device_name, bool apple9) noexcept;` (bbport_rt_support.h)
  - `BbSettings::ray_tracing` : `std::atomic<int>` with `RtAuto = -1, RtOff = 0, RtOn = 1` (startup choice from ini, `auto` default)
  - `BbSettings::rt_quality` : `std::atomic<int>` `RtLow = 0, RtMedium = 1, RtHigh = 2` (default medium)
  - `BbSettings::rt_live` : `std::atomic<bool>`, the state the renderer obeys this frame (resolved from `ray_tracing` + support at device creation; flipped by F10/overlay)
  - `BbSettings::rt_support` : `std::atomic<int>` holding `RtSupport`, set once by the renderer
  - `bool ResolveRtStart(int ray_tracing, RtSupport support) noexcept;` (auto → Recommended only; on → Offered or Recommended; never on Unsupported)

- [ ] **Step 1: Write the failing tests** in `tests/test_rt_settings.cpp`:
  - `ClassifyRtChip("Apple M3 Pro", true) == Recommended`; `"Apple M4 Max"`, `"Apple M3 Ultra"`, `"Apple M6 Pro"` → Recommended.
  - `ClassifyRtChip("Apple M3", true) == Offered`; `"Apple M4"`, `"Apple M5"`, `"Apple Paravirtual device"` with apple9 → Offered.
  - `ClassifyRtChip("Apple M2 Max", false) == Unsupported`; `"Apple M1"` false → Unsupported; `"Apple M4 Max", false` → Unsupported (family check wins).
  - `ResolveRtStart(RtAuto, Recommended) == true`, `(RtAuto, Offered) == false`, `(RtOn, Offered) == true`, `(RtOn, Unsupported) == false`, `(RtOff, Recommended) == false`.
  - Parsing: ini line `ray_tracing=on` → RtOn; `off` → RtOff; `auto` → RtAuto; `yes` → RtAuto; missing key → RtAuto. `ray_tracing_quality=high` → RtHigh; `ultra` → RtMedium.
  - Round trip: writing then reading keeps `ray_tracing=on` and `ray_tracing_quality=low`; a file without the keys gains `ray_tracing=auto` and `ray_tracing_quality=medium` on rewrite.
  - Env: `BB_RT=1` maps to `ray_tracing=on`, `BB_RT=0` to `off` (env map like `BB_JITTER`).
- [ ] **Step 2:** Run `bash build_macos.sh --test` → `rt-settings-test` fails to build (symbols missing).
- [ ] **Step 3:** Implement. Classification: not apple9 → Unsupported; name contains " Pro", " Max" or " Ultra" (word match, case-sensitive as Metal reports it) → Recommended; else Offered. Add the two keys to the known-keys list, parser, writer and env map.
- [ ] **Step 4:** `bash build_macos.sh --test` → all pass.
- [ ] **Step 5:** Commit "RT settings: ray_tracing=auto|on|off, quality, chip classification".

### Task 3: Productise the ray tracer (renderer side)

**Files:**
- Modify: `gpu/shadps4/video_core/renderer_metal/mtl_ray_tracing.{h,mm}`, `mtl_ray_tracing_shaders.h`, `renderer_vulkan/vk_rasterizer.cpp`, `renderer_vulkan/vk_pipeline_cache.cpp`
- Test: `tests/test_rt_metal.mm`

**Interfaces:**
- Consumes: Task 2's `BbSettings::rt_live`, `rt_quality`, `rt_support`, `ClassifyRtChip`, `ResolveRtStart`.
- Produces:
  - `RayTracing::Active()` = created (Metal renderer + support != Unsupported), independent of on/off.
  - `RayTracing::ShadowsOn()` reads `BbSettings::rt_live`; `SetShadows(bool)` / `ToggleShadows()` write it (no restart).
  - `RayTracing::LastCostMs() -> float` (build + trace GPU ms, smoothed over 30 frames) for the overlay.
  - `struct RtQuality { u32 scale; u32 rays; float budget_ms; };` and `RtQuality QualityFor(int rt_quality) noexcept;` with low = {2, 1, 0.75}, medium = {2, 2, 1.0}, high = {1, 2, 1.5}.
  - namespace `RtSpike` renamed `RtShaders`.

- [ ] **Step 1: Failing tests** in `tests/test_rt_metal.mm`: `QualityFor(RtLow).scale == 2 && rays == 1`; `QualityFor(RtHigh).scale == 1`; with `rt_live=false` a frame of `AddDraw`s still fills the cache but `Trace` records no compute work (count via the existing test encoder counters); flipping `rt_live` back on traces on the next frame with the cache hit count unchanged (no rebuild).
- [ ] **Step 2:** Run `rt-metal-test` → fails.
- [ ] **Step 3:** Implement:
  - Creation: in the Metal device setup, classify with `ClassifyRtChip(device.Name(), supportsFamily(Apple9))`, store `rt_support`, set `rt_live = ResolveRtStart(ray_tracing, support)`. `BB_RT=1` keeps forcing on (via Task 2 env map); `BB_RT_FORCE=1` keeps the "forced without Apple9" debug path.
  - While off: keep capturing positions and building within the budget only for draws already cached (refits), skip new builds and the trace, keep the mask untouched (game's shadow). This is the "scene stays built while off" rule; turn-on fades in through the existing blend.
  - Remove spike-only code paths: `OffBit` bisect switches, `BB_RT_KEY=place`, `BB_RT_SPACE=view`, `BB_RT_DEBUG` composite modes other than 0/1, `BB_RT_LIGHT_*` overrides. Keep `BB_RT_CSV`, `BB_RT_TIMING`, `BB_RT_SHADOW_*`, `BB_RT_BUDGET_MS` as debug overrides of the quality table.
  - Failure: every `newAccelerationStructure*`, pipeline creation and pool allocation failure calls `Disable(reason)`, which sets `rt_live=false` and blocks turning it back on for the rest of the session (F10 and the overlay then show "unavailable") and prints `Ray tracing: off for this session (<reason>)` once.
  - Credit block at the top of mtl_ray_tracing.mm for the ideas adapted from Joao vitor alves' tracer (GPL-2).
- [ ] **Step 4:** `bash build_macos.sh --test` → pass, including `rt-metal-test` under `MTL_DEBUG_LAYER=1`.
- [ ] **Step 5:** Commit "Ray tracing: settings-driven, live on/off without rebuild, quality levels, spike switches removed".

### Task 4: Live toggle (F10) and overlay entry

**Files:**
- Modify: `gpu/shim/window.cpp:251-256` (F10), `gpu/shim/bbport_overlay.cpp` (graphics section near the `Toggle("Subpixel jitter"...)` call ~788)
- Test: `tests/test_mtl_overlay.mm`

**Interfaces:**
- Consumes: Task 3's `RayTracing::Active/ShadowsOn/SetShadows/LastCostMs`, Task 2's `rt_support`, `rt_quality`, `ray_tracing`.

- [ ] **Step 1: Failing tests** in `tests/test_mtl_overlay.mm`: the overlay's graphics page lists "Ray-traced moon shadows"; with `rt_support=Unsupported` the item is disabled and shows "Needs an M3 or newer"; with the MoltenVK renderer it shows "Needs the Metal renderer"; clicking it flips `rt_live`; when on, a line "Ray tracing: X.X ms" is present.
- [ ] **Step 2:** Run → fails.
- [ ] **Step 3:** Implement. F10: drop the spike's env gate, call `ToggleShadows()` when `Active()`; show a 2-second corner note "Ray tracing on/off" (reuse the FPS-counter text drawing). Overlay: toggle bound to `rt_live` (live, no restart marker); quality combo Low/Medium/High bound to `rt_quality` (live: the trace reads `QualityFor` each frame; scale changes re-create the half-res textures); the change is saved to bbport.ini as `ray_tracing=on|off` like other overlay settings. Mask textures are re-created whenever the scene size changes (Review Focus 5).
- [ ] **Step 4:** Tests pass. Manual run (scratch data dir, watchdogs): press F10 20 times over 30 s while walking; `BB_FRAME_STATS=1` shows no frame over 30 ms caused by the toggle, and with RT off the image matches a `BB_RT=0` screenshot of the same spot.
- [ ] **Step 5:** Commit "Ray tracing: F10 and ⌘, overlay toggle, quality, cost readout".

### Task 5: Persistent scene (hybrid)

**Files:**
- Create: `gpu/shadps4/video_core/renderer_metal/mtl_rt_cache_policy.h` (pure, no Metal)
- Modify: `mtl_ray_tracing.mm` (eviction at ~460-485 and ~1087-1091; TLAS instance gathering)
- Test: `tests/test_rt_metal.mm` (policy cases run without a GPU)

**Interfaces:**
- Produces:
  - `struct RtCacheEntryInfo { u64 bytes; u64 last_used_frame; float distance; bool skinned; bool drawn_this_frame; };`
  - `class RtCachePolicy { public: RtCachePolicy(u64 pool_cap, float keep_radius, u32 idle_frames); bool KeepInTlas(const RtCacheEntryInfo&) const; std::vector<size_t> EvictionOrder(std::span<const RtCacheEntryInfo>, u64 bytes_needed) const; void OnAreaChange(); };`
  - Defaults: `keep_radius` 200 world units, `idle_frames` 1800 (30 s at 60) for undrawn statics, pool cap = min(768 MiB, 4% of physical memory).

- [ ] **Step 1: Failing tests:** a static entry 150 units away, not drawn for 600 frames → `KeepInTlas` true; 250 units away → false; skinned entries not drawn this frame → false (characters off screen don't cast stale poses); `EvictionOrder` drops entries outside the radius first, then oldest, never one drawn this frame; after `OnAreaChange()` every undrawn entry is first in the eviction order and none is kept in the TLAS.
- [ ] **Step 2:** Run → fails.
- [ ] **Step 3:** Implement the policy and use it: each frame, entries drawn this frame plus `KeepInTlas` statics form the TLAS (world-space transforms already stored since iteration 7); eviction uses `EvictionOrder` when the pool is full or idle time passes. Distance = from the camera position (`CurrentInvView` translation) to the entry's stored world-space bounds centre. Area change signal: a frame where more than 60% of drawn keys are new, or the game's loading screen (no G-buffer draws for >30 frames) → `OnAreaChange()`.
- [ ] **Step 4:** Tests pass. Manual run in the Hunter's Dream (outdoor save `save-backups/city-20261015`, scratch copy): stand with the workshop behind the camera, turn 180° and back; its shadow on the ground stays present while it is off screen. Lamp travel Dream → Central Yharnam: pool stays under the cap (startup line prints the cap; `BB_RT_TIMING=1` prints pool MiB) and no Dream shadows appear.
- [ ] **Step 5:** Commit "Ray tracing: persistent scene for static objects, distance and memory based eviction".

### Task 6: Launcher option

**Files:**
- Modify: `launcher/Model/GameSettings.swift` (new `RayTracing` enum like `LiveResolution` at line ~75; `rayTracing`, `rayTracingQuality` properties; ini read/write), `launcher/App/LauncherView.swift` (new `Section("Ray tracing")` after "Upscaler", ~line 204)
- Create: `launcher/Model/RtSupport.swift` (Swift mirror of `ClassifyRtChip`, plus `static func current() -> RtSupport` using `MTLCreateSystemDefaultDevice()`)
- Test: `launcher/Tests/` (new `RtSupportTests.swift`, cases in the existing `GameSettingsTests`)

**Interfaces:**
- Consumes: ini keys `ray_tracing=auto|on|off`, `ray_tracing_quality=low|medium|high` (Task 2).

- [ ] **Step 1: Failing tests:** Swift `RtSupport.classify(name:apple9:)` returns the same results as Task 2's C++ cases (same table); `GameSettings` reads/writes both keys, unknown values → `.auto` / `.medium`; a file without them is unchanged on save except the two added lines.
- [ ] **Step 2:** `bash scripts/macos/build_launcher.sh --test` → fails.
- [ ] **Step 3:** Implement. UI: Picker "Ray tracing" with Auto ("On for this Mac" or "Off for this Mac" shown after it, from `RtSupport.current()`), On, Off; Picker "Quality" Low/Medium/High; footnote "Ray-traced moon shadows. Press F10 in the game to compare." Greyed with "Needs an M3 or newer Mac" when Unsupported, or "Needs the Metal renderer" when `renderer` isn't metal. The section stays visible in ultrawide (RT is independent of resolution).
- [ ] **Step 4:** Tests pass; `make_app.sh` app opens to the General page with the section (screenshot via the scratch winid helper).
- [ ] **Step 5:** Commit "Launcher: ray tracing option".

### Task 7: Close the spike's open items that block shipping

**Files:**
- Modify: `mtl_ray_tracing.mm`, `mtl_ray_tracing_shaders.h`
- Test: `tests/test_rt_metal.mm`, scratch traversal/throughput runs

**Interfaces:** none new.

- [ ] **Step 1: Alpha-tested foliage.** Failing test: a quad with an alpha-tested texture whose left half is transparent casts a shadow only from its right half. Implement with a non-opaque BLAS geometry flag for draws whose pixel shader uses alpha test (detected from the shader info's discard/kill instruction) and an intersection-query candidate test sampling the draw's alpha texture at the hit UV (UVs captured alongside positions for those draws only). If this costs >0.3 ms on the traversal route, ship with alpha-tested draws excluded from the shadow scene (game mask kept for them) and log the choice in FINDINGS.
- [ ] **Step 2: Eviction churn and long frames.** With Task 5's policy in place, rerun traversal (`BB_RT_CSV`): `miss_evicted` should drop below 0.5 per frame. Target: frames over 20 ms within +5 of baseline on the route, none over 30 ms attributable to RT (`blas_ms` < 5 on every row). If still above, raise the fill budget only while `blend` < 1 and log the chosen numbers.
- [ ] **Step 3: Ray length.** Keep iteration 8's distance-scaled rays (150 near → 400 far). Check by screenshot at the Central Yharnam bridge that distant building shadows match the game's cascade-3 shadows in extent.
- [ ] **Step 4:** `bash build_macos.sh --test` passes; commit "Ray tracing: alpha-tested foliage, eviction churn, ray length checked".

### Task 8: Performance sign-off, docs, owner check

**Files:**
- Modify: `docs/FINDINGS.md`, `docs/MACOS_BACKLOG.md` (goal-2 effects, M3 Pro check), `README.md` (0.8 section, credits), `CLAUDE.md` (state section), `docs/spikes/RT_METAL_SPIKE.md` (pointer to FINDINGS)

- [ ] **Step 1:** Alternating A/B (3 pairs each, scratch harness, watchdogs) on this M4 Max at 1440p MetalFX Quality: throughput in Central Yharnam and the Hunter's Dream, traversal route, each at Low/Medium/High. Pass: Medium holds 60 FPS (frame p99 ≤ 16.9 ms at the 60 cap) on the route.
- [ ] **Step 2:** Record the table in FINDINGS; list "M3 Pro not yet measured" in the backlog (needs a tester; 0.8 betas ask for M3 Pro reports with the benchmark).
- [ ] **Step 3:** Owner check: ask the owner to play 10 minutes with F10 comparisons (Dream, Central Yharnam) and judge popping, swimming and missing shadows (anti-goals). Fix what they report before tagging.
- [ ] **Step 4:** Commit docs. Tagging (`mac-v0.8.0-beta1` or full) is the owner's call: ask full vs pre-release.
