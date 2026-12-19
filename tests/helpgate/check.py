#!/usr/bin/env python3
"""Lock for the central `--help` gate (TallyCLI/CLIHelp.swift, first statement of main.swift's Entry).

Usage: check.py <built tally CLI binary> <repo root>

Two halves, compared both ways:
  dispatch side  the words the dispatch answers, read from the SOURCE (main.swift's root switch, the
                 hook switch, the early-answer ifs, each group's own `switch args.first`)
  registered side what the built binary reports through `tally __help-paths` (the table that ships)
Then every registered path is run for real: `<path> --help`, `<path> -h`, `help <path>` inside a
sandbox (no exec of anything but the binary, no fork, no network, no distributed notifications or
LaunchServices, writes only under a throwaway HOME) with `env -i`. A run must exit 0, print the same
usage three ways, write nothing under HOME and never read the snapshot (a FIFO that blocks).

NAMED BLIND SPOTS (the first word being registered is what makes everything deeper safe):
  - third level and below (`harness tools install`, events sinks, inbox verbs);
  - verbs dispatched through `parsed.verb` instead of a `switch args.first` (harness, inbox, events,
    forensics): only their first word is enumerated;
  - a private build's verbs that live in a Rust CLI: only the overlay words are enumerated.
"""
import os
import pwd
import re
import subprocess
import sys
import tempfile

bin_path = os.path.realpath(sys.argv[1])
root = os.path.realpath(sys.argv[2])
failed = 0


def check(name, ok, detail=""):
    global failed
    print(("PASS: " if ok else "FAIL: ") + name)
    if not ok:
        failed += 1
        if detail:
            print("    " + detail.replace("\n", "\n    "))


def read(rel):
    with open(os.path.join(root, rel), encoding="utf-8") as f:
        return f.read()


real_home = os.path.realpath(pwd.getpwuid(os.getuid()).pw_dir)  # the binary asks the OS, not $HOME
work = tempfile.mkdtemp(prefix="helpgate-")
home = os.path.realpath(os.path.join(work, "home"))
os.makedirs(os.path.join(home, ".tally"))
os.makedirs(os.path.join(home, "tmp"))
os.mkfifo(os.path.join(home, ".tally", "snapshot.json"))  # a read of the snapshot blocks and times out
PROFILE = f"""(version 1)
(allow default)
(deny process-exec*)
(allow process-exec* (literal "{bin_path}"))
(deny process-fork)
(deny network*)
(deny mach-lookup
  (global-name "com.apple.distributed_notifications@Uv3")
  (global-name "com.apple.distributed_notifications@1v3")
  (global-name "com.apple.coreservices.launchservicesd")
  (global-name "com.apple.SecurityServer")
  (global-name "com.apple.securityd.xpc"))
(deny file-read-data file-read-metadata (regex #"^{real_home}/(\\.tally|\\.claude[0-9]*|\\.codex[0-9]*)(/|$)"))
(deny file-write*)
(allow file-write* (subpath "{home}") (literal "/dev/null") (literal "/dev/tty"))
"""
ENV = {"HOME": home, "PATH": "/usr/bin:/bin", "TMPDIR": os.path.join(home, "tmp")}


def sandboxed(argv, program=None, timeout=15):
    """Run `program` (default: the CLI) under the profile; returns (rc, out, err) or (None, '', 'timeout')."""
    cmd = ["/usr/bin/sandbox-exec", "-p", PROFILE] + ([program] if program else [bin_path]) + argv
    try:
        p = subprocess.run(cmd, env=ENV, capture_output=True, text=True, timeout=timeout, stdin=subprocess.DEVNULL)
    except subprocess.TimeoutExpired:
        return None, "", "timeout"
    return p.returncode, p.stdout, p.stderr


def listing():
    rows = []
    for base, dirs, files in os.walk(home):
        for name in sorted(dirs + files):
            path = os.path.join(base, name)
            st = os.lstat(path)
            rows.append((os.path.relpath(path, home), st.st_size, st.st_mtime_ns, st.st_mode))
    return sorted(rows)


# H1 the sandbox is real: without this a "nothing happened" reading proves nothing.
rc, _, _ = sandboxed(["-c", "/usr/bin/true"], program="/bin/sh")
check("H1 sandbox blocks exec of anything but the binary", rc not in (0, None))
rc, _, _ = sandboxed([os.path.join(work, "outside")], program="/usr/bin/touch")
check("H1 sandbox blocks writes outside the throwaway HOME", rc not in (0, None) and not os.path.exists(os.path.join(work, "outside")))
if failed:
    print("sandbox not effective, refusing to run the binary without it")
    sys.exit(1)

# Built binary must be newer than the sources it was built from (stale products pass for fresh ones).
newest = max(os.path.getmtime(os.path.join(d, n))
             for d in ("TallyCLI", "Tally/Core") for n in os.listdir(os.path.join(root, d)) if n.endswith(".swift"))
check("H0 the binary is newer than every TallyCLI and Tally/Core source", os.path.getmtime(bin_path) > newest)

# ---- registered side: what the shipped table says ----
rc, out, err = sandboxed(["__help-paths"])
check("H0 `__help-paths` answers", rc == 0 and out.strip() != "", f"rc={rc} err={err}")
entries, exempt, overlay = [], {}, []
for line in out.splitlines():
    parts = line.split("\t")
    if parts[0] == "entry":
        entries.append((parts[1], tuple(parts[2].split(" "))))
    elif parts[0] == "exempt":
        exempt[tuple(parts[1].split(" "))] = (parts[2], parts[3] if len(parts) > 3 else "")
    elif parts[0] == "overlay":
        overlay.append(parts[1])
entry_paths = {p for _, p in entries}

# ---- dispatch side: what the source answers ----
main = read("TallyCLI/main.swift")
lines = main.split("\n")
start = next(i for i, l in enumerate(lines) if l.startswith("switch arguments.first {"))
end = next(i for i in range(start, len(lines)) if lines[i] == "}")
cli_sources = [read("TallyCLI/" + n) for n in os.listdir(os.path.join(root, "TallyCLI")) if n.endswith(".swift")]
core = " ".join(read("Tally/Core/PromptHookInput.swift").split("\n")) + " ".join(cli_sources)


def ident_value(ident):
    m = re.search(r'\blet ' + re.escape(ident) + r'\s*=\s*"([^"]+)"', core)
    return m.group(1) if m else None


root_cases = {}  # word -> the case block's text (until the next column-0 case)
current = []
for i in range(start + 1, end):
    l = lines[i]
    m = re.match(r'case\s+(?!let\b)(.+?):(?:\s|$)', l)
    if m:
        current = []
        for tok in [t.strip() for t in m.group(1).split(",")]:
            q = re.fullmatch(r'"([^"]+)"', tok)
            if q:
                root_cases[q.group(1)] = current
            elif re.fullmatch(r"[A-Za-z_]\w*", tok) and tok != "nil":
                root_cases[ident_value(tok) or "?" + tok] = current
        current.append(l)
    elif l.startswith("case "):
        current = []  # `case let command? where OverlayCLI.handles(command):` (overlay words come from the binary)
    elif l.startswith("default:"):
        current = []
    else:
        current.append(l)
hook = read("TallyCLI/HookDispatch.swift")
hook_words = set(re.findall(r'^\s+case "([^"]+)":', hook, re.M))

check("H2 root switch parsed (named words present, no unresolved identifiers)",
      all(w in root_cases for w in ("update", "add", "keychain-repair", "project", "chrome", "help", "session", "worktree"))
      and len(root_cases) >= 35 and not any(w.startswith("?") for w in root_cases), f"{len(root_cases)} words")
check("H2 hook switch parsed", len(hook_words) >= 8 and "hook-tally" in hook_words, f"{sorted(hook_words)}")

dispatch_first = set(root_cases) | hook_words | set(overlay)
registered_first = {p[0] for p in entry_paths} | {p[0] for p in exempt}
check("H3 every dispatch word is registered or exempt",
      not (dispatch_first - registered_first), "unregistered: " + ", ".join(sorted(dispatch_first - registered_first)))
check("H3 every registered or exempt first word exists in the dispatch",
      not (registered_first - dispatch_first), "stale: " + ", ".join(sorted(registered_first - dispatch_first)))
no_reason = [" ".join(p) for p, (k, why) in exempt.items() if not why.strip()]
overlap = [" ".join(p) for p in exempt if p in entry_paths and exempt[p][0] != "proStub"]
check("H6 every exemption has a reason", not no_reason, str(no_reason))
check("H6 no word is both registered and exempt (only a public stub may be overridden by an overlay)", not overlap, str(overlap))
check("H5 every overlay command has a registered path (overlay words: %s)" % (overlay or "none"),
      set(overlay) <= {p[0] for p in entry_paths}, f"overlay={overlay}")

# second layer: each group's own `switch args.first` (and `args.first == "<w>"`), named premise per group
second = set()
for word, block in root_cases.items():
    if (word,) in exempt and exempt[(word,)][0] in ("passthrough", "internal", "rootHelp"):
        continue
    text = "\n".join(block)
    for fn in set(re.findall(r"\b(run[A-Z]\w*)\(", text)):
        for src in cli_sources:
            m = re.search(r"^func " + fn + r"\(.*?^}", src, re.M | re.S)
            if not m:
                continue
            body = m.group(0)
            for sw in re.finditer(r"switch args\.first \{(.*?)^\s*default:", body, re.M | re.S):
                for v in re.findall(r'^\s*case\s+(.+?):', sw.group(1), re.M):
                    for tok in re.findall(r'"([^"]+)"', v):
                        if not tok.startswith("-"):
                            second.add((word, tok))
            for tok in re.findall(r'args\.first == "([^"]+)"', body):
                second.add((word, tok))
for m in re.finditer(r'CommandLine\.arguments\[1\] == "([^"]+)", CommandLine\.arguments\[2\] == "([^"]+)"', main):
    second.add((m.group(1), m.group(2)))
for word, block in root_cases.items():
    for tok in re.findall(r'arguments\.dropFirst\(\)\.first == "([^"]+)"', "\n".join(block)):
        second.add((word, tok))
    # The tool word itself lives in Rust (terminal-host launch_args.rs `codex_tool_command`); the dispatch asks it.
    if f'terminalHostCodexToolCommand(provider: "{word}"' in "\n".join(block):
        second.add((word, "model-resolve"))
for group in ("project", "worktree", "session", "completion", "chrome", "codex"):
    check(f"H2 second level of `{group}` parsed (at least one verb)", any(g == group for g, _ in second))
check("H2 early answer `session window-status` found", ("session", "window-status") in second)
registered_second = {p for p in entry_paths if len(p) == 2} | {p for p in exempt if len(p) == 2}
check("H4 every dispatch verb is registered or exempt",
      not (second - registered_second), "unregistered: " + ", ".join(sorted(" ".join(p) for p in second - registered_second)))
stale_second = {p for p in registered_second if p[0] in {g for g, _ in second}} - second
check("H4 every registered second-level path exists in the dispatch",
      not stale_second, "stale: " + ", ".join(sorted(" ".join(p) for p in stale_second)))

# H13 the gate is the first statement of the Entry section, a whole-line `print` and `exit` follow it
mark = next(i for i, l in enumerate(lines) if l.strip() == "// MARK: - Entry")
first = next(i for i in range(mark + 1, len(lines)) if lines[i].strip() and not lines[i].strip().startswith("//"))
tail = [l.strip() for l in lines[first:first + 8]]
wire = next(i for i, l in enumerate(lines) if l.strip() == "wireClearanceSessionCounter()")
win = next(i for i, l in enumerate(lines) if l.startswith('if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "session"'))
ok = (lines[first].startswith("if let usage = cliHelpAnswer(")
      and "print(usage)" in tail and "exit(0)" in tail and tail.index("print(usage)") < tail.index("exit(0)")
      and first < wire and first < win)
check("H13 the gate is the first statement after `// MARK: - Entry`, before every shared setup", ok, "\n".join(lines[first:first + 3]))

# ---- behaviour: run the real binary ----
def run_case(argv):
    before = listing()
    rc, out, err = sandboxed(argv)
    after = listing()
    ok = rc == 0 and err == "" and out.strip() != "" and before == after
    return ok, out, f"argv={argv} rc={rc} err={err[:200]!r} home_changed={before != after}"


def usage_for(path):
    rc, out, err = sandboxed(["help"] + list(path))
    return out if rc == 0 else None


for _, path in sorted(entries):
    ref = usage_for(path)
    for label, argv in (("--help", list(path) + ["--help"]), ("-h", list(path) + ["-h"]), ("help", ["help"] + list(path))):
        ok, out, detail = run_case(argv)
        check(f"H7 `{' '.join(argv)}` prints usage, exits 0, touches nothing",
              ok and ref is not None and out == ref and ("tally " + path[0]) in out, detail)

for argv in (["update", "--help"], ["chrome", "run", "--help"], ["project", "clear", "--help"],
             ["add", "claude", "--help"], ["keychain-repair", "--help"]):
    ok, out, detail = run_case(argv)
    check(f"H9 sample `{' '.join(argv)}` prints usage, exits 0, touches nothing", ok and "tally " + argv[0] in out, detail)

# H10-H12 what the gate must NOT answer
for argv, want in ((["claude", "--help"], "fallthrough"), (["codex", "--help"], "fallthrough"),
                   (["start", "--help"], "fallthrough"), (["type", "claude", "--", "--help"], "fallthrough"),
                   (["update", "--help"], "answer"), (["codex", "model-resolve", "--help"], "answer")):
    rc, out, err = sandboxed(["__help-paths", "--probe"] + argv)
    check(f"H10 probe `{' '.join(argv)}` is {want}", rc == 0 and out.strip() == want, f"rc={rc} out={out!r}")
if "run" in overlay:
    for argv, want in ((["run", "--help"], "answer"), (["run", "--on", "x", "make", "--help"], "fallthrough")):
        rc, out, err = sandboxed(["__help-paths", "--probe"] + argv)
        check(f"H12 probe `{' '.join(argv)}` is {want}", rc == 0 and out.strip() == want, f"rc={rc} out={out!r}")
else:
    print("SKIP: H12 (no overlay `run` command in this build)")

print("ALL PASS" if not failed else f"{failed} FAILED")
sys.exit(1 if failed else 0)
