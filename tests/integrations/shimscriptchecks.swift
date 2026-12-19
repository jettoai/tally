import Foundation

// The PATH shim's own decision: whether a bare `claude` is steered at all (IntegrationsStore.
// shimScript).
//
// The defect (found while fixing the same leak one entrance over, 5e0fb1b): `tally claude` learned
// that an inherited config home is not a hand pin, and the shim did not. A terminal started from
// inside a Claude Code session carries that session's CLAUDE_CONFIG_DIR and its child marker, so
// typing a bare `claude` in any window opened afterwards skipped the steering entirely and pinned
// the machine to one account, with the marker still in place telling Claude Code not to save the
// transcript. The signal is the same one the CLI reads (`inheritedSessionEnvironment`, TallyCLI/
// Snapshot.swift); only the shell it is written in differs.
//
// So the assertions here EXECUTE the generated script rather than reading it, under both shells and
// under a real pty, because every question this decision turns on is a question about what the
// shell made of the text: whether `-t 1` sees a terminal, whether `unset` reaches the exec'd child,
// whether the grouping binds the way it looks like it does.
//
// Runs as a function main.swift calls, which owns the shared harness (`check`, `textFingerprint`).

/// The digest of the two shim scripts that `shimVersion` stands for. Re-pin it in the same edit
/// that bumps the version, never on its own: `detectShim` calls any script carrying the current
/// number installed, so a script edited without a bump reaches fresh installs and nobody else, and
/// the machines left behind are the ones that have had the shim the longest. (The same pairing, and
/// the same reasoning, as `pinnedSkillDigest` in skillversionchecks.swift.)
///
/// Bumped to v4 on 2026-08-20 with the fd 3 hand-off, which is exactly what the pairing is for: v3
/// shipped, so the machines carrying it have a shim that eats the caller's stdin, and the version
/// marker is the only thing that tells them apart from a fixed one (`detectShim`).
///
/// v5, 2026-09-07: the codex shim hands its own argument vector to `tally launch-dir` and runs what
/// comes back, which is the only way the permission mode reaches a bare `codex`. BOTH numbers move,
/// because one constant stamps both scripts; the claude script's text is otherwise unchanged.
///
/// v6, 2026-10-08 (B-1213): the claude shim asks `tally launch-reserve` before obeying a home
/// exported by hand, so an account under its owner's reserve is refused there too. Re-pinned
/// without a bump when the check began carrying the typed arguments: v6 had not shipped yet.
/// v7: register the Codex exec before an automatic update can start.
let pinnedShimDigest = "93399a466a18f902"

/// What a bare `claude` inherited, once the shim was done with it.
private struct ShimRun {
    /// The provider config home the exec'd CLI saw, empty when it was not set at all.
    let home: String
    /// Claude Code's child marker as the exec'd CLI saw it, empty when it had been dropped.
    let marker: String
    /// Whether `tally launch-dir` was consulted, which is the steering decision itself.
    let steered: Bool
    /// Whether `tally launch-reserve` was asked about a hand-exported home (B-1213, v6).
    let reserveAsked: Bool
    /// The arguments the exec'd CLI was handed, as one line.
    let args: String
    /// How the steering was asked, verbatim: the codex shim hands over its own argument vector and
    /// the claude shim does not, and that difference is the whole of what this exchange is.
    let asked: String
}

@MainActor
func runShimScriptChecks(tmp: URL) throws {
    let fm = FileManager.default
    let root = tmp.appendingPathComponent("shim")
    let shimDir = root.appendingPathComponent("home/.tally/bin")
    let realDir = root.appendingPathComponent("bin")
    let tallyDir = root.appendingPathComponent("tallybin")
    for dir in [shimDir, realDir, tallyDir] {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    func writeExecutable(_ url: URL, _ body: String) throws {
        try body.write(to: url, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    let record = root.appendingPathComponent("record")
    let consulted = root.appendingPathComponent("consulted")
    let steeredHome = "/Users/u/.claude-steered"
    let leakedHome = "/Users/u/.claude-leaked"
    let marker = IntegrationsStore.childSessionMarker

    // The fixture is the shape of the machine the shim runs on: its own script first on PATH, the
    // real CLI further along, and `$HOME/.tally/bin` pointing at the first - which is how the script
    // recognises itself, so the home is overridden for the run rather than the path hard-coded.
    for shim in IntegrationsStore.Shim.allCases {
        try writeExecutable(shimDir.appendingPathComponent(shim.rawValue),
                            IntegrationsStore.shimScript(shim))
        // The real CLI: it records the environment it was handed and exits.
        try writeExecutable(realDir.appendingPathComponent(shim.rawValue), """
        #!/bin/bash
        { printf 'home=%s\\n' "${\(shim.envKey):-}"
          printf 'args=%s\\n' "$*"
          printf 'marker=%s\\n' "${\(marker):-}"; } > "$TALLY_TEST_RECORD"
        """)
    }
    // Standing in for `tally`: it records having been asked (the steering decision) and answers
    // with the one export line the shim evals.
    //
    // …unless it is asked to answer with NOTHING, which is not a failure but two ordinary states of
    // the real command: the launch policy set to Off, and no eligible account (`runLaunchDir`
    // returns silently for both, LaunchDir.swift). That silence is what the row about it turns on.
    //
    // …and with an ARGUMENT VECTOR when it was handed one, which is the second half of the exchange
    // (`shimLaunchArgs`, TallyCLI/LaunchDir.swift): the permission mode has no environment variable
    // on codex, so it travels as flags or not at all. The stub answers with a fixed pair rather than
    // the real mapping, which is asserted where it is decided (tests/projectpolicy); what these rows
    // are about is the plumbing - that the shim hands its arguments over, evals what comes back, and
    // execs the real binary with the vector rather than the one it started with.
    //
    // `launch-reserve` (v6) is the reserve question about a hand-exported home: nothing back unless
    // the row asks for a refusal, which is then the two lines the real command prints.
    try writeExecutable(tallyDir.appendingPathComponent("tally"), """
    #!/bin/bash
    printf '%s\\n' "$*" >> "$TALLY_TEST_CONSULTED"
    if [ "$1" = __codex-shim-start ]; then
      exit "${TALLY_TEST_REGISTRATION:-0}"
    fi
    if [ "$1" = launch-reserve ]; then
      [ -n "${TALLY_TEST_OLD:-}" ] && { echo usage >&2; exit 2; }
      [ -n "${TALLY_TEST_REFUSE:-}" ] && printf 'echo refused >&2\\nexit 1\\n'
      exit 0
    fi
    [ -n "${TALLY_TEST_SILENT:-}" ] && exit 0
    if [ "${2:-}" = codex ]; then key=CODEX_HOME; else key=CLAUDE_CONFIG_DIR; fi
    printf "export %s='%s'\\n" "$key" "\(steeredHome)"
    if [ "${3:-}" = -- ]; then printf "set -- '-s' 'read-only' \\"\\$@\\"\\n"; fi
    """)

    /// Run the generated shim for real. `tty` puts it on a pty through `script`, which is the only
    /// way to exercise `-t 1` truthfully: a captured pipe would answer no to every row.
    ///
    /// Retried while the exec'd CLI leaves no record at all, because `script` occasionally fails to
    /// hand out a pty when these rows are run back to back and then exits having run nothing. That
    /// is an empty answer rather than a wrong one, so a retry cannot turn a red row green; what it
    /// buys is a suite that says the same thing every time it is run.
    func run(_ shim: IntegrationsStore.Shim, shell: String, tty: Bool,
             environment: [String: String], tallyOnPath: Bool = true,
             argv: [String] = []) -> ShimRun {
        var path = [shimDir.path, realDir.path]
        if tallyOnPath { path.append(tallyDir.path) }
        path += ["/usr/bin", "/bin"]
        let script = shimDir.appendingPathComponent(shim.rawValue).path
        var written = ""
        for attempt in 1 ... 3 where written.isEmpty {
            try? Data().write(to: record)
            try? Data().write(to: consulted)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tty ? "/usr/bin/script" : shell)
            process.arguments = (tty ? ["-q", "/dev/null", shell, script] : [script]) + argv
            // Built from nothing rather than inherited: this suite is itself usually run from
            // inside a Claude Code session, so the ambient environment carries the leak under test.
            process.environment = environment.merging([
                "PATH": path.joined(separator: ":"),
                "HOME": root.appendingPathComponent("home").path,
                "TALLY_TEST_RECORD": record.path,
                "TALLY_TEST_CONSULTED": consulted.path,
            ]) { given, _ in given }
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            // A pipe nobody writes to, and NOT the terminal this suite was started from: `script`
            // forwards its own stdin to the pty, so an inherited terminal would be read (and put in
            // raw mode) by a test, and reading one from a background process group stops the
            // process outright - which is how a row that has nothing to do with stdin fails when
            // the suite happens to be run through a pipeline.
            let stdin = Pipe()
            process.standardInput = stdin
            guard (try? process.run()) != nil else { break }
            process.waitUntilExit()
            try? stdin.fileHandleForWriting.close()
            written = (try? String(contentsOf: record, encoding: .utf8)) ?? ""
            if written.isEmpty, attempt < 3 { Thread.sleep(forTimeInterval: 0.2) }
        }
        let fields = written.components(separatedBy: "\n")
        func field(_ name: String) -> String {
            fields.first { $0.hasPrefix("\(name)=") }
                .map { String($0.dropFirst(name.count + 1)) } ?? ""
        }
        let asked = ((try? String(contentsOf: consulted, encoding: .utf8)) ?? "")
        return ShimRun(home: field("home"), marker: field("marker"),
                       steered: asked.contains("launch-dir"),
                       reserveAsked: asked.contains("launch-reserve"), args: field("args"),
                       asked: asked.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - The four rows, executed, under both shells

    // Both, because the script is read by whichever shell runs it: bash by its shebang, zsh when a
    // curious user runs `zsh ~/.tally/bin/claude` to see what it does. The grouping and the
    // arithmetic test below are the parts that could plausibly differ.
    for (name, shell) in [("bash", "/bin/bash"), ("zsh", "/bin/zsh")] {
        // Row 1: nothing exported, so there is nothing to override - steer, as it always did.
        let fresh = run(.claude, shell: shell, tty: true, environment: [:])
        check("[\(name)] a launch with no config home is steered",
              fresh.steered && fresh.home == steeredHome)

        // Row 2: a home the user exported by hand, with nothing contradicting it. Left alone, which
        // is the whole reason the plain test is "nothing exported" rather than "always steer" -
        // unless its account is under its owner's reserve (B-1213, v6), which is asked, not steered.
        let handPinned = run(.claude, shell: shell, tty: true,
                             environment: ["CLAUDE_CONFIG_DIR": leakedHome])
        check("[\(name)] a hand-exported home is obeyed unless under its reserve, not steered past",
              !handPinned.steered && handPinned.home == leakedHome && handPinned.reserveAsked)
        let underReserve = run(.claude, shell: shell, tty: true,
                               environment: ["CLAUDE_CONFIG_DIR": leakedHome,
                                             "TALLY_TEST_REFUSE": "1"])
        check("[\(name)] …and one under its reserve is refused: the real CLI never runs",
              underReserve.reserveAsked && underReserve.home.isEmpty
                  && underReserve.args.isEmpty)
        // The model decides the line (flagship window), so the typed arguments go along.
        let typedModel = run(.claude, shell: shell, tty: true,
                             environment: ["CLAUDE_CONFIG_DIR": leakedHome],
                             argv: ["--model", "opus"])
        check("[\(name)] …asked with the arguments it was typed with, behind the marker",
              typedModel.asked == "launch-reserve claude -- --model opus"
                  && typedModel.home == leakedHome && typedModel.args == "--model opus")
        let olderTally = run(.claude, shell: shell, tty: true,
                             environment: ["CLAUDE_CONFIG_DIR": leakedHome, "TALLY_TEST_OLD": "1"],
                             argv: ["--model", "opus"])
        check("[\(name)] …and a tally that does not know the question leaves the home alone",
              olderTally.reserveAsked && olderTally.home == leakedHome
                  && olderTally.args == "--model opus")

        // Row 3: THE ONE THIS MAY NOT BREAK. The same marker with stdout on a pipe is a real child
        // session, spawned by a session's own shell and routed here by this very shim; following
        // its parent's home is what stops one conversation picking a second account halfway
        // through, and the marker is its own, not a leaked one.
        let child = run(.claude, shell: shell, tty: false,
                        environment: ["CLAUDE_CONFIG_DIR": leakedHome, marker: "1"])
        check("[\(name)] a real child session keeps its parent's home",
              !child.steered && child.home == leakedHome)
        // Not asked about a reserve either: following its parent's home is nobody's choice, and a
        // parent under its line is held by DroughtWatch rather than by refusing its children.
        let refusedChild = run(.claude, shell: shell, tty: false,
                               environment: ["CLAUDE_CONFIG_DIR": leakedHome, marker: "1",
                                             "TALLY_TEST_REFUSE": "1"])
        check("[\(name)] …and is never refused for its parent's reserve",
              !refusedChild.reserveAsked && refusedChild.home == leakedHome)
        check("[\(name)] …and keeps the marker that says it is one", child.marker == "1")

        // Row 4: THE FIX. The same environment with stdout on a terminal is a leak, because Claude
        // Code spawns children through a pipe and so cannot have spawned this one.
        let leaked = run(.claude, shell: shell, tty: true,
                         environment: ["CLAUDE_CONFIG_DIR": leakedHome, marker: "1"])
        check("[\(name)] an inherited home is steered rather than obeyed",
              leaked.steered && leaked.home == steeredHome)
        check("[\(name)] …and the marker goes with it, so the session saves its transcript",
              leaked.marker.isEmpty)

        // THE HALF ROW 4 LEFT BEHIND. Steering the launch is what replaced the leaked home there,
        // so the leak was answered only in the case where an answer arrived: `tally launch-dir`
        // prints nothing at all when the policy is Off or nothing is eligible, and the leaked value
        // then sat untouched in the environment and was obeyed by the very launch this branch
        // decided to steer. The CLI closed the same hole with an unconditional `unsetenv` (079a50b).
        let silent = run(.claude, shell: shell, tty: true,
                         environment: ["CLAUDE_CONFIG_DIR": leakedHome, marker: "1",
                                       "TALLY_TEST_SILENT": "1"])
        check("[\(name)] a leaked home is dropped even when the steering has nothing to say",
              silent.steered && silent.home.isEmpty && silent.marker.isEmpty)
        // …and dropped for the LEAK only. A home somebody exported by hand never reaches that
        // branch, and a run that silently unset it would be this shim overruling the one thing it
        // promises to obey.
        let silentPin = run(.claude, shell: shell, tty: true,
                            environment: ["CLAUDE_CONFIG_DIR": leakedHome,
                                          "TALLY_TEST_SILENT": "1"])
        check("[\(name)] …while a hand-exported home is still obeyed, silence or not",
              !silentPin.steered && silentPin.home == leakedHome)

        // The same row with the marker set to nothing at all. `tally claude` reads presence rather
        // than value (`environment[childSessionMarker] != nil`), so a shim testing for a non-empty
        // string would send an environment down one entrance and not the other, which is the exact
        // shape of the defect this whole clause closes.
        let emptyMarker = run(.claude, shell: shell, tty: true,
                              environment: ["CLAUDE_CONFIG_DIR": leakedHome, marker: ""])
        check("[\(name)] a marker set to nothing is still a marker, as it is to the CLI",
              emptyMarker.steered && emptyMarker.home == steeredHome)

        // The marker outliving the variable: a leaked environment whose home has since been unset
        // still starts a session Claude Code refuses to file. Steering was already going to happen
        // here (row 1); what this row is about is the marker.
        let markerOnly = run(.claude, shell: shell, tty: true, environment: [marker: "1"])
        check("[\(name)] a leaked marker with no home is dropped too",
              markerOnly.marker.isEmpty && markerOnly.steered)

        // …and dropped whether or not Tally is around to steer, because the transcript half of the
        // repair has nothing to do with which account runs. The home stays put, which is the shim's
        // standing promise that a machine without `tally` behaves as though it were never installed.
        let noTally = run(.claude, shell: shell, tty: true,
                          environment: ["CLAUDE_CONFIG_DIR": leakedHome, marker: "1"],
                          tallyOnPath: false)
        check("[\(name)] the marker is dropped even with no tally on PATH to steer",
              noTally.marker.isEmpty && !noTally.steered && noTally.home == leakedHome)

        // The provider boundary, executed rather than argued: the marker is Claude Code's, and a
        // codex environment carrying it says nothing about codex. Same row 4 inputs, opposite
        // answer, so this cannot be satisfied by a shim that simply never steers.
        let codexLeak = run(.codex, shell: shell, tty: true,
                            environment: ["CODEX_HOME": leakedHome, marker: "1"])
        check("[\(name)] codex reads nothing into a marker that was never about it",
              !codexLeak.steered && codexLeak.home == leakedHome)
        check("[\(name)] exported Codex homes still register for update protection",
              codexLeak.asked.contains("__codex-shim-start"))
        let blocked = run(.codex, shell: shell, tty: false,
                          environment: ["TALLY_TEST_REGISTRATION": "75"], argv: ["must-not-start"])
        check("[\(name)] registration failure stops the exec",
              blocked.asked.contains("__codex-shim-start") && blocked.args.isEmpty)
        let older = run(.codex, shell: shell, tty: false,
                        environment: ["TALLY_TEST_REGISTRATION": "2"], argv: ["legacy"])
        check("[\(name)] an older CLI still passes arguments through", older.args.contains("legacy"))
        let codexFresh = run(.codex, shell: shell, tty: true, environment: [:])
        check("[\(name)] …while a bare codex launch is still steered normally",
              codexFresh.steered && codexFresh.home == steeredHome)

        // THE ARGUMENT VECTOR (v5). A bare `codex` is the launch that can be told nothing except
        // through the environment, and its permission mode has no variable to be told in - so the
        // shim hands over what it was typed with and runs whatever comes back. Executed, because
        // every step of that is something a shell does: the arguments reaching the command, the
        // `set --` binding in the script's own scope, the exec carrying the new vector.
        let typed = run(.codex, shell: shell, tty: true, environment: [:],
                        argv: ["fix the shim"])
        check("[\(name)] the codex shim hands the steering the arguments it was typed with",
              typed.asked.contains("launch-dir codex -- fix the shim"))
        check("[\(name)] …and execs the real binary with the vector it got back",
              typed.args == "-s read-only fix the shim")
        // The claude half of the same rows: it asks the way it always did, so nothing can come back
        // and its arguments are its own. Turning a bare `claude` into a bypassed session is not a
        // change this was asked to make (`tally claude` is where its permission mode applies).
        let claudeTyped = run(.claude, shell: shell, tty: true, environment: [:],
                              argv: ["fix the shim"])
        check("[\(name)] the claude shim asks without handing anything over",
              claudeTyped.asked.contains("launch-dir claude")
                  && !claudeTyped.asked.contains("--"))
        check("[\(name)] …so its arguments reach the CLI exactly as typed",
              claudeTyped.args == "fix the shim")
    }

    // MARK: - The caller's own stdin, which the shim is only a doorway for

    // Feeding the candidate loop with `done < <(which -a claude)` made that pipe the STANDARD INPUT
    // of the loop, and the `exec` inside it handed that pipe to the real binary: a piped
    // `echo prompt | claude -p` read EOF where its prompt should have been and answered that it had
    // been given none, which is how most scripts and hooks call these two commands (measured
    // 2026-08-20, v4). Executed rather than read, for the same reason as every row above: what is
    // being asserted is what the shell made of the redirection.
    let pipeRoot = tmp.appendingPathComponent("shim-stdin")
    let pipeHome = pipeRoot.appendingPathComponent("home")
    let pipeShimDir = pipeHome.appendingPathComponent(".tally/bin")
    let pipeRealDir = pipeRoot.appendingPathComponent("bin")
    for dir in [pipeShimDir, pipeRealDir] {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    for shim in IntegrationsStore.Shim.allCases {
        try writeExecutable(pipeShimDir.appendingPathComponent(shim.rawValue),
                            IntegrationsStore.shimScript(shim))
        // The real CLI, standing in for `claude -p`: whatever it was piped, back out again.
        try writeExecutable(pipeRealDir.appendingPathComponent(shim.rawValue), """
        #!/bin/bash
        printf 'args=%s\\n' "$*"
        printf 'stdin='
        cat
        """)
    }

    /// Run the generated shim with `input` on its stdin, and answer with what the exec'd binary
    /// printed. The input is in the pipe BEFORE the child starts, so nothing here can be writing
    /// into a pipe a failing child has already let go of.
    func piped(_ shim: IntegrationsStore.Shim, shell: String, input: String) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = [pipeShimDir.appendingPathComponent(shim.rawValue).path, "-p"]
        // No `tally` on this PATH: the steering has its own rows above, and this one is about the
        // hand-off alone.
        process.environment = [
            "PATH": [pipeShimDir.path, pipeRealDir.path, "/usr/bin", "/bin"]
                .joined(separator: ":"),
            "HOME": pipeHome.path,
        ]
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        stdin.fileHandleForWriting.write(Data(input.utf8))
        guard (try? process.run()) != nil else { return "" }
        try? stdin.fileHandleForWriting.close()
        let answer = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: answer, encoding: .utf8) ?? ""
    }

    for (name, shell) in [("bash", "/bin/bash"), ("zsh", "/bin/zsh")] {
        for shim in IntegrationsStore.Shim.allCases {
            let answer = piped(shim, shell: shell, input: "SHIM_PIPE_OK\n")
            check("[\(name)] a piped \(shim.rawValue) hands the caller's stdin to the real binary",
                  answer.contains("stdin=SHIM_PIPE_OK"))
            check("[\(name)] …along with the arguments it was typed with",
                  answer.contains("args=-p"))
        }
    }

    // MARK: - The spellings the running script cannot check for itself

    // The variable name is a contract with a program that is not ours, and the app target does not
    // compile the CLI file that also spells it. A drift leaves the shim watching a variable nothing
    // sets, which is indistinguishable from a machine that never leaks - green, and silent.
    let cli = (try? String(contentsOfFile: "TallyCLI/Snapshot.swift", encoding: .utf8)) ?? ""
    check("the harness really read the CLI's own spelling of the marker",
          cli.contains("let childSessionMarker = \""))
    check("…and the shim watches exactly that variable",
          cli.contains("let childSessionMarker = \"\(marker)\""))

    // The upkeep that makes the version bump reach a machine at all. Structural, because the paths
    // it works on are the real ones under `~/.tally`: what is asserted is that it is run at launch,
    // that it refuses a script that is not ours, and that it stops once the text is current.
    let shimSource = (try? String(contentsOfFile: "Tally/Stores/IntegrationsShim.swift",
                                  encoding: .utf8)) ?? ""
    let launch = (try? String(contentsOfFile: "Tally/App/AppDelegate.swift", encoding: .utf8)) ?? ""
    check("the harness really read the upkeep and the launch that runs it",
          shimSource.contains("func autoUpdateShims()") && !launch.isEmpty)
    check("an older shim of ours is brought up to date at launch, not left behind a button",
          launch.contains("IntegrationsStore.shared.autoUpdateShims()"))
    check("…over a file that carries our header and no other",
          shimSource.contains("guard Self.shimNeedsUpdate(at: shim.scriptURL) else { continue }")
              && shimSource.contains("return shimScriptIsOurs(script) && !shimIsCurrent(script)"))
    check("…and never where nothing is installed, nor once the text is already current",
          shimSource.contains("guard let script = try? receiptText(url) else { return false }")
              && !IntegrationsStore.shimIsCurrent("# tally-shim v3: an older one")
              && IntegrationsStore.shimIsCurrent(IntegrationsStore.shimScript(.claude)))
    check("…and never from a build nobody installed",
          shimSource.contains("guard !BuildVariant.isUnshipped else { return }"))

    let claudeScript = IntegrationsStore.shimScript(.claude)
    let codexScript = IntegrationsStore.shimScript(.codex)
    // The version marker `detectShim` looks for, which is the only reason an install ever updates.
    // Through the detector's own predicate, so the header this template writes and the header the
    // row reads can never be two different strings: a drift there would have a fresh install read
    // "Older version installed" and be rewritten at every launch.
    check("both scripts carry the version marker the detector reads",
          [claudeScript, codexScript].allSatisfy(IntegrationsStore.shimIsCurrent))
    check("the codex shim carries no claude marker to test",
          !codexScript.contains(marker) && !codexScript.contains("-t 1"))
    // The asymmetry the other way round, pinned as text as well as executed above: one shim hands
    // its arguments over and the other does not, and the marker in front of them is what tells a
    // tally from an older build to ignore the extra words (verified 2026-09-07 against the shipped
    // binary: `tally launch-dir codex -- foo` printed the same environment and exited 0).
    check("only the codex shim offers its arguments to the steering",
          codexScript.contains("launch-dir codex -- \"$@\"")
              && claudeScript.contains("launch-dir claude 2>"))
    // Pinned together, for the reason written on `pinnedShimDigest`.
    let digest = textFingerprint(claudeScript + codexScript)
    check("the shim text this build ships is the text its version stands for",
          digest == pinnedShimDigest)
    if digest != pinnedShimDigest {
        print("  the shim text changed: bump shimVersion, then pin \(digest)")
    }
}
