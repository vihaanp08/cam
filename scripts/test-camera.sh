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
swiftc Cam/Tuning.swift tests/main.swift -o "$work/preview"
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
for n in 10 20 40 60 80; do
  "$py" harness/gen_synthetic.py "$work/table$n" 30 "table$n"
  "$work/harness" synth "$work/table$n" "$face" "$out/table$n" 0.75 fastopen=1
done
index=0
for kind in main close court entries closecourt warm light tilt rearm; do
  index=$((index + 1))
  name="synth$index"
  if [[ $index == 1 ]]; then name=synth; fi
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
  "$work/harness" video "$f" "$face" "$out/real_$clip" 0.5
  while read -r name settings || [[ -n "$name" ]]; do
    [[ -n "$name" ]] || continue
    "$work/harness" video "$f" "$face" "$out/real_${clip}_$name" 0.5 "$settings"
  done < harness/real_variants.txt
done
"$py" harness/check_results.py "$out"
