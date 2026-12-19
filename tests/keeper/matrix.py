#!/usr/bin/env python3
# The matrix behind tests/run-keeper-tests.sh. usage: matrix.py <work dir with App/Contents/Helpers/{tally,swift/tally}>
# Each cell starts an interactive shell on a private pty (never the real terminal), types `tally
# claude` into it so the shell makes the entry its job, kills the fake supervisor one way, and checks
# what the user would see: the agent gone within 3 seconds, the terminal the shell's again with the
# modes it had, the typed line run, and the processes that are not the supervisor's own left alone.
import fcntl, json, os, pty, shutil, signal, subprocess, sys, tempfile, termios, time, select

work = sys.argv[1]
entry = f"{work}/App/Contents/Helpers/tally"
failed = 0
BASH = ["/bin/bash", "--norc", "--noprofile", "-i"]
SH = ["/bin/sh", "-i"]
ZSH = ["/bin/zsh", "-f", "-i"]
# the head of the keeper's reset table; `\x1b[?2004l` alone is also what zsh and readline print before every command
RESET_MARK = b"\x1b[?2026l\x1b[?1049h\x1b[=0;1u"

def check(name, ok, detail=""):
    global failed
    print(("PASS: " if ok else "FAIL: ") + name + ("" if ok else f"   [{detail}]"))
    failed += 0 if ok else 1

def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    # a zombie answers kill(0); ps knows
    return subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip() not in ("", "Z", "Z+")

class Cell:
    def __init__(self, shell, child_mode="obey", pane=False):
        self.dir = tempfile.mkdtemp(prefix="kc-", dir="/private/tmp")
        self.out = bytearray()
        env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin:" + os.path.dirname(shutil.which("tmux") or "/usr/bin/tmux"), "TERM": "xterm-256color", "HOME": self.dir,
               "PS1": "PROMPT> ", "FAKE_DIR": self.dir, "FAKE_CHILD_MODE": child_mode, "FAKE_ENTRY": entry, "TMPDIR": self.dir}
        if pane:
            env["FAKE_PANE"] = "1"
        self.shell_pid, self.m = pty.fork()
        if self.shell_pid == 0:
            os.execve(shell[0], shell, env)
        self.drain_until(b"PROMPT> ", 5)

    def drain(self, seconds):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            if select.select([self.m], [], [], 0.05)[0]:
                try:
                    chunk = os.read(self.m, 65536)
                except OSError:
                    return
                if not chunk:
                    return
                self.out.extend(chunk)

    def drain_until(self, needle, seconds, start=0):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            if needle in self.out[start:]:
                return True
            self.drain(0.05)
        return needle in self.out[start:]

    def type(self, text):
        os.write(self.m, text.encode())

    def launch(self):
        d = self.dir
        self.type(f"stty -g > {d}/tty-before; {entry} claude; echo $? > {d}/rc; stty -g > {d}/tty-after\r")
        for _ in range(100):
            if os.path.exists(f"{d}/state.json"):
                time.sleep(0.2)
                self.pids = json.load(open(f"{d}/state.json"))
                return self.pids
            self.drain(0.1)
        raise SystemExit("FAIL: the fake supervisor never published its pids; the terminal showed: " + repr(bytes(self.out[-800:])))

    def wait_dead(self, names, limit):
        start = time.monotonic()
        while time.monotonic() - start < limit:
            self.drain(0.05)
            if not any(alive(self.pids[n]) for n in names):
                return time.monotonic() - start
        return None

    def finish(self):
        d = self.dir
        for _ in range(60):
            if os.path.exists(f"{d}/tty-after"):
                break
            self.drain(0.1)
        mark = len(self.out)
        self.type("echo SHELLGOT_$((40+2))\r")
        self.shell_ran = self.drain_until(b"SHELLGOT_42", 3, mark)
        read = lambda name: open(f"{d}/{name}").read().strip() if os.path.exists(f"{d}/{name}") else None
        self.rc, self.before, self.after = read("rc"), read("tty-before"), read("tty-after")
        self.fg_is_shell = os.tcgetpgrp(self.m) == os.getpgid(self.shell_pid)

    def close(self):
        everything = list(getattr(self, "pids", {}).values())
        for value in everything:
            for pid in (value.values() if isinstance(value, dict) else [value]):
                for p in (pid.values() if isinstance(pid, dict) else [pid]):
                    try:
                        os.kill(p, signal.SIGKILL)
                    except (ProcessLookupError, PermissionError):
                        pass
        subprocess.run(["tmux", "-S", f"{self.dir}/pane/s", "kill-server"], capture_output=True, env={"TMUX_TMPDIR": self.dir, "PATH": os.environ["PATH"]}) if os.path.exists(f"{self.dir}/pane/s") else None
        for sig in (signal.SIGKILL,):
            try:
                os.kill(self.shell_pid, sig)
                os.waitpid(self.shell_pid, 0)
            except (ProcessLookupError, ChildProcessError):
                pass
        os.close(self.m)
        shutil.rmtree(self.dir, ignore_errors=True)

# death -> (how the fake supervisor ends, exit code the shell should see, abnormal)
DEATHS = {
    "SIGKILL": (signal.SIGKILL, 128 + 9, True),
    "SIGSEGV": (signal.SIGSEGV, 128 + 11, True),
    "SIGABRT": (signal.SIGABRT, 128 + 6, True),
    "exit0-leftover": (signal.SIGUSR1, 0, True),
}

def abnormal_cell(shell_name, shell, death, child_mode="obey", pane=False, limit=3.0):
    sig, code, _ = DEATHS[death]
    label = f"{shell_name} {death} child={child_mode}{' +keep-running pane' if pane else ''}"
    cell = Cell(shell, child_mode, pane)
    try:
        pids = cell.launch()
        cell.drain(0.3)
        check(f"[{label}] before the death the keeper is the job the terminal belongs to (foreground group = keeper)",
              os.tcgetpgrp(cell.m) == pids["keeper"] and os.getpgid(pids["child"]) == pids["keeper"] == os.getpgid(pids["supervisor"]),
              f"fg={os.tcgetpgrp(cell.m)} keeper={pids['keeper']}")
        mark = len(cell.out)
        os.kill(pids["supervisor"], sig)
        took = cell.wait_dead(["child"], limit + 2)
        check(f"[{label}] the agent is gone within {limit:g}s", took is not None and took <= limit, f"took={took}")
        cell.finish()
        check(f"[{label}] the shell has the terminal back", cell.fg_is_shell)
        check(f"[{label}] the line typed afterwards is run by the shell", cell.shell_ran)
        check(f"[{label}] the shell sees exit code {code}", cell.rc == str(code), f"rc={cell.rc}")
        check(f"[{label}] the terminal was reset (modes off) and the user told how to resume",
              RESET_MARK in cell.out[mark:] and b"resume with: tally claude" in cell.out[mark:])
        for name in ("tee", "otherpg", "stale"):
            check(f"[{label}] control {name} (not the supervisor's) is still alive", alive(pids[name]))
        if pane:
            inner = pids["pane"]
            check(f"[{label}] the keep-running pane (keeper, supervisor, agent) is untouched",
                  all(alive(inner[n]) for n in ("keeper", "supervisor", "child")), str({n: alive(inner[n]) for n in inner}))
            kept = subprocess.run(["ps", "-o", "comm=", "-p", str(inner["keeper"])], capture_output=True, text=True).stdout.strip()
            check(f"[{label}] ...and the pane's job leader really is a keeper (the entry binary)", kept == entry, kept)
    finally:
        cell.close()

def termios_cell(death):
    """No shell: a bare session leader (this harness's fork) puts the keeper in its own foreground
    group and waits, reading the terminal modes before and after. A shell puts its own modes back
    after a job and would hide a keeper that restored nothing; this leader never touches them."""
    label = f"no shell, {death}"
    sig, code, _ = DEATHS[death]
    d = tempfile.mkdtemp(prefix="kc-", dir="/private/tmp")
    master, slave = pty.openpty()
    env = {"PATH": "/usr/bin:/bin", "FAKE_DIR": d, "TERM": "xterm-256color"}
    leader = os.fork()
    if leader == 0:
        os.setsid()
        fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
        for fd in (0, 1, 2):
            os.dup2(slave, fd)
        before = termios.tcgetattr(0)
        go_r, go_w = os.pipe()
        job = os.fork()
        if job == 0:
            os.read(go_r, 1)
            os.execve(entry, [entry, "claude"], env)
        os.setpgid(job, job)
        signal.signal(signal.SIGTTOU, signal.SIG_IGN)
        os.tcsetpgrp(0, job)
        os.write(go_w, b"x")
        _, status = os.waitpid(job, 0)
        after = termios.tcgetattr(0)
        os.tcsetpgrp(0, os.getpgrp())
        json.dump({"status": status, "same": after == before, "raw_before_job_ended": None}, open(d + "/leader.json", "w"))
        os._exit(0)
    out = bytearray()
    pids = {}
    try:
        for _ in range(100):
            if os.path.exists(f"{d}/state.json"):
                break
            time.sleep(0.1)
        time.sleep(0.3)
        pids = json.load(open(f"{d}/state.json"))
        os.kill(pids["supervisor"], sig)
        start = time.monotonic()
        while time.monotonic() - start < 6 and not os.path.exists(f"{d}/leader.json"):
            time.sleep(0.02)
        took = time.monotonic() - start
        result = json.load(open(f"{d}/leader.json")) if os.path.exists(f"{d}/leader.json") else {}
        status = result.get("status")
        check(f"[{label}] the keeper ends within 3s with exit code {code}", status is not None and os.WIFEXITED(status) and os.WEXITSTATUS(status) == code and took <= 3.0, f"status={status} took={took:.2f}")
        check(f"[{label}] the agent is gone", not alive(pids["child"]))
        check(f"[{label}] termios is exactly what the keeper found at start (the agent had set raw mode)", result.get("same") is True, str(result))
        while select.select([master], [], [], 0.2)[0]:
            try:
                chunk = os.read(master, 65536)
            except OSError:
                break
            if not chunk:
                break
            out.extend(chunk)
        check(f"[{label}] the terminal got the reset table and the resume notice", RESET_MARK in out and b"resume with: tally claude" in out)
    finally:
        for p in pids.values():
            try:
                os.kill(p, signal.SIGKILL)
            except (ProcessLookupError, TypeError):
                pass
        try:
            os.kill(leader, signal.SIGKILL)
            os.waitpid(leader, 0)
        except (ProcessLookupError, ChildProcessError):
            pass
        os.close(master)
        shutil.rmtree(d, ignore_errors=True)

def clean_cell(shell_name, shell, how):
    label = f"{shell_name} supervisor ends cleanly ({how})"
    cell = Cell(shell)
    try:
        pids = cell.launch()
        mark = len(cell.out)
        os.kill(pids["supervisor"], signal.SIGUSR2 if how == "usr2" else signal.SIGTERM)
        took = cell.wait_dead(["child", "supervisor"], 5)
        cell.finish()
        check(f"[{label}] the agent ended", took is not None)
        check(f"[{label}] exit code passes through as 0", cell.rc == "0", f"rc={cell.rc}")
        check(f"[{label}] nothing was written to the terminal (no reset, no notice)", RESET_MARK not in cell.out[mark:] and b"resume with" not in cell.out[mark:])
        check(f"[{label}] the line typed afterwards is run by the shell", cell.shell_ran)
        for name in ("tee", "otherpg", "stale"):
            check(f"[{label}] control {name} is untouched (a clean end has nothing to stop)", alive(pids[name]))
    finally:
        cell.close()

def sigterm_to_keeper_cell(shell_name, shell):
    label = f"{shell_name} SIGTERM to the keeper"
    cell = Cell(shell)
    try:
        pids = cell.launch()
        os.kill(pids["keeper"], signal.SIGTERM)
        took = cell.wait_dead(["child", "supervisor", "keeper"], 5)
        cell.finish()
        check(f"[{label}] it reaches the supervisor, which ends the agent, and the keeper follows", took is not None)
        check(f"[{label}] the shell has the terminal back and runs the next line", cell.fg_is_shell and cell.shell_ran)
    finally:
        cell.close()

def ignored_signals_cell(shell_name, shell):
    label = f"{shell_name} INT/QUIT/HUP sent to the keeper alone"
    cell = Cell(shell)
    try:
        pids = cell.launch()
        for sig in (signal.SIGINT, signal.SIGQUIT, signal.SIGHUP):
            os.kill(pids["keeper"], sig)
        cell.drain(1.0)
        check(f"[{label}] the keeper, its supervisor and the agent all carry on", all(alive(pids[n]) for n in ("keeper", "supervisor", "child")))
        os.kill(pids["supervisor"], signal.SIGUSR2)
        cell.wait_dead(["child", "keeper"], 5)
        cell.finish()
        check(f"[{label}] and the session still ends normally (exit 0, the shell has the terminal)", cell.rc == "0" and cell.fg_is_shell and cell.shell_ran, f"rc={cell.rc}")
    finally:
        cell.close()

def group_kill_cell(shell_name, shell):
    label = f"{shell_name} kill -9 of the whole group"
    cell = Cell(shell)
    try:
        pids = cell.launch()
        os.killpg(pids["keeper"], signal.SIGKILL)
        took = cell.wait_dead(["child", "supervisor", "keeper"], 3)
        cell.finish()
        check(f"[{label}] everything in the group is gone", took is not None)
        check(f"[{label}] the shell has the terminal back and runs the next line", cell.fg_is_shell and cell.shell_ran)
        check(f"[{label}] a process of another group is left alone", alive(pids["otherpg"]))
    finally:
        cell.close()

def job_control_cell(shell_name, shell):
    label = f"{shell_name} job control through the keeper"
    cell = Cell(shell)
    try:
        pids = cell.launch()
        os.killpg(pids["keeper"], signal.SIGTSTP)  # what the terminal driver sends the foreground group
        mark = len(cell.out)
        cell.drain_until(b"PROMPT> ", 4, mark)
        stopped = subprocess.run(["ps", "-o", "stat=", "-p", str(pids["keeper"])], capture_output=True, text=True).stdout.strip()
        check(f"[{label}] the whole job stops, keeper included, and the shell has the prompt", stopped.startswith("T") and os.tcgetpgrp(cell.m) == os.getpgid(cell.shell_pid), f"stat={stopped}")
        mark = len(cell.out)
        cell.type("echo JC_$((1+1))\r")
        check(f"[{label}] the shell works while the job is stopped", cell.drain_until(b"JC_2", 3, mark))
        mark = len(cell.out)
        cell.type("fg\r")
        cell.drain(1.0)
        running = subprocess.run(["ps", "-o", "stat=", "-p", str(pids["keeper"])], capture_output=True, text=True).stdout.strip()
        check(f"[{label}] fg continues it, and the job owns the terminal again", not running.startswith("T") and os.tcgetpgrp(cell.m) == pids["keeper"] and alive(pids["child"]), f"stat={running}")
        os.kill(pids["supervisor"], signal.SIGUSR2)
        cell.wait_dead(["child", "keeper"], 5)
        cell.finish()
        # $? of the typed line was written when the job was SUSPENDED (146 = 128 + SIGTSTP), not when it ended
        check(f"[{label}] and it ends normally afterwards: nothing left, the shell has the terminal and runs the next line",
              not alive(pids["keeper"]) and not alive(pids["child"]) and cell.fg_is_shell and cell.shell_ran)
    finally:
        cell.close()

for death in ('SIGKILL', 'SIGSEGV', 'exit0-leftover'):
    termios_cell(death)
have_tmux = shutil.which("tmux") is not None
# KEEPER_SHELLS=bash narrows a run to one shell while iterating; the suite runs all three.
ONLY = os.environ.get("KEEPER_SHELLS", "").split(",")
wanted = lambda name: ONLY == [""] or name in ONLY
for name, shell in (("bash", BASH), ("sh", SH), ("zsh", ZSH)):
    if not wanted(name):
        continue
    for death in DEATHS:
        abnormal_cell(name, shell, death)
abnormal_cell("bash", BASH, "SIGKILL", child_mode="ignore-hup", limit=3.0)
abnormal_cell("bash", BASH, "SIGKILL", child_mode="ignore-hup-term", limit=3.0)
abnormal_cell("zsh", ZSH, "SIGKILL", child_mode="ignore-hup-term", limit=3.0)
if have_tmux:
    abnormal_cell("bash", BASH, "SIGKILL", pane=True)
else:
    print("SKIP: keep-running pane cell (no tmux on this machine)")
for name, shell in (("bash", BASH), ("zsh", ZSH)):
    clean_cell(name, shell, "usr2")
    clean_cell(name, shell, "term")
    sigterm_to_keeper_cell(name, shell)
    ignored_signals_cell(name, shell)
    group_kill_cell(name, shell)
    job_control_cell(name, shell)
print("ALL PASS" if not failed else f"{failed} FAILED")
sys.exit(1 if failed else 0)
