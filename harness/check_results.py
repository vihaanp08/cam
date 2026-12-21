"""Compare a complete run to the verified ecb4c48 baseline. Missing files fail."""
import json
from pathlib import Path
import sys

def read(path):
    return json.loads(path.read_text())

def check(folder, include_table=True):
    baseline = read(Path(__file__).with_name("baseline.json"))
    failures = []
    print("Comparing with", baseline["commit"])
    for group in ("synthetic", "real"):
        for name, old in baseline[group].items():
            result = read(folder / (name + ".json"))
            if group == "synthetic":
                result.update(read(folder / ("eval_" + name + ".json"))["all"])
            if not 0 <= result["first_lock_frame"] < result["frames"]:
                failures.append(name + " never locked")
            print(name, "old → new", ", ".join(f"{k} {v:g} → {result[k]:g}" for k, v in old.items()),
                  "preview", result.get("preview_frames", "unavailable"))
            for key in ("first_lock_frame", "exposed", "ghost", "fake_while_revealed"):
                if key in old and result[key] > old[key]:
                    failures.append(f"{name} {key} increased from {old[key]} to {result[key]}")
    if include_table:
        for width in (10, 20, 40, 60, 80):
            name = f"table{width}"
            result = read(folder / (name + ".json"))
            first = result["first_live_frame"]
            print(name, "first live frame", first, result["preview_frames"])
            if result["frames"] != 30 or not 0 <= first <= 15:
                failures.append(f"{name} missed the half-second target")
            if result["preview_frames"].get("live", 0) < 15 or result["corner_err_p95_px"] > 0.04 * width * 7.2:
                failures.append(f"{name} unstable or misplaced")
        blank = read(folder / "blank.json")
        if blank["preview_frames"] != {"black": 60}:
            failures.append("blank card opened preview")
        change = read(folder / "switch.json")["preview_history"]
        if len(change) != 60 or any("live" not in change[i:i+15] for i in range(0, 60, 15)):
            failures.append("lost live tracking through a lighting change")
    return failures

if __name__ == "__main__":
    failures = check(Path(sys.argv[1]))
    if failures:
        sys.exit("\n".join(failures))
