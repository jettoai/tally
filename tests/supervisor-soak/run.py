#!/usr/bin/env python3
"""Supervisor soak: does the Codex supervisor's main-thread stack stay flat while it idles?

Runs a built `tally` (any arm64 build, including an installed release) as `tally codex --new` under an
outer pty, in an isolated HOME with a fake `codex` that sits quiet, so the supervisor takes its real
20 ms idle path (relay pump plus a tick every quarter second). Every --interval seconds it reads the
supervisor's main-thread stack row (`Stack ... thread 0`, not the guard row) from `vmmap` and the
supervisor's CPU time from `ps`. A stack that grows with time is the 2026-12-06/07 crash shape
(16 bytes per loop pass, 0.85.138): the verdict compares growth against the 64 KB ceiling.

    run.py --binary PATH --label NAME --seconds 1800 --out DIR

Exit: 0 flat (GREEN), 1 stack grew (RED), 2 no valid evidence (the run itself failed). Not named
run-*-tests.sh on purpose: run-all-tests.sh must not pick up a 30-minute run.
"""
import argparse
import fcntl
import hashlib
import json
import os
import pty
import select
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time

CEILING_KB = 64          # growth allowed between the first and last samples after warm-up
WARMUP_SECONDS = 60      # first touches of the tick paths grow the stack once; not a leak
MIN_CPU_SECONDS = 1.0    # the supervisor must really have been running its loop
# The Claude soak is a gate with its numbers fixed here: 0.85.141 leaked about 1.2 KiB a pass, one pass
# every 2 s, so 25 minutes after the warm-up is about 0.9 MB against a 16 KB ceiling. A shorter run
# shrinks that margin and is reported as NOT A GATE (exit 2), never as green.
CLAUDE_SECONDS = 1800
CLAUDE_WARMUP_SECONDS = 300
CLAUDE_CEILING_KB = 16
CLAUDE_MIN_CPU_SECONDS = 0.5     # measured 0.7 ms of CPU per second on this fixture (about 1.2 s over 30 min); a loop that never ticks adds ~0


def kb(text):
    if text[-1] in "KMG":
        return float(text[:-1]) * {"K": 1, "M": 1024, "G": 1024 * 1024}[text[-1]]
    return float(text) / 1024


def main_stack_kb(pid):
    """resident + swapped of the main thread's stack row, in KB, or None."""
    out = subprocess.run(["/usr/bin/vmmap", str(pid)], capture_output=True, text=True, timeout=60).stdout
    for line in out.splitlines():
        if line.startswith("Stack ") and "thread 0" in line and "Guard" not in line:
            fields = line[line.index("[") + 1:line.index("]")].split()
            return kb(fields[1]) + kb(fields[3])
    return None


def cpu_seconds(pid):
    text = ps_field(pid, "cputime")
    if not text:
        return None
    parts = text.split(":")
    return sum(float(p) * 60 ** i for i, p in enumerate(reversed(parts)))


def ps_field(pid, field):
    return subprocess.run(["/bin/ps", "-o", field + "=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as source:
        for block in iter(lambda: source.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def slope_per_minute(points):
    n = len(points)
    mx = sum(t for t, _ in points) / n
    my = sum(v for _, v in points) / n
    den = sum((t - mx) ** 2 for t, _ in points)
    return sum((t - mx) * (v - my) for t, v in points) / den * 60 if den else 0.0


def published_conversation(path):
    """The id line of a last-conversation record (line 1; line 2, when present, is the account)."""
    with open(path) as fh:
        return fh.readline().strip()


def claude_bound_transcript(home, config):
    """Whether the supervisor published a last-conversation id that is a transcript the fake wrote."""
    folder = os.path.join(home, ".tally", "last-conversation")
    published = {published_conversation(os.path.join(folder, f)) for f in os.listdir(folder)} if os.path.isdir(folder) else set()
    written = set()
    projects = os.path.join(config, "projects")
    for slug in os.listdir(projects) if os.path.isdir(projects) else []:
        written.update(f[:-6] for f in os.listdir(os.path.join(projects, slug)) if f.endswith(".jsonl"))
    return bool(published & written)


def median(values):
    ordered = sorted(values)
    return ordered[len(ordered) // 2]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--binary", required=True)
    ap.add_argument("--label", required=True)
    ap.add_argument("--seconds", type=int, default=1800)
    ap.add_argument("--interval", type=int, default=30)
    ap.add_argument("--out", required=True)
    ap.add_argument("--provider", choices=("codex", "claude"), default="codex")
    ap.add_argument("--via", choices=("launch", "resupervise"), default="launch",
                    help="claude only: `tally claude` (first start) or `tally __resupervise` (the exec'd image)")
    args = ap.parse_args()
    claude = args.provider == "claude"
    ceiling = CLAUDE_CEILING_KB if claude else CEILING_KB
    warmup = CLAUDE_WARMUP_SECONDS if claude else WARMUP_SECONDS
    os.makedirs(args.out, exist_ok=True)
    report = {"label": args.label, "provider": args.provider, "via": args.via if claude else None,
              "seconds": args.seconds, "interval": args.interval, "ceiling_kb": ceiling}
    invalid = []

    archs = subprocess.run(["/usr/bin/lipo", "-archs", args.binary], capture_output=True, text=True).stdout.split()
    report["archs"] = archs
    if "arm64" not in archs:
        print("INVALID: binary has no arm64 slice", file=sys.stderr)
        return 2
    root = tempfile.mkdtemp(prefix="tally-soak-")
    os.chmod(root, 0o700)
    home, cwd, bindir, tmp = (os.path.join(root, d) for d in ("home", "cwd", "bin", "tmp"))
    for d in (home, cwd, bindir, tmp):
        os.makedirs(d, mode=0o700)
    copy = os.path.join(bindir, "tally")
    shutil.copy2(args.binary, copy)
    report["sha256"] = sha256(copy)
    report["source_sha256"] = sha256(args.binary)
    fake = os.path.join(bindir, args.provider)
    with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "fake_%s.py" % args.provider)) as source:
        body = source.read().split("\n", 1)[1]
    with open(fake, "w") as out:
        out.write("#!" + sys.executable + "\n" + body)
    os.chmod(fake, 0o700)
    env = {"HOME": home, "CFFIXED_USER_HOME": home, "CODEX_HOME": os.path.join(home, ".codex"),
           "PATH": bindir + ":/usr/bin:/bin", "TERM": "xterm-256color", "LANG": "en_US.UTF-8", "TMPDIR": tmp}
    os.makedirs(env["CODEX_HOME"], mode=0o700)
    if claude:
        config = os.path.join(home, ".claude-soak")
        os.makedirs(config, mode=0o700)
        if args.via == "launch":
            # `tally claude` supervises only an account it finds in the snapshot the app publishes; with
            # none it runs the bare CLI in place (no supervisor, nothing to measure).
            os.makedirs(os.path.join(home, ".tally"), mode=0o700)
            with open(os.path.join(home, ".tally", "snapshot.json"), "w") as out:
                json.dump({"version": 2, "generatedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                           "accounts": [{"id": "soak", "provider": "claude", "label": "soak", "launchHome": config,
                                         "sessionRemaining": 90, "weeklyRemaining": 90, "isStale": False}]}, out)
            argv = [copy, "claude", "--new"]
        else:
            env["CLAUDE_CONFIG_DIR"] = config
            argv = [copy, "__resupervise", "--id", "soak", "--label", "soak", "--home", config, "--no-follow"]
    else:
        argv = [copy, "codex", "--new", "-c", "check_for_update_on_startup=false"]
    ready_path = os.path.join(bindir, "ready.json")
    samples, pid, fd, child_pid, verdict, code = [], None, None, None, "INVALID", 2
    try:
        pid, fd = pty.fork()
        if pid == 0:
            os.chdir(cwd)
            os.execve(copy, argv, env)
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
        report["supervisor_pid"] = pid
        output = bytearray()

        def drain(timeout):
            while select.select([fd], [], [], timeout)[0]:
                try:
                    chunk = os.read(fd, 65536)
                except OSError:
                    return
                if not chunk:
                    return
                output.extend(chunk)
                timeout = 0

        def alive():
            done, _ = os.waitpid(pid, os.WNOHANG)
            return done == 0

        deadline = time.monotonic() + 90
        ready = None
        while time.monotonic() < deadline and alive():
            drain(0.5)
            if os.path.exists(ready_path):
                ready = json.load(open(ready_path))
                if os.path.exists(os.path.join(home, ".tally", "supervisor-state", str(pid) + (".state" if claude else ".monitoring"))):
                    break
        if ready is None or not alive():
            invalid.append("fake codex never announced itself or the supervisor died: " + output[-400:].decode("utf-8", "replace"))
        else:
            child_pid = ready["pid"]
            report["child"] = ready
            if ready["ppid"] != pid or ready["bad"] or not ready["tty"] or ready["home"] != home:
                invalid.append("child handshake does not match the supervisor: %r" % ready)
            if ps_field(pid, "comm") != copy:
                invalid.append("supervisor image is not the copied binary: " + ps_field(pid, "comm"))
        started = time.monotonic()
        next_sample = started
        while not invalid and time.monotonic() - started <= args.seconds:
            drain(1.0)
            if not alive():
                invalid.append("supervisor exited early")
                break
            if time.monotonic() >= next_sample:
                cpu = cpu_seconds(pid)
                stack = main_stack_kb(pid)
                elapsed = time.monotonic() - started
                if stack is None or cpu is None:
                    invalid.append("could not read the stack row or CPU time at %.0fs" % elapsed)
                    break
                samples.append({"t": round(elapsed, 1), "stack_kb": stack, "cpu_s": cpu})
                print("%s t=%5.0fs stack=%8.1f KB cpu=%.2fs" % (args.label, elapsed, stack, cpu), flush=True)
                next_sample += args.interval
        if not invalid:
            if time.monotonic() - started < args.seconds * 0.99 or len(samples) < 3:
                invalid.append("too few samples: %d" % len(samples))
            elif samples[-1]["cpu_s"] - samples[0]["cpu_s"] < (
                    CLAUDE_MIN_CPU_SECONDS * min(1.0, args.seconds / CLAUDE_SECONDS) if claude
                    else MIN_CPU_SECONDS * min(1.0, args.seconds / 300)):
                invalid.append("supervisor barely ran: cpu delta %.2fs" % (samples[-1]["cpu_s"] - samples[0]["cpu_s"]))
            elif claude and not os.path.exists(os.path.join(home, ".tally", "supervisor-state", str(pid) + ".state")):
                # The tick's deep half (syncSessionState) writes this file; without it the soak measured a
                # supervisor that never got past launch.
                invalid.append("no session state file: the tick never reached syncSessionState")
            elif claude and not claude_bound_transcript(home, config):
                # The crash stack ran through the transcript watcher (locateFile, followFork): a supervisor
                # that never found the fake's transcript did not run that part of the tick.
                invalid.append("the supervisor never bound the fake claude's transcript")
    finally:
        # Only what this run started: the supervisor by its fork pid, the child by the pid it announced,
        # each only while it is still ours (supervisor: our child; fake codex: child of that supervisor).
        if pid:
            if ps_field(pid, "ppid") == str(os.getpid()):
                os.kill(pid, signal.SIGTERM)
                for _ in range(100):
                    try:
                        done, _ = os.waitpid(pid, os.WNOHANG)
                    except ChildProcessError:
                        break
                    if done:
                        break
                    time.sleep(0.1)
                else:
                    os.kill(pid, signal.SIGKILL)
        if child_pid and root in ps_field(child_pid, "args"):
            os.kill(child_pid, signal.SIGKILL)
        if fd is not None:
            os.close(fd)
        shutil.rmtree(root, ignore_errors=True)

    report["samples"] = samples
    report["invalid"] = invalid
    if not invalid:
        steady = [s for s in samples if s["t"] >= min(warmup, args.seconds / 3)]
        head, tail = steady[:3], steady[-3:]
        growth = median([s["stack_kb"] for s in tail]) - median([s["stack_kb"] for s in head])
        slope = slope_per_minute([(s["t"], s["stack_kb"]) for s in steady])
        report.update(growth_kb=growth, slope_kb_per_min=slope, cpu_seconds=samples[-1]["cpu_s"] - samples[0]["cpu_s"])
        verdict, code = ("GREEN", 0) if growth <= ceiling else ("RED", 1)
        if claude and args.seconds != CLAUDE_SECONDS:
            verdict, code = "NOT-A-GATE(%s, %ds)" % (verdict, args.seconds), 2
    report["verdict"] = verdict
    with open(os.path.join(args.out, args.label + ".json"), "w") as out:
        json.dump(report, out, indent=1)
    with open(os.path.join(args.out, args.label + ".csv"), "w") as out:
        out.write("t_seconds,stack_kb,cpu_seconds\n")
        for s in samples:
            out.write("%s,%s,%s\n" % (s["t"], s["stack_kb"], s["cpu_s"]))
    print("%s verdict=%s growth_kb=%s slope_kb_per_min=%s invalid=%s" % (
        args.label, verdict, report.get("growth_kb"), report.get("slope_kb_per_min"), invalid), flush=True)
    return code


if __name__ == "__main__":
    sys.exit(main())
