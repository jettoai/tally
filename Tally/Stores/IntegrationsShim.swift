import Foundation

// The PATH interposer: `~/.tally/bin/claude` (and the same for codex), plus the marked PATH block in
// `~/.zshenv` that puts that directory first, so a bare `claude` follows the app's launch policy.
//
// A SHIM IS A PASS-THROUGH FIRST AND A POLICY SECOND. Everything it decides happens before the real
// binary starts, and the one promise it makes to the machine is that the launch it hands over is the
// launch the user typed: the same arguments, the same environment bar the one variable it steers,
// and the same standard input. The last of those is the easiest to lose by accident and the hardest
// to notice - see the fd 3 clause in `shimScript`.
extension IntegrationsStore {
    // MARK: Paths

    /// A per-provider PATH interposer: bare `claude` / `codex` invocations follow the launch
    /// policy. Both shims share one bin dir and one PATH block.
    enum Shim: String, CaseIterable {
        case claude, codex
        var envKey: String { self == .claude ? "CLAUDE_CONFIG_DIR" : "CODEX_HOME" }
        var scriptURL: URL { IntegrationsStore.binDirURL.appendingPathComponent(rawValue) }
        var manifestKey: String { "\(rawValue)Shim" }
    }

    /// Bump when the shim script changes; the store flags older installs for reinstall, and the
    /// launch-time upkeep rewrites them. Pinned to the script's own text by the suite, so an edit
    /// that skips the bump goes red (tests/integrations/shimscriptchecks.swift).
    nonisolated static let shimVersion = 7

    /// The header line every script this app writes carries, and the only thing that says a file in
    /// our own bin directory came from us rather than from somebody else.
    nonisolated static let shimHeader = "# tally-shim v"

    /// Whether a script on disk IS the text this build writes, asked in the two places that care:
    /// the word the row carries, and the upkeep that rewrites an older one. ONE SPELLING, because
    /// two that drifted would leave a row reading Installed over a file the upkeep rewrites at
    /// every launch. The colon is part of it, so v4 is not read out of v40.
    static func shimIsCurrent(_ script: String) -> Bool {
        shimHeaderLine(script)?.hasPrefix("\(shimHeader)\(shimVersion):") == true
    }

    /// The line the writer puts the header on: the second, after the shebang (`shimScript`, and so
    /// in every version since the first). Ownership is read from THAT line only, so a script of
    /// somebody else's that merely mentions the header in its body is not ours.
    nonisolated static func shimHeaderLine(_ script: String) -> Substring? {
        script.split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false).dropFirst().first
    }

    /// Claude Code's marker for a session it started itself, spelled here as well as in the CLI
    /// (`childSessionMarker`, TallyCLI/Snapshot.swift, which is where the mechanism is written
    /// down) because the app target does not compile that file. A drift between the two spellings
    /// would leave the shim watching a variable nothing ever sets, which looks exactly like a
    /// machine that never leaks, so the suite pins them to each other.
    nonisolated static let childSessionMarker = "CLAUDE_CODE_CHILD_SESSION"

    /// The shim itself: ask `tally launch-dir` (which honours Off/Manual/Auto), then hand off to
    /// the first real binary on PATH that isn't this file. Pure bash, no dependencies; fail open.
    ///
    /// The claude shim carries one clause the codex shim does not, and it is the same decision
    /// `tally claude` makes in `inheritedSessionEnvironment`: an exported config home is the user's
    /// own choice, UNLESS it was inherited from a session rather than typed. It has to be decided
    /// here rather than inside `tally launch-dir`, because what gives a leak away is a terminal on
    /// stdout, and that command prints into a command substitution, which never is one.
    static func shimScript(_ shim: Shim) -> String {
        let unexported = "[[ -z \"${\(shim.envKey):-}\" ]]"
        // Claude only: the marker is Claude Code's, and a codex environment says nothing by
        // carrying it.
        let claude = shim == .claude
        let precedence = claude
            ? "# An exported \(shim.envKey) wins, unless it was inherited rather than typed (below)."
            : "# An explicitly exported \(shim.envKey) always wins."
        let leakClause = claude ? """
        # A terminal started from inside a Claude Code session inherits that session's config home
        # AND its child marker, so every window opened afterwards is stuck on that one account.
        # Claude Code spawns its real children through a pipe: the marker with stdout on a PIPE is a
        # real child, which follows its parent's home on purpose, while the same marker with stdout
        # on a TERMINAL cannot be describing this process at all. Dropping the marker is what makes
        # the session save its transcript again, so it happens whether or not Tally steers as well.
        # `+x` asks whether the variable is SET, which is the question `inheritedSessionEnvironment`
        # asks of it: an entrance that read an empty value as no marker would answer differently
        # from the other one, which is the whole defect this clause exists to close.
        inherited=0
        if [[ -t 1 && -n "${\(childSessionMarker)+x}" ]]; then
          inherited=1
          unset \(childSessionMarker)
        fi

        """ : ""
        let steered = claude ? "{ \(unexported) || (( inherited )); }" : unexported
        // The account half of the same repair, and it belongs INSIDE the steering branch. `tally
        // launch-dir` is silent in two cases of its own (policy Off, no eligible account:
        // LaunchDir.swift), so the eval below produces no `export` at all - and the leaked home,
        // still in the environment, is then obeyed by the launch this branch decided to steer. The
        // CLI makes the identical repair with `unsetenv` (Snapshot.swift). Not in the leak clause,
        // which runs with no tally on PATH, where nothing may be steered anywhere.
        let dropLeaked = claude
            ? "  # Steering prints nothing when Tally is Off or has no eligible account, and the\n"
            + "  # leaked home would then be obeyed by the launch this branch chose to steer.\n"
            + "  (( inherited )) && unset \(shim.envKey)\n"
            : ""
        // Codex only: the shim hands over the arguments it was typed with, and takes back an
        // argument vector (`set -- …`, printed by `shimLaunchArgs` in TallyCLI/LaunchDir.swift).
        //
        // It is the launch's PERMISSION MODE that travels this way and nothing else. Not because
        // the other axes reach a bare codex some other way: codex has no environment variable for
        // any of them (`Provider.modelEnvKey` is nil for it), and its model and effort are left to
        // its own settings here on purpose, where re-stating them would override a per-directory
        // choice the user made in codex itself (`launchSteering`, TallyCLI/LaunchDir.swift). The
        // permission mode is the one axis with neither excuse: it has flags and nothing else
        // delivers it, so Settings promised a mode that a bare `codex` then came up without, and
        // asked for approval on its first command (owner-reported 2026-09-07).
        //
        // The claude shim does not carry the clause: `tally claude` is the launch that applies its
        // permission mode, and turning bare `claude` into a bypassed session is not a change
        // anybody asked this to make.
        //
        // The MARKER is what makes the exchange safe in both directions. `--` in front of the
        // arguments tells the command that this caller can accept a vector back, so a tally from an
        // older build simply ignores the extra words, and a NEWER tally answering an older shim -
        // the window between an app update and the upkeep rewriting this file - prints no `set --`
        // line to a script that would have taken it literally and dropped what the user typed.
        let steerArgs = shim == .codex ? " -- \"$@\"" : ""
        // The shell keeps its PID across exec. An older tally does not recognize the
        // registration request (exit 2), and has no updater that checks this marker.
        let register = shim == .codex ? """
            if command -v tally > /dev/null 2>&1; then
              tally __codex-shim-start </dev/null >/dev/null 2>&1
              case $? in
                0|2) ;;
                *) echo "tally-shim: cannot start Codex safely during an update. Retry shortly." >&2; exit 75 ;;
              esac
            fi

        """ : ""
        // Claude only (v6, B-1213): a home exported by hand is obeyed UNLESS its account is under
        // its owner's reserve, which `tally launch-reserve` answers with refusal lines or nothing.
        // A marker still set here is a real child following its parent's home, which nobody chose.
        // The arguments go along behind `--` (as `steerArgs` hands codex's over) because the line
        // depends on the model this launch runs, and a typed `--model` is that model.
        let reserveCheck = claude ? """
        elif [[ -z "${\(childSessionMarker)+x}" ]] && command -v tally > /dev/null 2>&1; then
          eval "$(tally launch-reserve \(shim.rawValue) -- "$@" 2> /dev/null)" || true

        """ : ""
        return """
        #!/bin/bash
        # tally-shim v\(shimVersion): route bare `\(shim.rawValue)` through the Tally launch policy.
        # Managed by Tally.app (Settings → Integrations); safe to delete.
        # Without Tally on PATH this passes straight through.
        \(precedence)
        set -u
        \(leakClause)if \(steered) && command -v tally > /dev/null 2>&1; then
        \(dropLeaked)  eval "$(tally launch-dir \(shim.rawValue)\(steerArgs) 2> /dev/null)" || true
        \(reserveCheck)fi
        # THE CANDIDATE LIST ARRIVES ON FD 3, AND STDIN IS LEFT ALONE. Feeding the loop with
        # `done < <(which -a ...)` makes that pipe the standard input of the whole loop, so the
        # binary exec'd from inside it inherited an exhausted pipe where the caller's own stdin
        # should have been: `echo prompt | claude -p` read no prompt, and answered that it had been
        # given none. Every piped invocation on a machine with this shim installed was affected,
        # which is most of what scripts and hooks do with these two commands (v4).
        exec 3< <(which -a \(shim.rawValue))
        while IFS= read -r candidate <&3; do
          if [[ "$candidate" != "$HOME/.tally/bin/\(shim.rawValue)" ]]; then
            exec 3<&-
        \(register)    exec "$candidate" "$@"
          fi
        done
        exec 3<&-
        echo "tally-shim: real \(shim.rawValue) not found on PATH" >&2
        exit 127
        """
    }

    // MARK: Status

    func shimStatus(_ shim: Shim) -> Status { shimStatuses[shim] ?? .notInstalled }
    func canRemoveShim(_ shim: Shim) -> Bool { Self.shimRemovable(shimStatus(shim)) }

    /// Internal (not private) because the refresh that reads it lives in the other file.
    static func detectShim(_ shim: Shim) -> Status {
        let script = try? String(contentsOf: shim.scriptURL, encoding: .utf8)
        let block = (try? String(contentsOf: zshenvURL, encoding: .utf8))?.contains(blockBegin) ?? false
        return detectShim(script: script, blockPresent: block)
    }

    /// The word for a script and the shared PATH block, over values so a test never reads `~/.tally`.
    static func detectShim(script: String?, blockPresent: Bool) -> Status {
        // No script = not installed, full stop. The PATH block is SHARED between shims, so its
        // presence says nothing about THIS shim (installing codex alone must not make the claude
        // row read "broken").
        // ponytail: a script that cannot be read reads as absent (no Remove to press), read it with receiptFileData if that ever bites.
        guard let script else { return .notInstalled }
        guard shimScriptIsOurs(script) else { return foreignShimStatus }   // before the PATH check
        guard blockPresent else { return .broken(L("PATH entry is missing")) }
        return shimIsCurrent(script) ? .installed : .broken(L("Older version installed"))
    }

    /// Whether a script in our bin directory came from us: the header, and nothing else, says so.
    nonisolated static func shimScriptIsOurs(_ script: String) -> Bool {
        shimHeaderLine(script)?.hasPrefix(shimHeader) == true
    }

    /// Whether the script at `url` is one of ours that an older version wrote: the launch upkeep
    /// rewrites exactly these. Absent, unreadable and somebody else's are all "leave it".
    static func shimNeedsUpdate(at url: URL) -> Bool {
        guard let script = try? receiptText(url) else { return false }
        return shimScriptIsOurs(script) && !shimIsCurrent(script)
    }

    /// The row's word for a script somebody else put at our path. One value, so the press that must
    /// never take it (`shimRemovable`) and the detect that names it cannot drift apart (C1).
    nonisolated static var foreignShimStatus: Status { .broken(L("Not a script Tally manages")) }

    /// Whether Remove (and Remove all) may act on this row. Pure over the stored status, so the view
    /// body does no IO, the same shape as `cliToolRemovable`.
    nonisolated static func shimRemovable(_ status: Status) -> Bool { status != foreignShimStatus }

    // MARK: Install / remove

    func installShim(_ shim: Shim) {
        guard guardNotDev() else { return }
        lastError = nil
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: Self.binDirURL, withIntermediateDirectories: true)
            try Self.shimScript(shim).write(to: shim.scriptURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shim.scriptURL.path)
            try Self.upsertBlock(in: Self.zshenvURL, body: "export PATH=\"$HOME/.tally/bin:$PATH\"")
            recordManifest(shim.manifestKey, paths: [shim.scriptURL.path, Self.zshenvURL.path])
        } catch {
            lastError = error.localizedDescription
        }
        refresh()
    }

    /// Launch-time upkeep: a shim this app wrote at an older version is brought up to the current
    /// text, the same shape as `autoUpdateSkill` and `autoUpdateCompletion` (AppDelegate).
    ///
    /// IT EXISTS BECAUSE THE VERSION MARKER ON ITS OWN REACHES NOBODY. `detectShim` turns an older
    /// script into a Settings row reading Reinstall, and every launch until somebody opens that pane
    /// and presses it runs the old script - which for v3 meant handing the exec'd binary an
    /// exhausted pipe instead of the caller's stdin, on every `claude` and `codex` typed on the
    /// machine. A defect in a program that stands in front of two commands cannot wait behind a
    /// button.
    ///
    /// THE SAME RESTRAINT AS THE OTHER TWO: never an install where nothing is installed (an absent
    /// script is somebody's Remove, or a machine that never wanted this), and never a file that is
    /// not ours - a script in our own bin directory carrying no `tally-shim v` header was put there
    /// by somebody else and is left exactly as it is. The PATH block is not touched either: a
    /// missing one is the state a Reinstall press repairs, and this is upkeep rather than a press.
    func autoUpdateShims() {
        guard !BuildVariant.isUnshipped else { return }
        var rewritten = false
        for shim in Shim.allCases {
            guard Self.shimNeedsUpdate(at: shim.scriptURL) else { continue }
            guard (try? Self.shimScript(shim).write(to: shim.scriptURL, atomically: true,
                                                    encoding: .utf8)) != nil else { continue }
            // An atomic write is a new file, so the mode it lands with is whatever the umask allows
            // - and a shim that is not executable is a `claude` that stops working.
            try? FileManager.default.setAttributes([.posixPermissions: 0o755],
                                                   ofItemAtPath: shim.scriptURL.path)
            rewritten = true
        }
        if rewritten { refresh() }
    }

    /// An absent script is a removed one, and one that is not ours is not ours to take; a script
    /// that cannot be read, or will not delete, is thrown, so the receipt and PATH block stay (C1, C3).
    static func removeShimScript(at url: URL) throws {
        guard try receiptFileCarries(url, shimScriptIsOurs) else { return }
        try FileManager.default.removeItem(at: url)
    }

    /// Whether a script is, or may be, at `url`. One we cannot look at counts as there
    /// (`receiptFileData`), so the shared PATH block is never stripped from under it.
    static func shimScriptMayRemain(_ url: URL) -> Bool {
        do { return try receiptFileData(url) != nil } catch { return true }
    }

    func removeShim(_ shim: Shim) {
        guard guardNotDev() else { return }
        lastError = nil
        do {
            // A script that will not go keeps its receipt and the PATH block: throw before either.
            try Self.removeShimScript(at: shim.scriptURL)
            // The PATH block serves every shim - strip it only when the last one is gone.
            let anyLeft = Shim.allCases.contains { Self.shimScriptMayRemain($0.scriptURL) }
            if !anyLeft { try Self.stripBlock(in: Self.zshenvURL) }
            recordManifest(shim.manifestKey, paths: nil)
        } catch {
            lastError = error.localizedDescription
        }
        refresh()
    }
}
