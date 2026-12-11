# A-B Repeat — Specification

Status: phase 1 implemented and verified (normal + direct/DoP modes);
phase 2a (scrubber band, shortcuts) undecided
Scope: Geosmin macOS app

## Summary

A-B repeat ("loop region") lets the listener mark two points on a track —
point A (start) and point B (end) — and repeat that section continuously until
cleared. It is a critical-listening tool: isolating a passage, comparing
pressings, evaluating DAC/amp behaviour on a known-busy section.

Standard in dedicated hi-res players (Roon, Audirvana, HQPlayer,
foobar2000); absent from most casual apps. Fits Geosmin's audiophile identity
and works on top of the existing seek machinery in both output modes.

## Goals

- Mark A and B at live playback positions; loop the region seamlessly enough
  for critical listening.
- Work in both output modes (Direct/DoP and shared/Crescendo) — one code path.
- Never disturb bit-perfect guarantees: the loop must not resample, change
  volume, or modify samples.
- Clear deterministically (track change, stop, radio) so a loop never leaks
  into unrelated playback.

## Non-goals (v1)

- No sample-accurate/gapless loop in the direct render path (phase 2 option,
  see Architecture).
- No per-track loop persistence across sessions or track changes.
- No mini-player or menubar integration.
- No loop for internet radio / stations (no seekable position).

## User experience

### Interaction model

State machine per track:

```
off ──setA──> aSet ──setB──> active ──clear──> off
 │              │                            ▲
 └──────────────┴──────────clear─────────────┘
```

- **Set A** captures the live position (`audioPlayer.currentPlaybackProgress`).
  Sets a new A; any previous B is discarded (state returns to `aSet`).
- **Set B** captures the live position. Requires `B > A + 0.25 s`; otherwise
  rejected with a transient hint ("B must be after A"). Enters `active`.
- While `active`, when position reaches B, playback wraps to A.
- **Clear** returns to `off` and resumes normal playback at the current
  position.
- Pausing mid-loop is fine: the loop check only runs while state is `.playing`.
  Resuming continues the loop.

### UI

1. **Transport button** — a sixth button in `playbackControls`
   (`Views/Main/PlayerView.swift`), placed after `repeatButton`. Visual:
   two-way-arrow SF Symbol (e.g. `arrow.left.arrow.right`) or a compact
   "A·B" text badge; tinted `controlAccent` + `activeControlIndicator` when a
   loop is set (mirrors shuffle/repeat active styling). Disabled for radio and
   when no track is loaded.
2. **Popover** on click, with:
   - "Set A at current position" (shows live position)
   - "Set B at current position" (enabled only when A is set)
   - "Clear loop" (enabled when A or B is set)
   - Status line: `Loop: 0:42 – 1:13 (31 s)` when active.
3. **Progress-bar band** — highlight the A→B region on the scrubber in a
   low-opacity accent colour while a loop exists. Strong affordance for
   critical listening; also makes the wrap visible. (Can ship in a second
   pass if the scrubber view resists.)
4. **Signal-path panel** — no change; the badge must keep showing the same
   format across wraps (bit-perfect invariant, see Testing).

### Keyboard shortcuts (proposed — verify no conflicts first)

Geosmin already uses `.onKeyPress`/Commands in a few views
(`ContentView`, `TrackListView`, `StationTableView`); bindings below must be
checked against existing commands before shipping.

- Set A: `⌥⌘A`
- Set B: `⌥⌘B`
- Clear loop: `⌥⌘L`

## Architecture

### The core question: where does the wrap happen?

The direct backend streams sample-by-sample through a render callback fed by a
decode loop and an 8 MB ring buffer (`DirectAudio/Output.swift`). A wrap can
live at two levels:

| | Option A: high-level timer + seek (recommended v1) | Option B: sample-accurate wrap in the render/decode path |
|---|---|---|
| Where | `PlaybackManager` timer checks position ≥ B, calls engine seek | `DirectOutput` decode loop rewinds the source at B without clearing the ring |
| Modes covered | Both (Direct + shared) | Direct only |
| Overshoot past B | ≤ timer interval (~50 ms) | Zero |
| Gap at wrap | Ring refill after `ring.clear()` — short, must be measured | None |
| Risk | Low (uses existing seek) | Medium-high (ring/DoP-marker interaction) |
| Effort | ~1 day | ~2–3 days + measurement |

**Decision: Option A for v1.** It is one implementation, mode-agnostic, built
entirely on the existing `seek` path, and shippable quickly. The known costs
(≤50 ms overshoot, short refill gap) are acceptable for a first version and
must be *measured, not assumed* (see Testing). If the gap proves audible to
critical ears, Option B is a clearly-scoped phase 2 — the architecture leaves
room for it (the loop state lives in `PlaybackManager`; only the wrap trigger
would move into `DirectOutput`).

### Implementation plan

**New: `Managers/ABALoopController.swift`** (or folded into PlaybackManager if
it stays tiny)

```swift
enum ABALoopState { case off, aSet, active }
```

- `@Published private(set) var state`, `loopStart: Double?`, `loopEnd: Double?`
- `setPointA()`, `setPointB()`, `clear()`
- Loop timer: `DispatchSourceTimer`, 50 ms, scheduled only while
  `state == .active && engine.state == .playing`. On each tick:
  - read `audioPlayer.currentPlaybackProgress`
  - if `>= loopEnd` → wrap (below)
- Wrap must bypass the side effects of `PlaybackManager.seekTo(time:)`:
  - call `audioPlayer.seek(to: loopStart)` directly
  - do NOT post `PlayerDidSeek` (check its listeners first; if harmless,
    posting is fine and keeps the UI uniform — decide during implementation)
  - do NOT touch `restoredPosition` (that is the restore-on-launch position,
    not the loop)
  - update `currentTime = loopStart` for immediate scrubber feedback

**Modified: `Managers/PlaybackManager.swift`**

- Own the loop controller; expose `abaState`/`loopStart`/`loopEnd` to views.
- Clear rules (all deliberate, listed so they can be tested):
  - track/entry change (new `entryId` in `backendStateChanged`) → clear
  - `stop()` → clear
  - manual next/previous → clear, then move
  - radio/station playback → never armed (button disabled)
  - pause/resume, manual seeks, shuffle toggles → loop survives
- `directStatus`-style: nothing; the loop has no banner.

**Modified: `Views/Main/PlayerView.swift`**

- Sixth transport button + popover (see UI).
- Disable/hide for `playbackManager.hasStation`.

**Modified: scrubber view** (locate during implementation — the progress bar
used by `PlayerView`) — draw the A→B band.

**No changes** to `DirectAudio/Output.swift`, `DirectPlaybackBackend.swift`,
or `CrescendoPlaybackBackend.swift` in v1.

### Bit-perfect invariants (must hold)

- The wrap re-opens/seeks the *same* source at the *same* rate: no resample,
  no format change, no volume change.
- DoP marker phase: `dopOutputFrame` advances only in the render callback;
  verify a seek across a DoP stream does not desynchronise markers (a marker
  glitch would present as a click or DAC dropout). If `seek` resets marker
  phase mid-stream, that is a phase-2 blocker to fix in Option B work.

## Edge cases

- B ≤ A + 0.25 s → reject Set B with hint.
- B at/near track end → clamp B to `duration - 0.05`; loop still wraps before
  natural end so auto-advance never fires while looping.
- Loop shorter than ~0.5 s → allow, but it will sound like a stutter; no
  special handling.
- DAC unplugged mid-loop → existing disconnect handling stops playback; loop
  state survives the stop (it is per-track) but the track-change on resume
  re-arms… decision: resume of the *same* entry keeps the loop; any entry
  change clears it.
- Seek while looping → allowed; loop continues to wrap at B.
- App quit → loop is not persisted.

## Testing

**Unit** (first tests in the repo — good candidate):
- State transitions: off→aSet→active→off; B≤A rejection; clamping; clear on
  entry change.
- Timer gating: no wrap while paused; no wrap when state ≠ active.

**Manual matrix:**
- Direct PCM (FLAC 24/96), Direct DoP (DSF DSD64), Direct SACD ISO track,
  shared mode — set a 5–10 s loop in each, confirm repeat, confirm the signal
  badge is unchanged across wraps.
- Gap measurement: loop a passage with a steady tone or dense percussion;
  listen for silence/click at the wrap. Record the perceived gap; if > ~50 ms
  or clicky, escalate to phase 2.
- Pause/resume mid-loop; track change mid-loop (loop clears); radio (disabled).
- Loop + DAC unplug/replug (auto-switch feature interaction).

## Phasing

1. **Phase 1** — state machine, loop timer, transport button + popover, clear
   rules. (~1 day)
2. **Phase 2a** — progress-bar band + keyboard shortcuts + polish. (~0.5 day)
3. **Phase 2b (optional, only if the v1 gap is audible)** — sample-accurate
   wrap inside `DirectOutput` (direct mode only; shared mode keeps the timer
   path). (~2–3 days, includes DoP-marker verification)

## Open questions

1. ~~Is the v1 gap/overshoot acceptable, or should phase 2b (sample-accurate)
   be built from the start?~~ **Resolved:** shipped Option A; user verified
   normal and direct/DoP modes (including DSD) with no audible gap or marker
   clicks. Phase 2b not needed unless a future report says otherwise.
2. Shortcut choices (`⌥⌘A/B/L`) — confirm after checking existing bindings.
3. Progress-bar band in phase 1 or deferred to 2a? — deferred (not in phase 1).