#!/usr/bin/env python3
"""Reports ShyDock's reaction times from a testwindow log and a ShyDock debug log.

usage: latency.py <testwindow.log> <shydock.log>

Hide latency: from the first frame where the test window overlaps the Dock to
ShyDock hiding it. Show latency: from the frame where the window stops
overlapping (or closes) to ShyDock showing the Dock. A negative hide latency
means ShyDock hid the Dock before the window reached it (predictive hide).
"""
import re
import statistics
import sys

test_log, dock_log = sys.argv[1], sys.argv[2]

dock = None
events = []  # (time, "hide" | "show")
for line in open(dock_log):
    m = re.match(r"\[ShyDock ([\d.]+)\] (.*)", line)
    if not m:
        continue
    t, msg = float(m.group(1)), m.group(2)
    f = re.search(r"dock frame Optional\(\(([-\d.]+), ([-\d.]+), ([-\d.]+), ([-\d.]+)\)\)", msg) or \
        re.search(r"dock frame \(([-\d.]+), ([-\d.]+), ([-\d.]+), ([-\d.]+)\)", msg)
    if f:
        dock = tuple(map(float, f.groups()))
    elif msg.startswith("hide"):
        events.append((t, "hide"))
    elif msg.startswith("show"):
        events.append((t, "show"))

if dock is None:
    sys.exit("no dock frame in ShyDock log")


def overlaps(x, y, w, h):
    dx, dy, dw, dh = dock
    return x < dx + dw and x + w > dx and y < dy + dh and y + h > dy


frames = []
for line in open(test_log):
    parts = line.split()
    if len(parts) == 6:
        frames.append((float(parts[0]), parts[1], *map(float, parts[2:])))

results = {}
prev_over = False
pending = None  # (scenario, start time, expected event)
for t, ev, x, y, w, h in frames:
    over = ev != "close" and overlaps(x, y, w, h)
    if over and not prev_over and ev in ("drag-in", "jump-in"):
        pending = (ev, t, "hide")
    elif prev_over and not over:
        pending = (ev, t, "show")
    else:
        prev_over = over
        continue
    prev_over = over
    scenario, start, want = pending
    # The matching reaction is the first ShyDock event of the right kind
    # after the previous scenario began (allows for predictive hides).
    window_start = start - 0.25
    reaction = next((et for et, kind in events if kind == want and et >= window_start), None)
    if reaction is not None:
        results.setdefault(scenario, []).append((reaction - start) * 1000)

print(f"Dock frame: {dock}")
for scenario in ("drag-in", "jump-in", "drag-out", "close"):
    vals = results.get(scenario, [])
    if not vals:
        print(f"{scenario:9}  no data")
        continue
    kind = "hide" if scenario.endswith("in") else "show"
    print(f"{scenario:9}  {kind}  median {statistics.median(vals):6.0f} ms   "
          f"worst {max(vals):6.0f} ms   (n={len(vals)})")
