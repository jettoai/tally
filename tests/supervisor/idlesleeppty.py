"""Idle sleep through the real supervisor (`runSupervised`) on a private pty and an isolated HOME.

The fixture is the supervisor test binary in `--idle-sleep-pty-fixture` mode: the REAL supervisor, the
REAL station and terminal handling, with only the evidence decision replaced (an `eligible` file under
HOME says yes) and its cadence shortened. The child is a stand-in Claude (a shell script) that logs its
argv, writes a transcript, and puts the pty in raw mode like a TUI. Nothing here touches the user's
tmux, terminal, home or supervisors, and nothing is killed by name: only pids this script started.

Each scenario states what it asserts; the three that decide whether sleep is real are in `scenario_sleep`:
the supervisor and its pane SURVIVE the TERM, the terminal is back in canonical mode with the prompt
printed, and Enter starts a child whose argv is `--resume <the same session id>`.
"""
import json
import os
import pty
import plistlib
import select
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import fcntl
import time

binary = sys.argv[1]
SID = "0f5c3a52-7d3c-4c52-9d6a-1b2c3d4e5f60"
failures = 0
live = []


def check(name, ok):
    global failures
    print(("PASS: " if ok else "FAIL: ") + name)
    if not ok:
        failures += 1


FAKE = """#!/bin/sh
log="$FAKE_LOG"
echo "START $$ $*" >> "$log"
sid="$FAKE_SID"
[ "$1" = "--resume" ] && sid="$2"
mkdir -p "$FAKE_PROJECT_DIR"
printf '{"type":"user","timestamp":"2026-01-01T00:00:00.000Z","message":{"content":"x"}}\\n' >> "$FAKE_PROJECT_DIR/$sid.jsonl"
stty raw -echo
trap 'echo "TERM $$" >> "$log"; [ -e "$FAKE_HOME/ignore-term" ] || exit 143' TERM
while [ ! -e "$FAKE_HOME/fake-exit" ]; do sleep 0.2; done
echo "EXIT $$" >> "$log"
exit 0
"""


class Window:
    def __init__(self, enabled=True, executable=binary, agent=FAKE):
        self.home = tempfile.mkdtemp(prefix="idlesleep-")
        os.makedirs(self.home + "/.tally")
        self.fake = self.home + "/fake-claude"
        with open(self.fake, "w") as f:
            f.write(agent)
        os.chmod(self.fake, 0o755)
        self.log = self.home + "/fake.log"
        open(self.log, "w").close()
        self.settings(enabled)
        env = {"PATH": "/usr/bin:/bin", "HOME": self.home, "CFFIXED_USER_HOME": self.home, "TERM": "xterm-256color",
               "FAKE_LOG": self.log, "FAKE_SID": SID, "FAKE_HOME": self.home}
        self.out = bytearray()
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.execve(executable, [executable, "--idle-sleep-pty-fixture", self.fake], env)
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
        live.append(self)

    def settings(self, enabled):
        with open(self.home + "/.tally/idle-sleep.json", "w") as f:
            json.dump({"enabled": enabled, "lineHours": 12, "mainHours": 24, "excludePM": True}, f)

    def drain(self):
        while select.select([self.fd], [], [], 0)[0]:
            try:
                chunk = os.read(self.fd, 4096)
            except OSError:
                return
            if not chunk:
                return
            self.out += chunk

    def wait_for(self, label, predicate, timeout=25):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            self.drain()
            if predicate():
                return True
            time.sleep(0.05)
        print("  (timed out waiting for %s)" % label)
        return False

    def settle(self, seconds):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            self.drain()
            time.sleep(0.05)

    def alive(self, pid=None):
        try:
            os.kill(pid or self.pid, 0)
            return True
        except OSError:
            return False

    def reaped(self):
        try:
            done, status = os.waitpid(self.pid, os.WNOHANG)
        except ChildProcessError:
            return True
        if done:
            self.status = status
        return bool(done)

    def log_lines(self, tag=None):
        with open(self.log) as f:
            lines = f.read().splitlines()
        return [l for l in lines if tag is None or l.startswith(tag + " ")]

    def starts(self):
        return self.log_lines("START")

    def child_pid(self, n=-1):
        return int(self.starts()[n].split()[1])

    def flag(self, name, on=True):
        path = self.home + "/" + name
        if on:
            open(path, "w").close()
        elif os.path.exists(path):
            os.remove(path)

    def state(self):
        try:
            with open("%s/.tally/supervisor-state/%d.state" % (self.home, self.pid)) as f:
                return json.load(f)
        except (OSError, ValueError):
            return None

    def shadow(self):
        try:
            with open(self.home + "/.tally/idle-sleep-shadow.log") as f:
                return [json.loads(l) for l in f.read().splitlines() if l]
        except (OSError, ValueError):
            return []

    def handoff(self):
        try:
            with open(self.home + "/.tally/handoff.log") as f:
                return f.read()
        except OSError:
            return ""

    def lflag(self):
        return termios.tcgetattr(self.fd)[3]

    def text(self):
        return self.out.decode("utf-8", "replace")

    def start_up(self):
        return self.wait_for("first child", lambda: len(self.starts()) == 1 and os.path.exists(
            "%s/acct/projects" % self.home))

    def cleanup(self):
        for child in self.log_lines("START"):
            try:
                os.kill(int(child.split()[1]), signal.SIGKILL)
            except OSError:
                pass
        try:
            os.kill(self.pid, signal.SIGKILL)
            os.waitpid(self.pid, 0)
        except (OSError, ChildProcessError):
            pass
        os.close(self.fd)
        shutil.rmtree(self.home, ignore_errors=True)


PROMPT = "Sleeping after 12 hours idle. Press Enter to resume."


def go_to_sleep(w, residual=False):
    """Eligible plus a stray Enter queued while the child is in raw mode; returns once the prompt shows."""
    w.start_up()
    w.wait_for("raw mode", lambda: not (w.lflag() & termios.ICANON))
    if residual:
        os.write(w.fd, b"\n\n")
    w.flag("eligible")
    return w.wait_for("sleeping prompt", lambda: PROMPT in w.text())


def scenario_sleep():
    print("-- sleep, stay in the pane, wake on Enter")
    w = Window()
    check("precondition: the stand-in child left the pty in raw mode", w.start_up() and w.wait_for(
        "raw", lambda: not (w.lflag() & termios.ICANON)))
    old_child = w.child_pid()
    check("the prompt line is printed", go_to_sleep(w, residual=True))
    w.wait_for("child gone", lambda: not w.alive(old_child))
    check("the child was reaped after the TERM", not w.alive(old_child))
    check("the supervisor is still alive (same pid, same pane)", w.alive() and not w.reaped())
    check("exactly one TERM reached the child", len(w.log_lines("TERM")) == 1)
    check("the child received no second start by itself", len(w.starts()) == 1)
    state = w.state() or {}
    check("state is sleeping with no child pid", state.get("state") == "sleeping" and state.get("childPid") in (None, 0))
    check("the terminal is back in canonical mode with echo", bool(w.lflag() & termios.ICANON) and bool(w.lflag() & termios.ECHO))
    check("a stray Enter the dead child left queued does not wake the window", (w.settle(4) or True) and len(w.starts()) == 1)
    shadow = w.shadow()
    check("the shadow log has one eligible line for an anonymous window",
          len(shadow) >= 1 and shadow[-1]["decision"] == "eligible" and shadow[-1]["enabled"] is True
          and len(shadow[-1]["window"]) == 12 and SID not in json.dumps(shadow))
    check("the audit line says a TERM was sent", w.handoff().count("idle-sleep term-sent") == 1)
    os.write(w.fd, b"\n")
    check("Enter starts a second child", w.wait_for("second child", lambda: len(w.starts()) == 2))
    second = w.starts()[-1].split()
    # the supervisor adds its SessionStart hook in front of the original arguments (`--settings <json>`)
    check("its argv is --resume <the same session id>", second[-2:] == ["--resume", SID])
    check("it is a new process under the same supervisor", int(second[1]) != old_child and w.alive())
    w.wait_for("state moves on", lambda: (w.state() or {}).get("state") != "sleeping")
    check("the sleeping state is replaced once the new child runs", (w.state() or {}).get("state") != "sleeping")
    w.settle(6)
    check("a woken window is not put back to sleep at once (still eligible, no second TERM)",
          len(w.log_lines("TERM")) == 1 and any(s["reason"] == "woken_recently" for s in w.shadow()))
    check("nothing woke it without a keypress while asleep", len(w.starts()) == 2)
    w.cleanup()


def scenario_natural_exit():
    print("-- the child exits by itself: the supervisor leaves as it always did")
    w = Window()
    w.start_up()
    w.flag("fake-exit")
    check("the supervisor exits after the child", w.wait_for("exit", w.reaped, 15))
    check("no sleep prompt was printed", PROMPT not in w.text())
    w.cleanup()


def scenario_signals(sig, name):
    print("-- external %s while asleep" % name)
    w = Window()
    check("asleep first", go_to_sleep(w))
    os.kill(w.pid, sig)
    check("the supervisor ends through its exit path", w.wait_for("exit", w.reaped, 15))
    check("its state file is gone", w.state() is None)
    w.cleanup()


def scenario_term_timeout():
    print("-- the child ignores the TERM")
    w = Window()
    w.flag("ignore-term")
    check("eligible", w.start_up() and w.wait_for("raw", lambda: not (w.lflag() & termios.ICANON)))
    w.flag("eligible")
    check("the timeout is logged once", w.wait_for("timeout", lambda: "idle-sleep term-timeout" in w.handoff(), 20))
    w.settle(8)
    child = w.child_pid()
    check("one TERM only, never resent, and the child is not killed", len(w.log_lines("TERM")) == 1 and w.alive(child))
    check("the failure line is written once", w.handoff().count("idle-sleep term-timeout") == 1)
    check("the supervisor and its child both stay", w.alive() and PROMPT not in w.text())
    os.kill(child, signal.SIGKILL)
    check("when the child finally ends it still counts as the sleep that was asked for",
          w.wait_for("prompt", lambda: PROMPT in w.text()))
    w.cleanup()


def scenario_resume_failure():
    print("-- Enter when claude cannot be started keeps the prompt")
    w = Window()
    check("asleep first", go_to_sleep(w))
    os.chmod(w.fake, 0o000)
    os.write(w.fd, b"\n")
    check("it says why and waits", w.wait_for("message", lambda: "Cannot resume: claude cannot be found" in w.text()))
    check("the supervisor stayed and started nothing", w.alive() and len(w.starts()) == 1)
    os.chmod(w.fake, 0o755)
    os.write(w.fd, b"\n")
    check("Enter again resumes", w.wait_for("second child", lambda: len(w.starts()) == 2))
    check("with the same session", w.starts()[-1].split()[-2:] == ["--resume", SID])
    w.cleanup()


def scenario_confirm_cancel():
    print("-- a confirm that fails sends nothing")
    w = Window()
    w.start_up()
    w.flag("cancel-confirm")
    w.flag("eligible")
    check("the cancel is on the record", w.wait_for("shadow", lambda: any(s["reason"] == "confirm_failed" for s in w.shadow())))
    w.settle(4)
    check("no TERM, child and supervisor untouched", not w.log_lines("TERM") and w.alive(w.child_pid()) and w.alive())
    w.cleanup()


def scenario_disabled():
    print("-- enabled=false only records")
    w = Window(enabled=False)
    w.start_up()
    w.flag("eligible")
    check("the would-be decision is logged", w.wait_for("shadow", lambda: len(w.shadow()) >= 1))
    w.settle(5)
    shadow = w.shadow()
    check("one eligible line with enabled=false, no repeats", len(shadow) == 1 and shadow[0]["decision"] == "eligible"
          and shadow[0]["enabled"] is False)
    check("zero TERM, nothing asleep", not w.log_lines("TERM") and PROMPT not in w.text())
    w.cleanup()



def scenario_app_update():
    """Swap an isolated bundle under the supervisor and prove that the same job keeps ticking."""
    with tempfile.TemporaryDirectory(prefix="update-pty-") as root:
        def bundle(name, version):
            contents = os.path.join(root, name, "Contents")
            os.makedirs(os.path.join(contents, "Helpers"))
            exe = os.path.join(contents, "Helpers", "tally")
            shutil.copy2(binary, exe)
            with open(os.path.join(contents, "Info.plist"), "wb") as f:
                plistlib.dump({"CFBundleShortVersionString": version, "TallySupervisorFloor": "0.0.0"}, f)
            return exe

        old = bundle("Test.app", "0.85.152")
        bundle("Next.app", "0.85.153")
        agent = FAKE.replace("stty raw -echo", """stty raw -echo
(while [ ! -e "$FAKE_HOME/fake-exit" ] && kill -0 "$$" 2>/dev/null; do
    echo tick >> "$FAKE_HOME/heartbeat"
    sleep 0.2
done) &
echo "JOB $!" >> "$log" """)
        w = Window(enabled=False, executable=old, agent=agent)
        beats = os.path.join(w.home, "heartbeat")
        try:
            if not w.start_up() or not w.wait_for("job start", lambda: w.log_lines("JOB") and os.path.exists(beats)):
                check("update fixture started", False)
                return
            child, job = w.child_pid(), int(w.log_lines("JOB")[0].split()[1])
            os.rename(os.path.join(root, "Test.app"), os.path.join(root, "Previous.app"))
            os.rename(os.path.join(root, "Next.app"), os.path.join(root, "Test.app"))
            check("running supervisor observed the installed bundle change", w.wait_for(
                "version change", lambda: "self-update deferred running=0.85.152 installed=0.85.153" in w.handoff()))
            before = os.stat(beats).st_size
            check("background job advanced after the update", w.wait_for(
                "heartbeat", lambda: os.stat(beats).st_size > before, 5))
            check("same supervisor, agent and background job, no restart or TERM",
                  w.alive() and w.alive(child) and w.alive(job) and len(w.starts()) == 1
                  and len(w.log_lines("JOB")) == 1 and not w.log_lines("TERM"))
        finally:
            w.flag("fake-exit")
            w.settle(0.5)
            w.cleanup()


try:
    scenario_app_update()
    scenario_sleep()
    scenario_natural_exit()
    scenario_signals(signal.SIGTERM, "TERM")
    scenario_signals(signal.SIGHUP, "HUP")
    scenario_term_timeout()
    scenario_resume_failure()
    scenario_confirm_cancel()
    scenario_disabled()
finally:
    for w in live:
        try:
            w.cleanup()
        except Exception:
            pass
print("idlesleeppty: %s" % ("ALL PASS" if failures == 0 else "%d FAILED" % failures))
sys.exit(1 if failures else 0)
