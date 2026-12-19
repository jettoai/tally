"""The window-status v1 contract replayed through the real CLI entry (B-6051, c3).

Every CLI row of tests/supervisor/fixtures/window-status-v1.jsonl is laid out in an isolated home and
run as `<tally binary> session window-status ...` in a subprocess. It must exit and answer exactly as
the row says, and the isolated tree must be byte for byte the same before and after the query (zero
writes). A process a row needs alive is a real `sleep`, its kernel start time read the way the query
reads it (proc_pidinfo, PROC_PIDTBSDINFO); a dead one is a reaped `/usr/bin/true`.
windowstatuschecks.swift replays the same rows in-process.

Consumer rows exercise `window_state`, the reference reading for a caller such as a board (it does
not ship in TallyCLI): an older Tally, a missing command, a timeout, a non-zero exit, invalid JSON, a
missing or other version, or a state or reason it does not know all read as unknown; an unknown
optional field is ignored. The same reading is applied to every real CLI answer as well.

Usage: windowstatuscontract.py <tally binary>
"""
import ctypes
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
FIXTURE = os.path.join(HERE, "fixtures", "window-status-v1.jsonl")
SOURCE = os.path.join(HERE, "..", "..", "TallyCLI", "SessionWindowStatus.swift")
# The state each v1 reason belongs to (docs/session-window-status.md); anything else is unknown.
REASONS = {"window_ready": "online", "window_ended": "confirmed_closed", "transitioning": "unknown",
           "binding_unverified": "unknown", "monitor_unavailable": "unknown", "binding_missing": "unknown",
           "read_failed": "unknown", "origin_id_missing": "unknown", "window_not_found": "unknown",
           "identity_conflict": "unknown"}


def read_answer(rc, stdout):
    """A caller's reading of one finished query: the state, or unknown when it cannot be trusted."""
    if rc != 0:
        return "unknown"
    try:
        answer = json.loads(stdout)
    except ValueError:
        return "unknown"
    if not isinstance(answer, dict) or type(answer.get("version")) is not int or answer["version"] != 1:
        return "unknown"
    state = REASONS.get(answer.get("reason"))
    return state if state is not None and state == answer.get("state") else "unknown"


def window_state(argv, timeout=10):
    """The whole reference consumer: run the query with a deadline and read it."""
    try:
        done = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired):
        return "unknown"
    return read_answer(done.returncode, done.stdout)


libsystem = ctypes.CDLL("/usr/lib/libSystem.B.dylib")


def generation(pid):
    """SessionMonitoring.generation: the kernel start time in microseconds (struct proc_bsdinfo)."""
    info = ctypes.create_string_buffer(136)
    assert libsystem.proc_pidinfo(pid, 3, ctypes.c_uint64(0), info, 136) == 136, pid
    seconds, micros = struct.unpack_from("=QQ", info.raw, 120)
    return seconds * 1_000_000 + micros


def fill(line, values):
    for name, value in values.items():
        line = line.replace('"{%s:n}"' % name, str(value)).replace("{%s}" % name, str(value))
    return json.loads(line)


def tree(root):
    rows = []
    for base, dirs, files in os.walk(root):
        for name in dirs + files:
            path = os.path.join(base, name)
            info = os.lstat(path)
            content = open(path, "rb").read() if os.path.isfile(path) else None
            rows.append((path, info.st_size, info.st_mtime_ns, info.st_ino, content))
    return sorted(rows)


def write(path, data):
    with open(path, "w", encoding="utf-8") as out:
        out.write(data if isinstance(data, str) else json.dumps(data))


binary = os.path.abspath(sys.argv[1])
failures = 0


def check(name, ok, detail=""):
    global failures
    print(("PASS: " if ok else "FAIL: ") + name)
    if not ok:
        failures += 1
        print("  " + detail)


lines = [line for line in open(FIXTURE, encoding="utf-8").read().splitlines() if line]
raw = [json.loads(line) for line in lines]
source = open(SOURCE, encoding="utf-8").read()
derived = set(re.findall(r'reason: "([a-z_]+)"', source)) | set(re.findall(r'unknown\("([a-z_]+)"\)', source))
covered = {row["expectedJSON"]["reason"] for row in raw if not row.get("consumer") and "reason" in row["expectedJSON"]}
check("window-status contract: the consumer table and the fixture cover every reason the query can give (%d)"
      % len(derived), derived == set(REASONS) and derived <= covered,
      "source %s, table %s, fixture %s" % (sorted(derived), sorted(REASONS), sorted(covered)))
codes = {row["expectedJSON"]["error"]["code"] for row in raw if not row.get("consumer") and "error" in row["expectedJSON"]}
check("window-status contract: the fixture covers both rc 2 errors",
      {"invalid_arguments", "unsupported_version"} <= codes, str(codes))

root = tempfile.mkdtemp(prefix="tally-window-status-contract-")
real_windows = os.path.expanduser("~/.tally/codex-windows")
real_windows_before = os.path.exists(real_windows)
sleepers = []
env = {k: v for k, v in os.environ.items() if not k.startswith("TALLY_")}
try:
    dead = subprocess.Popen(["/usr/bin/true"])
    dead.wait()
    for index, line in enumerate(lines):
        row = raw[index]
        if row.get("consumer"):
            sim = row["simulate"]
            if sim.get("missing"):
                argv = [os.path.join(root, "no-such-tally"), "session", "window-status", "--version", "1"]
            else:
                argv = ["/bin/sh", "-c", 'printf "%s" "$1"; printf "%s" "$2" >&2; sleep "$3"; exit "$4"', "sh",
                        sim.get("stdout", ""), sim.get("stderr", ""), str(sim.get("sleep", 0)), str(sim["rc"])]
            state = window_state(argv, timeout=1)
            check("window-status consumer %s reads %s" % (row["case"], row["expectedState"]),
                  state == row["expectedState"], "read " + state)
            continue
        home = os.path.join(root, "row-%d" % index)
        state_dir = os.path.join(home, ".tally", "supervisor-state")
        windows = os.path.join(home, ".tally", "codex-windows", "v1")
        os.makedirs(state_dir)
        os.makedirs(windows)
        rollout = os.path.join(home, "rollout.jsonl")
        write(rollout, '{"type":"session_meta"}\n')
        live = raw[index]["setup"].get("live", [])
        procs = {role: subprocess.Popen(["/bin/sleep", "60"]) for role in live}
        sleepers += procs.values()
        pids = {role: procs[role].pid if role in procs else dead.pid for role in ("supervisor", "child")}
        info = os.stat(rollout)
        values = {"sid": "11111111-1111-4111-8111-111111111111", "cwd": "/fixture/repo/subdir",
                  "windowId": "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
                  "supervisorPid": pids["supervisor"], "childPid": pids["child"],
                  "supervisorStart": generation(pids["supervisor"]) if "supervisor" in procs else 1700000000000001,
                  "childStart": generation(pids["child"]) if "child" in procs else 1700000000000002,
                  "rollout": rollout, "rolloutInode": info.st_ino, "rolloutSize": info.st_size}
        row = fill(line, values)
        setup = row["setup"]
        record = os.path.join(windows, values["windowId"] + ".json")
        if "record" in setup:
            write(record, setup["record"])
        if "recordRaw" in setup:
            write(record, setup["recordRaw"])
        sup = str(pids["supervisor"])
        if "monitoring" in setup:
            write(os.path.join(state_dir, sup + ".monitoring"), setup["monitoring"])
        if "presence" in setup:
            write(os.path.join(state_dir, sup), setup["presence"])
        if "binding" in setup:
            write(os.path.join(state_dir, sup + ".codex-binding"), setup["binding"])
        if setup.get("removeRollout"):
            os.unlink(rollout)
        before = tree(root)
        run_env = dict(env, HOME=home, CFFIXED_USER_HOME=home)
        done = subprocess.run([binary] + row["argv"], env=run_env, capture_output=True, text=True, timeout=10)
        after = tree(root)
        try:
            answer = json.loads(done.stdout)
        except ValueError:
            answer = None
        expected_state = row["expectedJSON"].get("state", "unknown")
        check("window-status contract %s: exit %d and the expected JSON from the real CLI" % (row["case"], row["expectedExit"]),
              done.returncode == row["expectedExit"] and answer == row["expectedJSON"]
              and len(done.stdout.splitlines()) == 1,
              "exit %d stdout %r" % (done.returncode, done.stdout))
        check("window-status contract %s: the reference consumer reads %s" % (row["case"], expected_state),
              read_answer(done.returncode, done.stdout) == expected_state)
        check("window-status contract %s: the query wrote nothing" % row["case"], before == after,
              str(sorted(set(before) ^ set(after))[:3]))
        for proc in procs.values():
            proc.kill()
            proc.wait()
    check("window-status contract: the real home's window records were not touched",
          os.path.exists(real_windows) == real_windows_before)
finally:
    for proc in sleepers:
        if proc.poll() is None:
            proc.kill()
            proc.wait()
    shutil.rmtree(root, ignore_errors=True)
sys.exit(1 if failures else 0)
