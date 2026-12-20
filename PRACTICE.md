# Cam practice build

Use this version in rehearsal only. A mistaken lock or a false snap can still reveal the trick.

## Install

- On GitHub, open Actions and select **Cam practice build** for the test branch. Its iPhone job produces a zipped unsigned app called **Cam-practice** with a revision number. The separate tracking job checks the test clips.
- On a Windows PC or Mac, unzip the download and use Sideloadly to sign and install Cam.ipa with your Apple ID. A free signature typically lasts seven days. Back up imported cards and recordings before replacing a previous installation.
- For a local Mac build, install Xcode, XcodeGen and Python 3. Run these commands in the source folder, then select your signing team and connected iPhone in Xcode.

```sh
python3 -m venv .venv
.venv/bin/python -m pip install pillow
.venv/bin/python scripts/make_icon.py
xcodegen generate
open Cam.xcodeproj
```

## Rehearse

- Check the build number and fake face in the two-finger long-press settings. Turn on the debug overlay for practice. Red marks around fingers are intentional in debug mode.
- Start with the card already above the front camera. Time the wait from opening the app until the fake is visible. Flip cameras and repeat. A failed lock leaves the screen black. Do not use a timer to uncover the camera.
- Choose **Record 20 seconds** in settings. This saves the camera input before the fake is painted, plus tracking details. No audio is saved. Only record in private with permission. A red indicator stays on while recording. Flip, leave the app or use Stop and save to finish early.
- Hold the phone flat. Move the card from close to far, tilt it and bring it back. Change the light. Watch for uncovered corners, a frozen picture, finger edges or a reveal without a snap. Repeat once under red or purple light from the start. Try a run without recording too, as video encoding can affect speed.
- Test in silence and with normal conversation without snapping. Then try deliberate snaps and the volume button separately, re-arming each time. Compare actual snaps with logged triggers. The app cannot identify missed snaps without your count.
- Find the matching .mov and .jsonl files under Files → On My iPhone → Camera → Attempts. Keep them private. File sharing also exposes imported faces in the app's Documents folder. Delete unwanted recordings in Files.

## Compare results

- Run `python3 harness/attempt.py path/to/attempt.jsonl` to see delay from the start of recording and any freezes. It cannot measure time before recording started. A video index of -1 marks an encoder drop. Output times can refer to older images.
- On a Mac, run `bash scripts/test-camera.sh` for the full suite or `bash scripts/test-camera.sh path/to/attempt.mov fastopen=1` to replay a recording. A second argument accepts comma-separated switches. Keep private clips outside the repository.
- The 23 historical runs retain fixed delay so raw tracking numbers are comparable to ecb4c48. The five new independent starts use the live path. Their provisional target is a fully visible fake by frame 15 at 30 fps. Width is measured relative to the short side before tilt. Any increase in synthetic exposure, ghost frames, fake frames during a reveal or first lock delay fails comparison. Frozen frames and black frames are reported separately.
- Compare with `distant=0`, `initialcolour=0`, `softfinger=0`, `protect=0` or `fastopen=0` one at a time. The last switch selects the adaptive path with its original delay. The app uses defaults in Cam/Tuning.swift.
- The current screen rule uses three consecutive good frames and a short fade. A loss holds the full previous picture for up to six seconds before returning to black. This can look frozen. Motion tracking already runs between detections. A motion-only lock could follow the wrong object after the hand covers the card, so that alternative remains experimental.
