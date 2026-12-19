#!/usr/bin/env python3
"""Stand-in for the Claude Code CLI in the supervisor soak: announces itself, writes a transcript the
supervisor's tick can find, then sits quiet.

It never talks to a service. Any subcommand is a fixture failure (the supervisor must launch it as an
interactive session only).
"""
import json
import os
import signal
import sys
import time
import uuid

READY = os.path.join(os.path.dirname(os.path.abspath(__file__)), "ready.json")
args = sys.argv[1:]
bad = [a for a in args if a in ("update", "doctor", "install", "login", "logout", "mcp", "config")]
record = {"pid": os.getpid(), "ppid": os.getppid(), "args": args, "tty": os.ttyname(0) if os.isatty(0) else None,
          "home": os.environ.get("HOME"), "config": os.environ.get("CLAUDE_CONFIG_DIR"), "bad": bad}
with open(READY + ".tmp", "w") as out:
    json.dump(record, out)
os.replace(READY + ".tmp", READY)
if bad:
    sys.exit(98)
cwd = os.getcwd()
slug = "".join(c if c.isalnum() else "-" for c in cwd)
folder = os.path.join(os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(os.environ["HOME"], ".claude"), "projects", slug)
os.makedirs(folder, exist_ok=True)
session = str(uuid.uuid4())
stamp = time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime())
with open(os.path.join(folder, session + ".jsonl"), "w") as out:
    out.write(json.dumps({"type": "user", "cwd": cwd, "sessionId": session, "timestamp": stamp,
                          "message": {"role": "user", "content": "hello"}}) + "\n")
    out.write(json.dumps({"type": "assistant", "cwd": cwd, "sessionId": session, "timestamp": stamp,
                          "message": {"role": "assistant", "model": "claude-fake",
                                      "content": [{"type": "text", "text": "hi"}]}}) + "\n")
signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
signal.signal(signal.SIGHUP, lambda *_: sys.exit(0))
while True:
    time.sleep(3600)
