import Foundation

// WHICH SESSION A DIRECTORY NAMES, and the whole of what `--project` adds to `tally session send`.
//
// ADDRESSING, NOT A SECOND SEND PATH. What this file produces is a pid, handed straight back to the
// `--session` route in SessionInputCommand.swift: the same roster question, the same refusals, the
// same Codex capability check. A caller that says `--project <dir>` is saying "look the pid up for
// me", and anything it would have been told about that pid it is still told.
//
// WHY A CALLER WOULD RATHER NOT TYPE THE PID. A pid is what an agent has least of: it is minted at
// spawn, changes on every restart and handoff, and the thing a script actually holds is the
// directory it is working in. `tally status --json` publishes both, so the lookup was always
// possible and was always written out by hand, once per caller, each with its own idea of what
// counts as a match.
//
// THE CHECKOUT IS THE ADDRESS, not the repository. Two parallel lines of one repo are two
// conversations with two inboxes (StatusReport.Session says so where `directory` and `project` are
// declared), so a worktree's directory does not name the trunk's session and the trunk's does not
// name a worktree's. That is the deliberate half of this: matching at repository grain would let a
// line meant for one line of work be typed into another, and no caller could tell from the exit
// code that it had happened.
//
// AMBIGUITY IS REFUSED RATHER THAN RESOLVED. Several sessions in one directory is the ordinary case
// here (a Claude and a Codex side by side, or two agents in one checkout), and there is no rule for
// picking between them that a caller would agree with in advance. So the refusal lists what is
// there, with the pid to name and the provider to narrow by, which is the answer the caller needs
// rather than a guess that lands somebody's text in the wrong conversation.
//
// A BARE NAME IS THE OTHER THING `--project` TAKES, and it is decided on the spelling alone
// (`project_kind`, rust/crates/session-send/src/grammar.rs): a word with no slash, no `~` and no
// leading dot is matched against the last component of each directory the roster publishes. What a
// caller holds is often the project's name rather than its checkout, and writing the path out is the
// step that made this flag worth skipping. The disk is not consulted for that decision, on purpose.
// This file keeps only the path half (`sessionProjectDirectory`: cwd, tilde, realpath).

// MARK: - The roster, as the lookup needs to see it

/// One supervised session, reduced to the four fields this lookup reads.
///
/// A VALUE OF ITS OWN rather than `StatusReport.Session`, so the rule can be asserted against a
/// roster written by hand. The report's own type is an encoding contract with a dozen fields, and a
/// test that had to fill every one of them to ask "which session is in this directory" would be
/// asserting the contract rather than the rule.
struct SessionProjectCandidate: Equatable {
    /// The provider process, which is the pid `--session` is given. Absent when the supervisor
    /// cannot prove one, which is the one case a matching session still cannot be addressed.
    var pid: Int?
    /// The checkout it was launched in, fully resolved (`StatusReport.Session.directory`).
    var directory: String?
    /// `claude` or `codex`, as the report publishes it.
    var provider: String?
    /// What it is doing, for the refusal to quote. Absent from a supervisor too old to publish one.
    var state: String?
    /// Its short address (`sessions[].address`) and the supervisor behind it, which is what an
    /// address resolves to. Absent from a supervisor too old to publish them.
    var address: String? = nil
    var supervisorPid: Int? = nil
    /// The supervisor's kernel start time and the sidecar's binding id, read with the roster: what
    /// `resolve` (rust/crates/session-send/src/resolve.rs) checks the chosen window against.
    var supervisorStart: String? = nil
    var bindingId: String? = nil
}

/// Every live session, as this lookup sees it.
///
/// THROUGH THE ONE SCAN the report itself is folded from (`sessionReadings`), rather than a second
/// walk of the state directory or a subprocess reading our own JSON back: a second notion of which
/// sessions exist would be free to disagree with the one `tally status --json` publishes, and the
/// caller that reads that JSON to pick a directory would then be told there is nothing there.
func liveSessionProjectCandidates() -> [SessionProjectCandidate] {
    let dir = supervisorStateDir
    return sessionReadings().sessions.map { sessionProjectCandidate($0, dir: dir) }
}

/// One roster reading as the resolver wants it, with the supervisor start and the sidecar binding id
/// read now. Shared by every verb that resolves and by `tally session list`, so both see one roster.
func sessionProjectCandidate(_ reading: StatusReport.Session, dir: URL) -> SessionProjectCandidate {
    let supervisor = reading.supervisorPid.flatMap { pid_t(exactly: $0) }
    return SessionProjectCandidate(
        pid: reading.pid, directory: reading.directory, provider: reading.provider, state: reading.state,
        address: reading.address, supervisorPid: reading.supervisorPid,
        supervisorStart: supervisor.flatMap { sendAddressStart($0) },
        bindingId: supervisor.flatMap { readSendAddress(pid: String($0), dir: dir)?.bindingID })
}

// MARK: - The lookup

/// What a directory turns out to name.
enum SessionProjectMatch: Equatable {
    /// Exactly one, by the pid `--session` would have been given.
    case one(String)
    /// Nothing supervised was launched there at all.
    case noSession
    /// Sessions are there, and none is the provider that was asked for. Carries what IS there, so
    /// the refusal can show the caller the filter it should drop or change.
    case noneOfProvider([SessionProjectCandidate])
    /// Matching sessions are there and none of them publishes a pid to type into.
    case unaddressable([SessionProjectCandidate])
    /// More than one, which is refused rather than picked between.
    case ambiguous([SessionProjectCandidate])
    /// Every matching session is asleep: nothing there has a composer to type into.
    case asleep([SessionProjectCandidate])
}

/// The one spelling of a directory, so a caller's typing and the roster's publication can be
/// compared at all.
///
/// The roster's `directory` is the fully resolved checkout (`pickProject` puts it through
/// `realpathString`, GitRepoRoot.swift's POSIX `realpath` wrapper), and what a caller types is
/// whatever its shell handed it: a relative path, a `~`, a trailing slash, a symlinked parent. All
/// four compare unequal to a resolved path as strings, so each is undone here before the comparison
/// rather than guessed at afterwards - through `realpathString` itself, and not Foundation's
/// `resolvingSymlinksInPath()`: the two disagree under `/tmp`, `/var` and `/etc`, which macOS mounts
/// as symlinks into `/private`. `resolvingSymlinksInPath()` documents stripping a leading `/private`
/// back off when the result names the same file without it; `realpath` does not. A checkout under
/// any of those roots, compared the Foundation way, never matched the roster entry for it, which is
/// compared the `realpathString` way.
///
/// Returns nil only for an empty path, which the grammar has already refused; the guard is here so
/// the rule cannot be reached from a future caller that has not.
func sessionProjectDirectory(_ path: String,
                             cwd: String = FileManager.default.currentDirectoryPath) -> String? {
    guard !path.isEmpty else { return nil }
    let expanded = (path as NSString).expandingTildeInPath
    let absolute = expanded.hasPrefix("/")
        ? expanded
        : (cwd as NSString).appendingPathComponent(expanded)
    let resolved = realpathString(absolute)
    // `realpath` itself canonicalizes a trailing slash away once the path exists, so this only
    // still does anything on the path realpath could NOT resolve (nothing there to canonicalize):
    // `realpathString` hands that one back unchanged, trailing slash included, and without this a
    // caller's unresolvable `--project foo/` would compare unequal to the very same `--project foo`.
    guard resolved.count > 1, resolved.hasSuffix("/") else { return resolved }
    return String(resolved.dropLast())
}

// MARK: - The lookup, once there is a directory

/// Which session that directory names, if one does.
///
/// Pure, and the whole of the decision: the live caller differs from a test only in where the
/// roster came from.
func sessionProjectMatch(_ sessions: [SessionProjectCandidate], directory: String,
                         provider: String?) -> SessionProjectMatch {
    // THE DECISION IS THE RUST CRATE'S (rust/crates/session-send, resolve.rs): which windows are
    // here, which are asleep, whether more than one is left. Two live matches are `ambiguous` there
    // and nothing here picks between them; this only turns its answer into the type the refusals
    // below are worded from.
    let found = sendMatchDirectory(candidates: sessions.map(\.ffi), directory: directory,
                                   provider: provider)
    let rows = found.indices.map { sessions[Int($0)] }
    switch found.kind {
    case .one:
        guard let pid = rows.first?.pid else { return .unaddressable(rows) }
        return .one(String(pid))
    case .noneOfProvider: return .noneOfProvider(rows)
    case .unaddressable: return .unaddressable(rows)
    case .ambiguous: return .ambiguous(rows)
    case .asleep: return .asleep(rows)
    case .notFound, .providerMismatch: return .noSession
    }
}

// MARK: - What the caller is told

/// Why that directory could not be typed into, or nil when it could: the Rust crate's sentence for the
/// outcome (`send_directory_refusal`), so no wording lives here.
func sessionProjectRefusal(_ match: SessionProjectMatch, directory: String, provider: String?,
                           sessions: [SessionProjectCandidate] = [],
                           surface: FfiSendSurface = .type) -> String? {
    let kind: FfiMatchKind
    let rows: [SessionProjectCandidate]
    switch match {
    case .one: return nil
    case .noSession: (kind, rows) = (.notFound, [])
    case .noneOfProvider(let here): (kind, rows) = (.noneOfProvider, here)
    case .asleep(let here): (kind, rows) = (.asleep, here)
    case .unaddressable(let here): (kind, rows) = (.unaddressable, here)
    case .ambiguous(let here): (kind, rows) = (.ambiguous, here)
    }
    // The outcome's rows are its own candidates, in order: indices into exactly that list.
    return sendDirectoryRefusal(candidates: rows.map(\.ffi), directory: directory, provider: provider, kind: kind,
                                indices: rows.indices.map { UInt32($0) }, surface: surface).message
}

/// What a command line the grammar refused ends with: the reason when one `--target` value is the
/// cause (rc 2, `error.kind: usage` under `--json`), the usage text otherwise. Both come from the
/// Rust grammar's one scan of the line (`send_grammar_fault`), for the verb that refused it.
func reportSendUsage(_ args: [String], usage: String, transport: String, verb: FfiGrammarVerb) -> Int32 {
    let fault = sendGrammarFault(verb: verb, args: args)
    guard let problem = fault.targetProblem else {
        warn(usage)
        return 2
    }
    return reportSendRefusal(SendRefusal(problem), json: fault.json, transport: transport)
}
