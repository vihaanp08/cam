# Cam: handoff notes for Claude

Read this whole file before changing anything. It is the accumulated context from a long
working session: what the app must do, how to test it, what has been tried, and what is
still broken. `README.md` is the owner-facing install guide; this file is for whoever
works on the code.

## What the app is

"Camera" (bundle `Cam`) is an iPhone magic app. It looks like Apple's Camera on the selfie
camera. When a playing card is held to the camera, the screen shows a different (fake) card
on top of the real one. On a finger snap or a volume press, the real card is revealed.

How the owner performs: the phone lies flat, and he holds the card above the selfie camera.
So the card is seen from below, at changing height, tilt and angle, under whatever light the
venue has (often dim or coloured), with his fingers on the long edges.

## What the owner requires (his words, condensed)

In priority order:

1. **Never show the real card before the snap.** This is the trick. A fake that hangs in
   place a moment too long is acceptable; a real card flashing through is not.
2. **The fake must come up every time**, quickly, at any height, distance, tilt and light.
3. **Black screen on open** (and on camera flip) that does not lift until the fake is fully
   up, then a fast fade.
4. **The fake stays on until the snap.** No random cut-outs when he tilts the card.
5. Smooth tracking, no jitter, no pixel glitches around fingers.
6. The UI must look exactly like Apple's Camera (button icons included).

Working style he asked for:

- Verify against the test clips before handing him a build. He has been burned by builds
  that passed tests and failed in his hands.
- Small changes, one thing at a time, behind a `Tuning` switch.
- He cannot keep filming clips for every lighting situation. Ask for footage only when it
  is the only way forward, and say exactly what to film.
- Write to him in short bullets, plain language, no em dashes, no jargon.

## Code map

- `Cam/CardTracker.swift`: finds and follows the card (corners, printing checks, card
  picture learning, paper colour / light state).
- `Cam/FramePipeline.swift`: per-frame decision of whether to draw the fake
  (`decide`), states `.locked`, `.coasting`, `.searching`, plus the keep-until-snap rule.
- `Cam/Tuning.swift`: every behaviour switch and threshold as a `static var`.
- Compositor: draws the fake face into the card, relit from the real card's border.
- `harness/main.swift`: command-line build of the same pipeline, run on videos in CI.
- `harness/gen_synthetic.py`: makes synthetic test videos with ground truth.
- `harness/trace_eval.py`, `harness/e2e_eval.py`: score the runs.
- `harness/real_variants.txt`: extra runs of each real clip (tilt, light changes).
- `testdata/`: the real clips (`real1`, `real2`).
- `.github/workflows/build.yml`: the two CI jobs below.

### Decision logic in short

- `.locked`: a frame is good when cardness > 0.3 (0.12 once the fake is on) and the face
  check passes; 8 bad frames drop the lock.
- `.coasting`: holds a few frames while the printing is still there (max 30 frames).
- `.searching`: fake off.
- Display-side hold (`Tuning.tiltHold`): freezes the picture up to 1.5 s, only while the
  printing or learned picture is still at the last position.
- Keep until snap (`Tuning.keepUntilSnap`, `keepSeconds = 6`): if the card cannot be found
  on a frame and the fake was on the frame before, the fake stays where it last was.
  Not applied when the card turned to its back or left over an edge of the picture.
- `decide` always runs as if armed; `armed` only applies when showing.

### Light handling

- `whiteRef`: paper colour from verified locks.
- `sceneRef`: median log(r/g), log(b/g) of the whole frame when `whiteRef` was measured.
  If the scene colour shifts by more than 0.15, the paper reference is shifted with it
  (`Tuning.colouredLight`). This is what made coloured light work on `real2`.
- An older relight path needs the learned card picture. `real2` never learns the picture,
  so that path does nothing there. Do not build on it.

## Build and test loop

There is no Mac. Everything is built by GitHub Actions on push to `main`.

- **build job** (minutes): publishes `Cam.ipa` and `COMMIT.txt` to the `ipa` branch.
- **test job** (about 1 hour): publishes to the `results-harness` branch:
  `COMMIT.txt`, `real_*.json`, `*_trace.csv`, `eval_synthN.json`, logs.
- Always check `COMMIT.txt` matches your commit before reading results.
- Swift cannot be compiled on Linux here (download.swift.org is blocked in the cloud
  sandbox). On a Mac, build the harness with `swiftc` exactly as the workflow does and the
  loop drops from an hour to seconds. **This is the single biggest speed-up available.**

Harness usage:

```
harness synth|video <input> <fakeFace.png> <outPrefix> <analysisScale> [key=value,...]
```

The last argument overrides `Tuning` values (see the `case` list in `harness/main.swift`),
for example `keep=0`, `clight=0`, `tiltp=20`, `lhue=0.9`.

### Numbers to watch

Real clips (`real_*.json`):

- `coverage_after_lock_pct`: share of frames with the fake up after first lock. Higher is
  better. Caveat: with keep-until-snap, a fake held at the old position counts as "up".
- `first_lock_frame`: frames until the fake first appears. Lower is better.
- `longest_gap_frames`, `flicker_events`, `corner_accel_p95_px` (jitter).

Synthetic clips (`eval_synthN.json`, under `all`):

- `exposed`: frames where the real card showed before the reveal. Must never go up.
- `ghost`: fake drawn where there is no card.
- `fake_while_revealed`, `err.mean` (corner error), `bleed_pct.mean`.

### Baseline at commit ecb4c48

| Run | coverage | first lock | longest gap | flicker |
| --- | --- | --- | --- | --- |
| real1 (all variants) | 100 | 29 to 43 | 0 | 0 |
| real2 | 97.6 | 9 | 12 | 2 |
| real2_light | 94.0 | 9 | 32 | 1 |
| real2_lightpurple | 96.1 | 9 | 12 | 2 |
| real2_lightred | 87.5 | 9 | 55 | 2 |
| real2_lightredstart | 100 | 141 | 0 | 0 |
| real2_tilt | 98.8 | 142 | 5 | 1 |
| real2_tiltmild | 99.3 | 146 | 3 | 1 |

Synthetic `exposed`: synth 2, synth2 0, synth3 1, synth4 0, synth5 3, synth6 2, synth7 1,
synth8 18, synth9 1. `ghost` 0 everywhere.

## What is still broken (start here)

1. **"Does not project at all."** The owner reports the fake often never appears in real
   use, and that it depends heavily on height and distance. The tests do not reproduce
   this: first lock is fine on `real1`/`real2`. Note the slow first locks already visible
   above (141 to 146 frames on `real2` tilt and red-start); that is the same weakness.
   The two clips do not represent his performing conditions. **More real footage of
   failures is the bottleneck, not more tuning against these two clips.**
2. **Keep-until-snap is unproven on the phone.** It passed the harness; the owner has not
   yet confirmed it in his hands. If the card moves while it is lost, the real card can
   show beside the held fake.
3. Pink / glowing boxes around fingers (finger cut-out artefacts).
4. Starting under strongly coloured light is slow to lock.
5. Snap detection reliability has not been measured.
6. Possible leftover "blank fake face" setting; check it is not selectable by accident.

## What has been tried and should not be repeated

- Relighting from the learned card picture (commit ff0eec6): changed nothing, traces were
  byte-identical, because `real2` never learns the picture.
- Tuning thresholds against `real1`/`real2` alone: every build passed and still failed for
  the owner. Passing these clips is necessary, not sufficient.

## Best next moves

1. **Get failure footage without burdening him.** Add a hidden debug recorder to the app:
   when on, save the raw camera frames (not the composited screen) plus the per-frame
   tracker status to Files. One 20 second recording of a failed performance is then a
   reproducible test case in `testdata/`. A plain iOS screen recording is second best: the
   frames where the real card shows are exactly the frames the tracker failed on.
2. Find out which build is on his phone before interpreting any complaint. Put the short
   commit hash on the hidden settings screen.
3. Make synthetic clips that match his setup: camera looking up at a card, varied height
   (card filling 10 to 80 percent of the frame), ceiling lights behind the card, fingers
   on the long edges. Current synthetic clips are mostly front-on.
4. Treat first lock as its own metric and gate on it.

## Commit rules

- Small commits on `main`, one behaviour each, each behind a `Tuning` flag with a harness
  key so it can be switched off in a variant run.
- State in the commit message what the change is expected to do to the numbers above.
- After the test job, compare against the previous `results-harness` numbers before
  telling the owner anything is better.
