# Design: ray tracing in 0.8 (approved by the owner 2026-12-27)

Date: 2026-12-26. Status: draft, written during the spike (branch `spike-rt-metal`).

## Intent

Bloodborne on M3 and later Macs **looks better than the PC path-tracing mods, at 60 FPS**. The owner's
words: "Looks better than PC at 60 FPS ... we'll do better because we care more." Ray tracing ships
in **0.8**. Players must be able to see what it does: it is switched in the launcher **and toggled live
in the game**, so the difference shows at the press of a key.

## Goals

1. Ray-traced moonlight shadows replacing the game's cascaded shadow maps: correct contact
   shadows, soft penumbrae that widen with distance, no shadow-map shimmer or cut-off.
2. Then, in order of payoff: ray-traced ambient occlusion (in place of SSAO), one-bounce moonlight
   (indirect light), reflections in water and wet stone (Max chips first).
3. 60 FPS held at 1440p output with MetalFX on an M3 Pro and up, with the effects that fit that chip;
   M4/M5 Max get more. Quality levels chosen per chip, like the rest of our settings.
4. A launcher switch (Graphics: Ray tracing, Off / On, with a quality level) and an in-game toggle
   (a key, and the ⌘, overlay), switching instantly because the scene stays built while off.

## Non-goals

- M1/M2 (no ray tracing hardware): the option is shown greyed with the reason.
- The MoltenVK renderer: ray tracing is Metal-renderer-only.
- Full path tracing of every light at 4K. Not affordable on a Mac at 60 FPS; we choose effects
  that pay off most per millisecond.
- Ray tracing online in a way that changes gameplay: it is purely visual, so it stays on online.

## Anti-goals (a failure even if it "works")

- Shadows that pop, swim or flicker when the camera turns, or missing shadows behind the player
  (the PC mod's off-screen problem) visible in normal play.
- Dropping below 60 FPS where the game held 60 without it, at the recommended level.
- Stutter when areas load (scene building must stay within a per-frame budget).

## Constraints

- Metal ray tracing (MTLAccelerationStructure + intersection queries in MSL) in the arm64
  GPU host. Apple9+ GPU family (M3+) for hardware ray tracing.
- GPL-2 code from the PC mods may be adapted with credit (Joao vitor alves' tracer, BBPT).
- Every GPU change runs behind watchdogs in tests (2026-10-17 GPU hang).

## What the spike measured (M4 Max, 1440p MetalFX Quality, scene 1708x960, alternating runs)

Live moon shadows (2 rays over a 1.5-degree disc, 3x3 filter, written into the game's shadow mask),
spike iteration 5 (81e88d4):

| GPU ms per frame | Baseline | Moon shadows | Cost |
|---|---|---|---|
| Central Yharnam, standing | 10.67 (93 FPS) | 12.95 (77 FPS) | +2.3 |
| Hunter's Dream, standing (outdoor) | 10.98 (91 FPS) | 13.51 (74 FPS) | +2.5 |
| Traversal route, moving (60 FPS cap), iteration 5 | 11.0 avg, p95 12.4 | 15.2 avg, p95 23.2 | +4.2, spikes |
| Traversal, iteration 7 (world-space scene, half-res trace) | 11.0 avg, p95 12.4 | 14.1 avg, p95 16.2 | +3.1 |

- Scene: 2.7-2.8M triangles in 255-463 draws. Rebuilt every frame it cost 31 ms; with the
  per-object cache (static objects built once, characters refit every frame, swaying plants every 4th
  frame) building costs 0.8-0.9 ms standing.
- Tracing the shadow: ~0.5 ms.
- Lessons: the scene must come from cached objects, never a per-frame rebuild; vertex capture must
  be per draw and only when needed (capturing every draw cost 1.5-3.5 ms by itself); wind-animated
  trees use skeletons and must not be treated as characters.
- Moving: iteration 7 (BLASes in world space, half-resolution trace with a depth-aware filter, 150-unit
  rays, time-based build budget, pre-warmed pipelines) brought the trace to 0.52 ms avg / 0.96 p95 and
  frames over 20 ms to 38 of 7815 (baseline 14). Remaining: a few 65-165 ms hitches on build-heavy
  frames when new areas stream in, and cache misses that never settle on the route.
- The traced scene lines up exactly with the drawn image (checked); shadows render without artefacts
  in screenshots. Not yet judged by eye in motion.
- Per-chip reality: these numbers are on the biggest M4. M3 Pro / base M3-M4 GPUs are 2-3x smaller,
  so quality levels must scale (half-resolution shadows, fewer rays), and "60 FPS at 1440p on M3 Pro"
  needs checking on real hardware.

## Approaches considered

1. **Screen geometry only, per frame (the PC mod's way, with a cache).** Builds the scene from what
   the game draws each frame. Simple, always matches the picture, but anything off screen casts no
   shadow and appears in no reflection.
2. **The game's map files (BBPT's way).** Builds the whole level from map data offline: complete
   world, but needs a data-preparation step per area, and characters/props still have to come from
   live draws.
3. **Hybrid (recommended):** live draws for everything on screen (as now), plus a persistent world
   cache: static objects stay in the scene after they leave the view (kept in world space, evicted by
   distance/memory budget), so shadows and reflections from behind the camera mostly work after the
   player has looked around once. Map-file import is a later option for the cases this misses.

Picked: 3 (owner, 2026-12-27). It builds on the spike, needs no offline step, and fixes the PC
mod's most visible flaw.

## The design

- **Scene:** per-object BLAS cache keyed by the draw's identity (shader, streams, index range),
  built once in world space; skinned and moving objects refit each frame within a budget; new
  objects built within a per-frame triangle budget; TLAS rebuilt each frame. Objects stay cached
  while within a radius of the player even when off screen.
- **Moon direction:** read from the game's directional-light constants at its lighting pass.
- **Shadows:** traced visibility toward the moon disc (a few jittered rays, temporal accumulation
  and a small spatial filter), written into the game's shadow mask right before its moonlight pass, so
  the game's own lighting and colour grading stay.
- **Denoising/upscaling:** MetalFX Temporal; later MetalFX's denoising upscaler (macOS 26) for
  bounce light and reflections.
- **Settings:** `ray_tracing=off|on` and `ray_tracing_quality=low|medium|high` in bbport.ini;
  launcher Graphics page; in-game key + overlay entry; the overlay shows the RT cost in ms.
- **Default:** on for M3 Pro, M3 Max and newer Pro/Max/Ultra chips; off (player can opt in) on base
  M3/M4-class chips; not offered before M3 (no hardware ray tracing).
- **Live toggle:** F10 in game, plus an entry in the ⌘, overlay; the launcher option sets the
  starting state.
- **Safety:** watchdog-guarded; any acceleration-structure failure
  turns RT off for the session with a log line, never a crash.

## Left to the builder

Exact budgets, quality-level contents per chip, how to tell Pro/Max chips from base ones, the filter, and memory limits
(the spike uses ~1.5 GB for the cache pool; target well under 1 GB on 18 GB Macs).

## Owner decisions (2026-12-27)

1. Hybrid scene (approach 3): yes, keep static objects in a persistent scene.
2. On by default for M3 Pro and up.
3. Live toggle key: F10, with the ⌘, overlay entry.
