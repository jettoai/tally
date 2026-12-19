#!/usr/bin/env python3
"""One-off helper kept for provenance: writes the hand-derived `current` / `expected` / `misjudged`
fields into each captured fixture.

`current` is copied from the fixture's own `recorded.board` (what the live supervisor had written to
disk), NOT from a replay run. `expected` is the design sheet's answer per class:
  idle / control  -> card 閒置可接話, no wait event, nobody to wait for
  background      -> card 跑中含背景, no wait event, nobody to wait for
"""
import glob, json, sys

for path in sorted(glob.glob(sys.argv[1] + "/*.json")):
    fx = json.load(open(path))
    board = fx["recorded"]["board"]
    wait_open = fx["recorded"]["waitOpen"]
    soft = board["noticeType"] == "idle_prompt"
    fx["current"] = {
        "state": board["state"],
        "wait": "soft" if soft else None,
        "waitingOnPerson": False,
        "quiet": "quiet" if board["quiet"] else "busy",
        "events": ["wait.opened %s/%s" % (wait_open["kind"], wait_open["confidence"])] if wait_open else [],
    }
    background = fx["class"] == "background"
    fx["expected"] = {"card": "跑中含背景" if background else "閒置可接話", "events": [], "waitingOnPerson": False}
    cur_card = {"working": "跑中", "idle": "閒置可接話", "blocked": "等你(blocked)"}[board["state"]]
    fx["misjudged"] = cur_card != fx["expected"]["card"] or fx["current"]["events"] != [] \
        or fx["current"]["waitingOnPerson"] is not False
    with open(path, "w") as f:
        json.dump(fx, f, indent=1, sort_keys=True); f.write("\n")
    print(fx["id"], fx["current"]["state"], fx["misjudged"])
