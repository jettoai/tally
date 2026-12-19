#!/usr/bin/env python3
"""Stand-in for the Codex CLI in the supervisor soak: announces itself, then sits quiet.

It never talks to a service. `update` or any other subcommand is a fixture failure (the supervisor
must launch it as an interactive session only).
"""
import json
import os
import signal
import sys
import time

READY = os.path.join(os.path.dirname(os.path.abspath(__file__)), "ready.json")
args = sys.argv[1:]
bad = [a for a in args if a in ("update", "exec", "login", "logout")]
record = {"pid": os.getpid(), "ppid": os.getppid(), "args": args, "tty": os.ttyname(0) if os.isatty(0) else None,
          "home": os.environ.get("HOME"), "bad": bad}
with open(READY + ".tmp", "w") as out:
    json.dump(record, out)
os.replace(READY + ".tmp", READY)
if bad:
    sys.exit(98)
signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
signal.signal(signal.SIGHUP, lambda *_: sys.exit(0))
while True:
    time.sleep(3600)
