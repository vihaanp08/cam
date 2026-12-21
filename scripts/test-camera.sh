#!/bin/bash
# Run from a source checkout on macOS. Keep test footage local.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
out="$work/results"
if [[ "${GITHUB_ACTIONS:-}" == true ]]; then out="$PWD/build/practice-results"; fi
mkdir -p "$out"
echo "Output directory $out"
python3 -m venv .venv
py=.venv/bin/python
"$py" -m pip install -q pillow numpy
swiftc Cam/Tuning.swift Cam/SnapClassifier.swift Cam/SpokenCard.swift tests/main.swift -o "$work/preview"
"$work/preview"
swiftc -O -g -o "$work/harness" \
  Cam/Tuning.swift Cam/Geometry.swift Cam/PlanarTracker.swift Cam/InkFinder.swift Cam/CardTracker.swift Cam/Compositor.swift Cam/FramePipeline.swift Cam/Settings.swift \
  harness/Stubs.swift harness/main.swift
face="$work/fake.png"
"$py" harness/render_face.py 9_hearts "$face"
if [[ $# -gt 0 ]]; then
  "$work/harness" video "$1" "$face" "$out/attempt" 0.5 "${2:-}"
  exit
fi
group=${GROUP:-all}
if [[ $group == all || $group == table ]]; then
for n in 10 20 40 60 80; do
  "$py" harness/gen_synthetic.py "$work/table$n" 30 "table$n"
  "$work/harness" synth "$work/table$n" "$face" "$out/table$n" 0.75 fastopen=1
done
fi
if [[ $group == all || $group == stress ]]; then
  for test in blank switch; do
    "$py" harness/gen_synthetic.py "$work/$test" 60 "$test"
    "$work/harness" synth "$work/$test" "$face" "$out/$test" 0.75 fastopen=1
  done
fi
index=0
for kind in main close court entries closecourt warm light tilt rearm; do
  index=$((index + 1))
  name="synth$index"
  if [[ $index == 1 ]]; then name=synth; fi
  if [[ $group != all && $group != "s$(( (index - 1) % 3 ))" ]]; then continue; fi
  count=300
  if [[ $kind == light ]]; then count=330; fi
  if [[ $kind == rearm ]]; then count=345; fi
  "$py" harness/gen_synthetic.py "$work/$name" "$count" "$kind"
  "$work/harness" synth "$work/$name" "$face" "$out/$name" 0.75
  if [[ $kind == warm ]]; then kind=main; fi
  "$py" harness/trace_eval.py "$work/$name/gt.json" "$out/${name}_trace.csv" "$out/$name.json" "$out/eval_$name.json" "$kind"
done
cat testdata/real1.mov.part* > "$work/real1.mov"
for f in "$work/real1.mov" testdata/real2.mov; do
  clip=$(basename "$f" .mov)
  if [[ $group == all || $group == "${clip}a" ]]; then
    "$work/harness" video "$f" "$face" "$out/real_$clip" 0.5
  fi
  while read -r name settings || [[ -n "$name" ]]; do
    [[ -n "$name" ]] || continue
    part=b
    if [[ $name == tilt || $name == tiltmild || $name == light ]]; then part=a; fi
    if [[ $group != all && $group != "$clip$part" ]]; then continue; fi
    "$work/harness" video "$f" "$face" "$out/real_${clip}_$name" 0.5 "$settings"
  done < harness/real_variants.txt
done
if [[ $group == all ]]; then "$py" harness/check_results.py "$out"; fi
