"""Read a practice log without copying the private video anywhere."""
import json
import sys
from pathlib import Path

def summarize(rows):
    if not rows:
        raise ValueError("No camera frames")
    frozen = longest = 0
    start = None
    trigger = None
    events = []
    for row in rows:
        if row['preview'] == 'frozen':
            frozen += 1
            if start is None:
                start = row['seconds']
        elif start is not None:
            longest = max(longest, row['seconds'] - start)
            start = None
        if trigger is not None and row['latestTrigger'] != trigger:
            events.append([round(row['seconds'], 3), row['latestTrigger']])
        trigger = row['latestTrigger']
    if start is not None:
        longest = max(longest, rows[-1]['seconds'] - start)
    def first(condition):
        return next((round(r['seconds'], 3) for r in rows if condition(r)), None)
    return dict(build=rows[0]['build'], seconds=round(rows[-1]['seconds'], 3),
                first_verified_seconds=first(lambda r: r['reason'] == 'ok'),
                first_live_seconds=first(lambda r: r['preview'] == 'live' and r['armed']),
                frozen_frames=frozen, longest_freeze_seconds=round(longest, 3),
                skipped_video_frames=sum(r['videoIndex'] == -1 for r in rows),
                snap_candidates_after_first_frame=rows[-1]['snapDetections']-rows[0]['snapDetections'],
                trigger_changes=events)

if __name__ == '__main__':
    print(json.dumps(summarize([json.loads(s) for s in Path(sys.argv[1]).read_text().splitlines()]), indent=2))
