#!/usr/bin/env python3
# Stands in for the Swift supervisor at Contents/Helpers/swift/tally in tests/run-keeper-tests.sh.
# Like the real one it starts its agent in ITS OWN process group with TALLY_SUPERVISOR_PID and
# TALLY_SUPERVISOR_STARTED_AT in the agent's environment (SupervisorRuntime.swift), and publishes
# its pids to $FAKE_DIR/state.json. Beside the agent it starts the processes the keeper must NOT
# touch: a same-group process with no marker (the `tee` of `tally claude | tee`), a marked process in
# another group, a marked same-group process whose start time is not the supervisor's (a reused
# pid), and, when FAKE_PANE is set, a whole --keep-running pane in its own tmux server.
# SIGUSR1: exit 0 leaving everything behind. SIGUSR2/SIGTERM/SIGHUP: stop the agent, exit 0.
import ctypes, json, os, signal, struct, subprocess, sys, time

here = os.path.dirname(os.path.abspath(__file__))
state_dir = os.environ["FAKE_DIR"]

def start_us(pid):
    buf = ctypes.create_string_buffer(136)  # proc_bsdinfo; start time at 120 (sec) and 128 (usec)
    if ctypes.CDLL(None).proc_pidinfo(pid, 3, 0, buf, 136) != 136:
        raise SystemExit("cannot read own start time")
    sec, usec = struct.unpack_from("QQ", buf, 120)
    return sec * 1_000_000 + usec

me, mine = os.getpid(), start_us(os.getpid())
base = {k: v for k, v in os.environ.items() if not k.startswith("TALLY_SUPERVISOR")}
marked = dict(base, TALLY_SUPERVISOR_PID=str(me), TALLY_SUPERVISOR_STARTED_AT=str(mine))
stale = dict(base, TALLY_SUPERVISOR_PID=str(me), TALLY_SUPERVISOR_STARTED_AT=str(mine + 1))
sleeper = [sys.executable, "-c", "import time; time.sleep(60)"]
pids = {
    "supervisor": me,
    "keeper": os.getppid(),
    "child": os.posix_spawn(sys.executable, [sys.executable, here + "/fake_child.py"], marked),
    "tee": os.posix_spawn(sys.executable, sleeper, base),
    "otherpg": os.posix_spawn(sys.executable, sleeper, marked, setpgroup=0),
    "stale": os.posix_spawn(sys.executable, sleeper, stale),
}
if os.environ.get("FAKE_PANE"):
    pane_dir = state_dir + "/pane"
    os.makedirs(pane_dir)
    pane_env = dict(os.environ, FAKE_DIR=pane_dir, FAKE_PANE="", TMUX_TMPDIR=pane_dir)
    subprocess.run(["tmux", "-S", pane_dir + "/s", "-f", "/dev/null", "new-session", "-d", "-x", "80", "-y", "24",
                    "--", os.environ["FAKE_ENTRY"], "claude"], env=pane_env, check=True)
    for _ in range(100):
        if os.path.exists(pane_dir + "/state.json"):
            break
        time.sleep(0.1)
    pids["pane"] = json.load(open(pane_dir + "/state.json"))
json.dump(pids, open(state_dir + "/state.tmp", "w"))
os.rename(state_dir + "/state.tmp", state_dir + "/state.json")

def stop_and_exit(*_):
    os.kill(pids["child"], signal.SIGTERM)
    os.waitpid(pids["child"], 0)
    os._exit(0)

signal.signal(signal.SIGUSR1, lambda *_: os._exit(0))
for sig in (signal.SIGUSR2, signal.SIGTERM, signal.SIGHUP):
    signal.signal(sig, stop_and_exit)
while True:
    signal.pause()
