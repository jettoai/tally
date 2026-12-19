import Foundation

// The session telling its supervisor which conversation it is in (TranscriptIdentity.swift), which
// is what replaces the mtime guess three separate defects grew out of.
//
// Claude Code hands its status-line command a JSON object on every render, carrying `session_id` and
// `transcript_path`. Tally's status line IS that command, so the answer arrives on its own, from the
// process doing the writing. The two sides are asserted separately: what a render publishes (and,
// just as important, when it publishes NOTHING), and what a supervisor does with it.

func runTranscriptIdentityChecks() {
    // MARK: - 35a. The report file

    /// A fixture process: a start time derived from the pid, so every invented process has a
    /// DISTINCT one without any check having to spell it out.
    func syntheticStart(_ pid: pid_t) -> Int64 { Int64(pid) * 1_000 }
    func synthetic(_ pid: pid_t) -> ProcessStamp {
        ProcessStamp(pid: pid, startedAt: syntheticStart(pid))
    }

    check("a report parses into the conversation and the process that drew it",
          parseTranscriptIdentity("fa4677f4-e618\n4242\n4242000\n")
              == TranscriptIdentity(id: "fa4677f4-e618", claudeCode: synthetic(4242)))
    check("no trailing newline is fine",
          parseTranscriptIdentity("conv-1\n99\n99000")?.claudeCode == synthetic(99))
    check("an id with no pid is no report", parseTranscriptIdentity("conv-1\n") == nil)
    check("a pid with no id is no report", parseTranscriptIdentity("\n4242\n4242000") == nil)
    check("a report naming something that cannot be a transcript is no report",
          parseTranscriptIdentity("../../etc/passwd\n4242\n4242000") == nil)
    check("and neither is one whose pid is not a number",
          parseTranscriptIdentity("conv-1\nlater\n4242000") == nil)
    // Zero is not a process anyone can be the child of, and it is what a truncated or half-written
    // second line reads as.
    check("a zero pid is no report", parseTranscriptIdentity("conv-1\n0\n4242000") == nil)
    check("and a start time that is not a number is no report",
          parseTranscriptIdentity("conv-1\n4242\nlater") == nil)
    check("nor is one that is zero", parseTranscriptIdentity("conv-1\n4242\n0") == nil)

    // THE COMPATIBILITY CLAIM, in both directions (parseTranscriptIdentity states why only one of
    // them is free): an older reader keeps its two lines, and this one refuses a report that has
    // only those two rather than inventing the field it is missing.
    check("a report from before the start time existed is no report to this reader",
          parseTranscriptIdentity("conv-1\n4242\n") == nil)
    // The path is the fourth line and the only optional one (#26).
    check("a three-line report is whole, and carries no path",
          parseTranscriptIdentity("conv-1\n4242\n4242000\n")?.path == nil
              && parseTranscriptIdentity("conv-1\n4242\n4242000\n\n")?.path == nil
              && parseTranscriptIdentity("conv-1\n4242\n4242000")?.claudeCode == synthetic(4242))
    check("a fourth line is the path, and leaves the first three reading as they did",
          parseTranscriptIdentity("conv-1\n4242\n4242000\n/p/a b/conv-1.jsonl\n")
              == TranscriptIdentity(id: "conv-1", claudeCode: synthetic(4242),
                                    path: "/p/a b/conv-1.jsonl"))
    // The sweep at the end of this block reaps a DEAD pid's documents and keeps a live one's, so the
    // pid it runs on is one this machine is not running, asked for rather than assumed
    // (`deadFixturePid`, main.swift, which carries what the hard-coded 4242 cost). The anchor below
    // is what keeps that helper's last-resort fallback from passing for an answer, and its five
    // digits stay clear of the 9999 the addressing check further down has to be distinct from.
    let deadPid = deadFixturePid()
    let deadPidKey = String(deadPid)
    check("the fixture's dead pid really is dead", !supervisorAlive(deadPid))
    let roundTrip = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-identity-\(UUID().uuidString)")
    check("a session with no report reads as nil",
          readTranscriptIdentity(pid: deadPidKey, dir: roundTrip) == nil)
    writeTranscriptIdentity(TranscriptIdentity(id: "conv-1", claudeCode: synthetic(77)),
                            pid: deadPidKey, dir: roundTrip)
    let body = (try? String(contentsOf: transcriptIdentityFile(pid: deadPidKey, dir: roundTrip),
                            encoding: .utf8)) ?? ""
    let bodyLines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    check("the conversation and the pid keep the lines an older reader takes them from",
          bodyLines.count > 2 && bodyLines[0] == "conv-1" && bodyLines[1] == "77"
              && bodyLines[2] == "77000")
    check("a written report round-trips",
          readTranscriptIdentity(pid: deadPidKey, dir: roundTrip)
              == TranscriptIdentity(id: "conv-1", claudeCode: synthetic(77)))
    check("and it is addressed to one session only",
          readTranscriptIdentity(pid: "9999", dir: roundTrip) == nil)
    // The document joins the family the state directory sweeps, or a dead session's copy would
    // outlive it and be read by whatever takes the pid next.
    check("the sweep recognises this document as one of ours",
          supervisorStatePid(ofFile: deadPidKey + transcriptIdentitySuffix) == deadPid)
    sweepDeadSupervisorState(dir: roundTrip)
    check("…so a dead supervisor's report is swept",
          readTranscriptIdentity(pid: deadPidKey, dir: roundTrip) == nil)
    try? FileManager.default.removeItem(at: roundTrip)

    // MARK: - 35a2. Which process ran the status line

    // THE PARENT IS THE ANSWER ONLY WHEN NOBODY CUSTOMISED ANYTHING: a user who already had a status
    // line gets ours registered with a `||` in it, which the shell must stay alive to finish, so
    // `getppid()` is that shell (measured 2026-08-08; claudeCodeThatRanUs states the whole rule).
    //
    // The table is injected because these chains cannot be built out of real processes: the point is
    // the SHAPE of an ancestry, and a test that had to spawn a shell to spawn a shell would be
    // asserting the fixture. The real reader is asserted against this process further down.
    func ancestry(_ chain: [(pid_t, pid_t, String)])
        -> (pid_t) -> (parent: pid_t, name: String, startedAt: Int64)? {
        let table = Dictionary(uniqueKeysWithValues: chain.map {
            ($0.0, (parent: $0.1, name: $0.2, startedAt: syntheticStart($0.0)))
        })
        return { table[$0] }
    }
    // Claude Code's own executable name is its version (measured 2026-08-08: `2.1.226`), which is
    // the one thing the walk needs of it - that it is not a shell.
    let plain = ancestry([(700, 600, "2.1.226"), (600, 1, "tally")])
    check("with no wrapper the status line's parent is the answer",
          claudeCodeThatRanUs(from: { 700 }, process: plain) == synthetic(700))
    let wrapped = ancestry([(701, 700, "sh"), (700, 600, "2.1.226"), (600, 1, "tally")])
    check("a wrapped status line reports the Claude Code above the shell that ran it",
          claudeCodeThatRanUs(from: { 701 }, process: wrapped) == synthetic(700))
    check("…and it carries that process's start time, not only its number",
          claudeCodeThatRanUs(from: { 701 }, process: wrapped)?.startedAt == syntheticStart(700))
    let twoShells = ancestry([(702, 701, "bash"), (701, 700, "zsh"), (700, 600, "2.1.226")])
    check("…however many shells stand in between",
          claudeCodeThatRanUs(from: { 702 }, process: twoShells) == synthetic(700))
    // THE WALK STOPS AT THE FIRST NON-SHELL, and that is the safety rather than an optimisation: a
    // bare `claude` started from inside a supervised session has the OUTER Claude Code further up
    // this same chain, and a search that climbed until it matched a supervisor's child would publish
    // the inner conversation onto the outer session. Here the inner one is not a supervisor's child
    // at all, and the walk still stops at it - so the corroboration below refuses, as it must.
    let nestedChain = ancestry([(703, 702, "sh"), (702, 701, "2.1.226"), (701, 700, "zsh"),
                                (700, 600, "2.1.226")])
    check("the walk stops at the process that ran us, not at the first supervised one",
          claudeCodeThatRanUs(from: { 703 }, process: nestedChain) == synthetic(702))
    // Refusals, each publishing nothing rather than guessing.
    var deepChain: [(pid_t, pid_t, String)] = (0..<12).map {
        (pid_t(800 + $0), pid_t(801 + $0), "zsh")
    }
    deepChain.append((812, 1, "2.1.226"))
    let deepShells = ancestry(deepChain)
    check("an ancestry of shells deeper than the limit is no answer",
          claudeCodeThatRanUs(from: { 800 }, process: deepShells) == nil)
    check("…and it is the limit that refuses rather than the chain running out",
          claudeCodeThatRanUs(from: { 800 }, limit: 20, process: deepShells) == synthetic(812))
    let orphaned = ancestry([(704, 1, "sh"), (1, 0, "launchd")])
    check("a shell reparented to launchd is no answer",
          claudeCodeThatRanUs(from: { 704 }, process: orphaned) == nil)
    check("a process that cannot be read is no answer",
          claudeCodeThatRanUs(from: { 999_999 }, process: ancestry([])) == nil)

    // TWO OBSERVATIONS, AND THEY HAVE TO AGREE. A walk is a sequence of separate readings, so a
    // descheduled render can splice the OLD pid onto the NEW process's start time and produce a
    // stamp that is valid for a conversation it knows nothing about (claudeCodeThatRanUs states the
    // race). Both fixtures below reproduce it by changing something BETWEEN the passes, which a
    // static table cannot express - hence readers that answer differently on later calls.
    var passes = 0
    func counting() -> pid_t { passes += 1; return 701 }
    check("a stable ancestry answers, and it took two passes to say so",
          claudeCodeThatRanUs(from: counting, process: wrapped) == synthetic(700) && passes == 2)
    // The parent exits between the passes. The kernel reparents us to launchd the instant it does,
    // so the very reading the splice depends on is the one that gives it away.
    var readings = 0
    func reparented() -> pid_t { readings += 1; return readings == 1 ? 701 : 1 }
    check("an ancestry that lost its Claude Code between the passes is no answer",
          claudeCodeThatRanUs(from: reparented, process: wrapped) == nil)
    // The other half: the pid still reads, but the process wearing it is now the successor.
    var lookups = 0
    func recycling(_ pid: pid_t) -> (parent: pid_t, name: String, startedAt: Int64)? {
        lookups += 1
        switch pid {
        case 701: return (parent: 700, name: "sh", startedAt: syntheticStart(701))
        case 700: return (parent: 600, name: "2.1.226",
                          startedAt: syntheticStart(700) + (lookups > 2 ? 1 : 0))
        default: return nil
        }
    }
    check("a pid that changed hands between the passes is refused rather than spliced",
          claudeCodeThatRanUs(from: { 701 }, process: recycling) == nil)
    // The real reader, against the one process this suite can be certain about.
    check("the kernel reading names this process's own parent",
          processIdentity(getpid())?.parent == getppid())
    check("…and a pid nobody is using reads as nothing", processIdentity(999_999) == nil)
    // THE START TIME IS A FACT ABOUT THE PROCESS, not about the reading: two readings of the same
    // live pid have to agree, or comparing them would refuse this session's own child every tick.
    check("…and a live process's start time is the same on every reading",
          processStamp(getpid()) != nil && processStamp(getpid()) == processStamp(getpid()))
    check("…while this process and its parent do not share one",
          processStamp(getpid())?.startedAt != processStamp(getppid())?.startedAt)
    check("a test binary is not a shell, so the walk stops on it",
          claudeCodeThatRanUs(from: getpid) == processStamp(getpid()))

    // MARK: - 35a3. A status line wrapped by a program that is not a shell (jettoai/tally#18)

    // The walk crosses such a program only when it cannot be a Claude Code AND is younger than the
    // wrapper age; after a crossing only a Claude Code-looking process is an answer. Every row here
    // carries its own start time, and the clock and the executable lookup are injected.
    let wNow: Int64 = 1_000_000_000_000
    let young = wNow - 1_000_000
    let old = wNow - 100_000_000
    func wrapperChain(_ rows: [(pid_t, pid_t, String, Int64)])
        -> (pid_t) -> (parent: pid_t, name: String, startedAt: Int64)? {
        let table = Dictionary(uniqueKeysWithValues: rows.map {
            ($0.0, (parent: $0.1, name: $0.2, startedAt: $0.3))
        })
        return { table[$0] }
    }
    func walk(_ rows: [(pid_t, pid_t, String, Int64)], from: pid_t, limit: Int = 8,
              paths: [pid_t: String] = [:]) -> ProcessStamp? {
        claudeCodeThatRanUs(from: { from }, limit: limit, process: wrapperChain(rows),
                            executablePath: { paths[$0] }, now: wNow)
    }
    func stamp(_ pid: pid_t, _ startedAt: Int64) -> ProcessStamp {
        ProcessStamp(pid: pid, startedAt: startedAt)
    }
    let behindDeck: [(pid_t, pid_t, String, Int64)] = [(701, 702, "sh", young),
        (702, 703, "agent-deck", young), (703, 704, "sh", young), (704, 600, "2.1.226", old),
        (600, 1, "tally", old)]
    check("35a3 a young non-shell wrapper and the shells around it are crossed",
          walk(behindDeck, from: 701) == stamp(704, old))
    check("35a3 an old non-shell is not crossed, which is the behaviour before the fix",
          walk([(701, 702, "sh", young), (702, 703, "agent-deck", old)], from: 701)
              == stamp(702, old))
    check("35a3 after a crossing, reaching tally is no answer",
          walk([(701, 702, "agent-deck", young), (702, 600, "tally", old)], from: 701) == nil)
    check("35a3 …and so is reaching an old process that cannot be a Claude Code",
          walk([(701, 702, "agent-deck", young), (702, 600, "weird", old)], from: 701) == nil)
    check("35a3 …while a node runtime above the wrapper is taken for the Claude Code",
          walk([(701, 702, "agent-deck", young), (702, 600, "node", old)], from: 701)
              == stamp(702, old))
    check("35a3 a young node is never crossed (a node-based wrapper reads as Claude Code)",
          walk([(701, 702, "node", young), (702, 600, "2.1.226", old)], from: 701)
              == stamp(701, young))
    check("35a3 a young tally is never crossed",
          walk([(701, 600, "tally", young)], from: 701) == stamp(701, young))
    let claudePath = "/Users/x/.local/share/claude/versions/2.1.226"
    check("35a3 a young process whose executable is a Claude Code install stops the walk",
          walk([(701, 600, "foo", young)], from: 701, paths: [701: claudePath]) == stamp(701, young)
              && walk([(701, 600, "foo", young)], from: 701, paths: [701: "/opt/homebrew/bin/claude"])
                  == stamp(701, young))
    check("35a3 …and one whose executable is something else is crossed",
          walk([(701, 702, "foo", young), (702, 600, "2.1.226", old)], from: 701,
               paths: [701: "/opt/homebrew/bin/agent-deck"]) == stamp(702, old))
    let innerBehindDeck: [(pid_t, pid_t, String, Int64)] = [(701, 702, "agent-deck", young),
        (702, 703, "2.1.226", old), (703, 704, "zsh", old), (704, 600, "2.1.226", old)]
    check("35a3 an inner Claude Code behind its own wrapper is the answer, not the outer one",
          walk(innerBehindDeck, from: 701) == stamp(702, old))
    check("35a3 shells and wrappers count against the limit, and a bigger limit finds the Claude Code",
          walk(behindDeck, from: 701, limit: 3) == nil && walk(behindDeck, from: 701, limit: 4)
              == stamp(704, old))
    let deckChain = wrapperChain(behindDeck)
    var wrappedPasses = 0
    check("35a3 a wrapped ancestry still takes two agreeing passes",
          claudeCodeThatRanUs(from: { wrappedPasses += 1; return 701 }, process: deckChain,
                              executablePath: { _ in nil }, now: wNow) == stamp(704, old)
              && wrappedPasses == 2)
    var wrapperLookups = 0
    func swapped(_ pid: pid_t) -> (parent: pid_t, name: String, startedAt: Int64)? {
        wrapperLookups += 1
        guard pid == 704, let row = deckChain(pid) else { return deckChain(pid) }
        return (row.parent, row.name, row.startedAt + (wrapperLookups > 4 ? 1 : 0))
    }
    check("35a3 a Claude Code pid that changed hands between the passes is refused",
          claudeCodeThatRanUs(from: { 701 }, process: swapped, executablePath: { _ in nil },
                              now: wNow) == nil)
    check("35a3 couldBeClaudeCode reads runtimes, versions and install paths widely",
          ["claude", "Claude", "node", "bun", "deno", "2.1.283"].allSatisfy {
              couldBeClaudeCode(name: $0, path: nil) }
              && couldBeClaudeCode(name: "x", path: "/a/claude/versions/9")
              && ["agent-deck", "python3", "tally"].allSatisfy {
                  !couldBeClaudeCode(name: $0, path: "/usr/local/bin/\($0)") })

    // MARK: - 35b. What one render publishes, and when it publishes nothing

    // The addressing is the prompt hooks' own rule (`SessionMarkerTrust.corroborated`), and a status
    // line is in the strongest position to satisfy it: the Claude Code that ran it is the one whose
    // conversation it reports, which is the pid each supervisor publishes about its own child.
    //
    // This tally-named harness is the supervisor; its real child supplies the process witness.
    let claudeProcess = legacySupervisorFixture()
    defer { claudeProcess.terminate(); claudeProcess.waitUntilExit() }
    let claudeCodePID = claudeProcess.processIdentifier
    let claudeCode = processStamp(claudeCodePID)!
    let supervisor = String(getpid())
    let writeDir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-identity-write-\(UUID().uuidString)")
    let projectCwd = FileManager.default.temporaryDirectory
        .appendingPathComponent("tally-identity-cwd-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: projectCwd, withIntermediateDirectories: true)
    markSupervisorLive(pid: supervisor, dir: writeDir)
    writeSupervisorCwd(projectCwd.path, pid: supervisor, dir: writeDir)
    writeSupervisorChild(claudeCodePID, pid: supervisor, dir: writeDir)

    // THE ANSWER IS A CONTRACT, not a convenience: the status line's other channel records the
    // session ITSELF when this one reports false (UnmanagedLaunch.swift), so every shape below is
    // asserted for what it returns as well as for what it writes. Over-naming a session on both
    // channels would be harmless (the live set is a union of ids); a supervised session answering
    // false would put a second witness track on a session that already has one.
    check("a render publishes the conversation it drew for, and says a supervisor has it",
          reportTranscriptIdentity(sessionID: "conv-1", cwd: projectCwd.path,
                                   claudeCode: claudeCode, marker: supervisor, dir: writeDir))
    check("…and that is what landed",
          readTranscriptIdentity(pid: supervisor, dir: writeDir)
              == TranscriptIdentity(id: "conv-1", claudeCode: claudeCode))

    // WRITES MUST BE RARE: a render can happen several times a second, and the value only changes
    // when the conversation does. A second render saying the same thing must not touch the disk at
    // all, which is asserted the only way it can be - the file does not move.
    let published = transcriptIdentityFile(pid: supervisor, dir: writeDir)
    let ageMark = Date(timeIntervalSince1970: 1_800_000_000)
    try! FileManager.default.setAttributes([.modificationDate: ageMark],
                                           ofItemAtPath: published.path)
    check("a render that would say the same thing still reports a supervisor has this session",
          reportTranscriptIdentity(sessionID: "conv-1", cwd: projectCwd.path,
                                   claudeCode: claudeCode, marker: supervisor, dir: writeDir))
    let unchanged = (try? FileManager.default.attributesOfItem(atPath: published.path))?[.modificationDate] as? Date
    check("…and does not write at all", unchanged == ageMark)
    // …and one that has something new to say does.
    reportTranscriptIdentity(sessionID: "conv-2", cwd: projectCwd.path, claudeCode: claudeCode,
                             marker: supervisor, dir: writeDir)
    check("a `/clear` is published on the very next render",
          readTranscriptIdentity(pid: supervisor, dir: writeDir)?.id == "conv-2")
    // The same conversation under a path nobody has published yet is something new to say.
    publishConversationIdentity(sessionID: "conv-2", cwd: projectCwd.path, claudeCode: claudeCode,
                                marker: supervisor, dir: writeDir,
                                transcriptPath: "/p/slug/conv-2.jsonl")
    check("the path Claude Code gave is published with the conversation",
          readTranscriptIdentity(pid: supervisor, dir: writeDir)?.path == "/p/slug/conv-2.jsonl")
    reportTranscriptIdentity(sessionID: "conv-2", cwd: projectCwd.path, claudeCode: claudeCode,
                             marker: supervisor, dir: writeDir,
                             transcriptPath: "/p/slug\n/conv-2.jsonl")
    check("a path that would break the line format is published as no path",
          readTranscriptIdentity(pid: supervisor, dir: writeDir)
              == TranscriptIdentity(id: "conv-2", claudeCode: claudeCode))

    // THE MODEL RIDES THE SAME REPORT (B-5881). `/model` changes the model and nothing else a render
    // says, so the conversation-unchanged early return must not swallow it: that is the whole bug.
    func render(_ model: String?) {
        reportTranscriptIdentity(sessionID: "conv-2", cwd: projectCwd.path, claudeCode: claudeCode,
                                 marker: supervisor, dir: writeDir, modelID: model)
    }
    render("claude-opus-5-5")
    check("a render publishes the model it drew for, stamped with the Claude Code that drew it",
          readStatuslineModel(pid: supervisor, dir: writeDir)
              == StatuslineModel(id: "claude-opus-5-5", claudeCode: claudeCode))
    render("claude-sonnet-5-5")
    check("a switch with the same conversation is published on that render",
          readStatuslineModel(pid: supervisor, dir: writeDir)?.id == "claude-sonnet-5-5")
    let modelFile = statuslineModelFile(pid: supervisor, dir: writeDir)
    // `try?`: a missing file must fail the check below rather than trap the whole suite.
    try? FileManager.default.setAttributes([.modificationDate: ageMark], ofItemAtPath: modelFile.path)
    render("claude-sonnet-5-5")
    check("a render that says the same model again does not write it",
          ((try? FileManager.default.attributesOfItem(atPath: modelFile.path))?[.modificationDate]
              as? Date) == ageMark)
    // A previous value must never stand in for the current one.
    for unusable in ["<synthetic>", "gpt-5", "claude with space", "", nil] as [String?] {
        render("claude-opus-5-5")
        render(unusable)
        check("a render with no usable model id (\(unusable ?? "nil")) removes the file",
              readStatuslineModel(pid: supervisor, dir: writeDir) == nil
                  && !FileManager.default.fileExists(atPath: modelFile.path))
    }
    check("the model file is registered for the sweep of a dead session's documents",
          supervisorStateSuffixes.contains(statuslineModelSuffix)
              && supervisorStatePid(ofFile: "4242\(statuslineModelSuffix)") == 4242)
    check("a half-written or foreign model file reads as no report",
          parseStatuslineModel("claude-opus-5-5\n") == nil
              && parseStatuslineModel("<synthetic>\n7\n9\n") == nil)
    render("claude-sonnet-5-5")        // leave the report in place for the checks that follow

    // THE WRAPPED REGISTRATION, END TO END. This is the one a user with a status line of their own
    // gets, and before the walk above it published NOTHING for them: the shell in between failed the
    // corroboration, silently, with the mtime guess left in place and no symptom anywhere. The
    // ancestry is injected and the supervisor pair is real, so what is asserted is the join between
    // them - and the published stamp being the INJECTED start time is how it is visible that the
    // report carries what the walk found rather than a second, separate reading.
    let throughShell = ancestry([(90001, 90002, "sh"), (90002, claudeCodePID, "zsh"),
                                 (claudeCodePID, pid_t(supervisor) ?? 1, "2.1.226")])
    reportTranscriptIdentity(sessionID: "conv-wrapped", cwd: projectCwd.path,
                             claudeCode: claudeCodeThatRanUs(from: { 90001 }, process: throughShell),
                             marker: supervisor, dir: writeDir)
    check("a status line wrapping the user's own still publishes its conversation",
          readTranscriptIdentity(pid: supervisor, dir: writeDir)
              == TranscriptIdentity(id: "conv-wrapped", claudeCode: synthetic(claudeCodePID)))

    // NOTHING TO TELL, AND NOBODY TO TELL IT TO. An unsupervised `claude` running Tally's status
    // line has no marker, and that is where this path stops - before it touches the disk at all.
    let bare = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-identity-bare-\(UUID().uuidString)")
    check("an unsupervised session reports that nobody has it",
          !reportTranscriptIdentity(sessionID: "conv-1", cwd: projectCwd.path,
                                    claudeCode: claudeCode, marker: nil, dir: bare))
    check("…and publishes nothing", !FileManager.default.fileExists(atPath: bare.path))
    reportTranscriptIdentity(sessionID: nil, cwd: projectCwd.path, claudeCode: claudeCode,
                             marker: supervisor, dir: bare)
    check("a payload with no session id publishes nothing either",
          !FileManager.default.fileExists(atPath: bare.path))
    reportTranscriptIdentity(sessionID: "../../evil", cwd: projectCwd.path,
                             claudeCode: claudeCode, marker: supervisor, dir: bare)
    check("and neither does one naming something that cannot be a transcript",
          !FileManager.default.fileExists(atPath: bare.path))
    // NO ANSWER IS NOT A LICENCE TO GUESS. An ancestry the walk cannot read out ends the render
    // here, one guard earlier than everything below it.
    reportTranscriptIdentity(sessionID: "conv-1", cwd: projectCwd.path,
                             claudeCode: claudeCodeThatRanUs(from: { 90001 }, process: ancestry([])),
                             marker: supervisor, dir: bare)
    check("a render that cannot tell which Claude Code ran it publishes nothing",
          !FileManager.default.fileExists(atPath: bare.path))
    // AND NEITHER IS A CHAIN WITH NOBODY'S CHILD ON IT. The walk answers - it is simply not a
    // process this supervisor is running, so the addressing refuses exactly as it does for a marker
    // inherited from another session.
    let stranger = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-identity-stranger-\(UUID().uuidString)")
    markSupervisorLive(pid: supervisor, dir: stranger)
    writeSupervisorCwd(projectCwd.path, pid: supervisor, dir: stranger)
    writeSupervisorChild(claudeCodePID, pid: supervisor, dir: stranger)
    let strangerChain = ancestry([(90001, 90003, "sh"), (90003, 1, "2.1.226")])
    reportTranscriptIdentity(sessionID: "conv-1", cwd: projectCwd.path,
                             claudeCode: claudeCodeThatRanUs(from: { 90001 }, process: strangerChain),
                             marker: supervisor, dir: stranger)
    check("a render whose ancestry holds no supervisor's child publishes nothing",
          readTranscriptIdentity(pid: supervisor, dir: stranger) == nil)
    try? FileManager.default.removeItem(at: stranger)

    // THE MARKER IS NOT ENOUGH BY ITSELF, which is the whole reason the addressing is shared with
    // the prompt hooks. A `claude` launched from inside another supervised session inherits that
    // session's marker, so a render there would publish onto a conversation it has nothing to do
    // with. Here the marked supervisor is running a DIFFERENT child and is watching a different
    // conversation: both witnesses disagree, so nothing is written.
    let nested = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-identity-nested-\(UUID().uuidString)")
    markSupervisorLive(pid: supervisor, dir: nested)
    writeSupervisorCwd(projectCwd.path, pid: supervisor, dir: nested)
    // A child pid that is alive but is NOT this process, and whose parent is not the supervisor:
    // launchd will do, and it says "this supervisor is running somebody else".
    try! "1".write(to: supervisorChildFile(pid: supervisor, dir: nested), atomically: true,
                   encoding: .utf8)
    writeSessionContext(SupervisedSession(accountID: "A", contextTokens: 1, updatedAt: Date(),
                                          sessionPin: nil, axes: SessionAxes(),
                                          transcript: "somebody-elses-conversation"),
                        pid: supervisor, dir: nested)
    reportTranscriptIdentity(sessionID: "conv-1", cwd: projectCwd.path, claudeCode: claudeCode,
                             marker: supervisor, dir: nested)
    check("an inherited marker does not let a render publish onto another session",
          readTranscriptIdentity(pid: supervisor, dir: nested) == nil)
    try? FileManager.default.removeItem(at: nested)
    try? FileManager.default.removeItem(at: bare)
    try? FileManager.default.removeItem(at: writeDir)
    try? FileManager.default.removeItem(at: projectCwd)

    // MARK: - 35c. What the supervisor does with it

    /// The scene every defect in this family started from: two fresh sessions in one project
    /// directory, ours quiet and the sibling mid-turn, so the mtime heuristic that `bindFile` falls
    /// back to picks the WRONG file. Nothing is resumed, so nothing else can correct it.
    func twoSessions(_ label: String) -> ForkFixture {
        let fixture = ForkFixture(label)
        fixture.write("ours.jsonl", [fixture.marker(own: "ours", launched: "ours")],
                      born: 10, wrote: 100)
        fixture.write("sibling.jsonl", [fixture.marker(own: "sibling", launched: "sibling")],
                      born: 20, wrote: 200)
        return fixture
    }

    let stateDir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-identity-read-\(UUID().uuidString)")
    let child = synthetic(4242)

    /// A watcher for that scene, with whatever report the session has published so far.
    func supervised(_ fixture: ForkFixture, key: String, report: TranscriptIdentity?)
        -> TranscriptWatcher {
        if let report { writeTranscriptIdentity(report, pid: key, dir: stateDir) }
        var watcher = TranscriptWatcher(projectDir: fixture.dir, since: fixture.launchedAt)
        watcher.auditLog = testAuditLog
        adoptReportedTranscript(watcher: &watcher, sessionKey: key, child: child, dir: stateDir)
        return watcher
    }

    // THE POINT OF THE WHOLE FEATURE: the heuristic would take the sibling, and it never gets to.
    let reported = twoSessions("reported")
    var bound = supervised(reported, key: "5001",
                           report: TranscriptIdentity(id: "ours", claudeCode: child))
    check("a reported conversation is bound without the heuristic ever choosing",
          bound.file?.lastPathComponent == "ours.jsonl")
    check("…and the id a relaunch would resume is ours, not the newest file in the directory",
          bound.resumeID == "ours")
    check("…so the binding is a fact rather than a guess, from the first tick",
          bound.boundByEvidence)
    // The join key follows, which is what takes the fifth layer's fuel away: latched from a guessed
    // binding it would name the stranger, and the stranger's own stamped turns would then read as
    // this session's forks.
    check("…and the join key is resolved from it too", bound.launchKey(boundTo: "ours") == "ours")
    bound.locateFile(forceForkCheck: true)
    check("…so the scan does not walk it over to the sibling", bound.file?.lastPathComponent == "ours.jsonl")

    // THE SHORT WINDOW: before the first render there is no report, and the behaviour has to be
    // exactly what it is today, heuristic and all. This is the case the feature deliberately does
    // not cover, so it is asserted rather than assumed.
    let unreported = twoSessions("unreported")
    var guessing = supervised(unreported, key: "5002", report: nil)
    guessing.locateFile()
    check("with nothing reported yet the heuristic still picks the newest file",
          guessing.file?.lastPathComponent == "sibling.jsonl")
    check("…and that binding is still, correctly, a guess", !guessing.boundByEvidence)

    // A report naming a conversation with no transcript here binds nothing: there would be nothing
    // to tail, and a relaunch would resume an id with nothing behind it.
    let missing = twoSessions("missing-file")
    var missingWatcher = supervised(missing, key: "5003",
                                    report: TranscriptIdentity(id: "ghost", claudeCode: child))
    check("a report naming a file that is not here binds nothing", missingWatcher.file == nil)
    missingWatcher.locateFile()
    check("…and the session falls back to exactly what it does today",
          missingWatcher.file?.lastPathComponent == "sibling.jsonl")

    // A report from a Claude Code this supervisor is no longer running is stale by construction: it
    // survives a relaunch that started a FRESH conversation, and binding it would tail a transcript
    // nobody is writing.
    let stale = twoSessions("stale-child")
    let staleWatcher = supervised(stale, key: "5004",
                                  report: TranscriptIdentity(id: "ours",
                                                             claudeCode: synthetic(child.pid + 1)))
    check("a report from a child this supervisor has replaced is ignored", staleWatcher.file == nil)

    // A `/clear` is the case the hold was built for, and the report answers it outright: the new
    // transcript has no turn in it yet, so nothing IN the file can prove whose it is.
    let cleared = twoSessions("cleared")
    var clearedWatcher = supervised(cleared, key: "5005",
                                    report: TranscriptIdentity(id: "ours", claudeCode: child))
    cleared.write("after-clear.jsonl", cleared.clearedLines(own: "after-clear"),
                  born: 300, wrote: 400)
    check("the session is on its conversation before the clear",
          clearedWatcher.file?.lastPathComponent == "ours.jsonl")
    writeTranscriptIdentity(TranscriptIdentity(id: "after-clear", claudeCode: child),
                            pid: "5005", dir: stateDir)
    adoptReportedTranscript(watcher: &clearedWatcher, sessionKey: "5005", child: child,
                            dir: stateDir)
    check("the next render moves it onto the cleared conversation",
          clearedWatcher.file?.lastPathComponent == "after-clear.jsonl"
              && clearedWatcher.resumeID == "after-clear")
    check("…with nothing held open about it any more", !clearedWatcher.hasUnresolvedFork)
    check("…so a relaunch resumes what the user is actually looking at",
          relaunchArgs(["--model", "fable"], sessionID: clearedWatcher.resumeID, sameAccount: true)
              == ["--resume", "after-clear", "--model", "fable"])

    // MARK: - 35d. A report and a request in the same tick

    // The supervisor takes the report FIRST, so by the time a request is read the origin is a fact -
    // and the request is judged against it exactly as the previous rounds decided (only forward,
    // interlock guard intact). A `/tally-account` typed before a `/clear` therefore moves the
    // account without dragging the conversation back to where it was typed.
    let both = twoSessions("report-and-request")
    both.write("after-clear.jsonl", both.clearedLines(own: "after-clear"), born: 300, wrote: 400)
    var bothWatcher = supervised(both, key: "5006",
                                 report: TranscriptIdentity(id: "after-clear",
                                                            claudeCode: child))
    check("the report binds the conversation the user is in now",
          bothWatcher.file?.lastPathComponent == "after-clear.jsonl")
    check("a request naming the conversation it was typed in does not drag the watcher back",
          !adoptRequestedTranscript("ours", watcher: &bothWatcher, sessionKey: "5006"))
    check("…and the request is still about a session that is where the report put it",
          bothWatcher.file?.lastPathComponent == "after-clear.jsonl")
    // The other order of the same pair: a request naming what the report already bound is a no-op
    // rather than a second move.
    check("a request naming the reported conversation moves nothing",
          !adoptRequestedTranscript("after-clear", watcher: &bothWatcher, sessionKey: "5006"))

    // MARK: - 35d2. A child on the bare conversation picker has nothing to guess from (jettoai/tally#30)

    // THE FAILING SAMPLE'S SHAPE: `--resume` with the menu still open, a sibling window writing in
    // the same project directory. Nobody has chosen, so the newest file is the sibling's - and the
    // heuristic used to hand it to the handoff, which resumed it.
    func pickerWatcher(_ fixture: ForkFixture, key: String? = nil, report: TranscriptIdentity? = nil)
        -> TranscriptWatcher {
        if let report, let key { writeTranscriptIdentity(report, pid: key, dir: stateDir) }
        var watcher = TranscriptWatcher(projectDir: fixture.dir, since: fixture.launchedAt)
        watcher.auditLog = testAuditLog
        watcher.bareResumePicker = true
        if let key { adoptReportedTranscript(watcher: &watcher, sessionKey: key, child: child, dir: stateDir) }
        return watcher
    }
    let menuScene = twoSessions("picker-menu")
    var control = TranscriptWatcher(projectDir: menuScene.dir, since: menuScene.launchedAt)
    control.auditLog = testAuditLog
    control.locateFile()
    check("CONTROL: the same directory with no picker flag still binds the newest file",
          control.file?.lastPathComponent == "sibling.jsonl")
    var menu = pickerWatcher(menuScene)
    menu.locateFile()
    check("a picker nobody has chosen from keys nothing: the sibling's file is observed, never a key",
          menu.resumeID == nil && menu.sessionID(for: "pin") == nil && !menu.hasOwnTranscript
              && menu.transcriptSessionID == "sibling")
    _ = menu.isQuiet(manualMoveIdleSeconds, moving: true)
    menu.locateFile(forceForkCheck: true)
    check("…through the quiet gate and the forced locate a handoff runs",
          menu.resumeID == nil && menu.sessionID(for: "pin") == nil && !menu.hasUnresolvedFork)
    check("…and the relaunch it ends in reopens the picker, with no id and no stray word",
          relaunchArgs(["--resume", "--model", "sonnet"], sessionID: menu.sessionID(for: "pin"),
                       sameAccount: false) == ["--resume", "--model", "sonnet"])
    check("…and keys no pin by a conversation nobody verified",
          menu.pinConversation(requested: "sibling") == nil
              && control.pinConversation(requested: "other") == nil)

    // The child's own report is the evidence a picker WAS chosen from, including an old conversation
    // nothing in the directory would have picked.
    let chosenScene = twoSessions("picker-chosen")
    chosenScene.write("older.jsonl", ["{}"], born: -3600, wrote: -3000)
    let chosen = pickerWatcher(chosenScene, key: "5100", report: TranscriptIdentity(id: "older", claudeCode: child))
    check("a status line report binds the conversation that was picked, older than the launch",
          chosen.file?.lastPathComponent == "older.jsonl" && chosen.boundByEvidence)
    check("…which a handoff then resumes by id",
          relaunchArgs(["--resume", "--model", "sonnet"], sessionID: chosen.transcriptSessionID,
                       sameAccount: false) == ["--resume", "older", "--model", "sonnet"]
              && chosen.pinConversation(requested: nil) == "older")
    let staleScene = twoSessions("picker-stale")
    let stalePicker = pickerWatcher(staleScene, key: "5101",
                                    report: TranscriptIdentity(id: "ours", claudeCode: synthetic(child.pid + 1)))
    check("a report from a child this supervisor replaced does not bind a picker either",
          stalePicker.file == nil)

    // A request that NAMES a file can bind a picker, through the refusals every request answers to.
    var named = pickerWatcher(twoSessions("picker-request"))
    check("a request carrying nothing, or naming a file that is not there, binds nothing",
          !adoptRequestedTranscript(nil, watcher: &named, sessionKey: "5102", dir: stateDir)
              && !adoptRequestedTranscript("ghost", watcher: &named, sessionKey: "5102", dir: stateDir)
              && named.sessionID(for: "pin") == nil)
    let namedScene = twoSessions("picker-request-old")
    namedScene.write("older.jsonl", ["{}"], born: -3600, wrote: -3000)
    var namedOld = pickerWatcher(namedScene)
    check("…nor does one naming a conversation older than this child (the status line adopts those)",
          !adoptRequestedTranscript("older", watcher: &namedOld, sessionKey: "5103", dir: stateDir)
              && namedOld.sessionID(for: "pin") == nil && namedOld.file?.lastPathComponent != "older.jsonl")
    var namedOurs = pickerWatcher(namedScene)
    check("a file born after the child launched, in this directory, is adopted",
          adoptRequestedTranscript("ours", watcher: &namedOurs, sessionKey: "5104", dir: stateDir)
              && namedOurs.file?.lastPathComponent == "ours.jsonl" && namedOurs.resumeID == "ours")

    // The last look the execution point takes: a conversation chosen between the plan and the kill
    // stands the move down, and an unchanged picker goes ahead.
    let lookScene = twoSessions("picker-last-look")
    lookScene.write("older.jsonl", ["{}"], born: -3600, wrote: -3000)
    let move = RelaunchPlan(target: switchAccount("picker-target"), reason: "switch", countsFuse: false)
    var undecided = pickerWatcher(lookScene)
    var looked = 0
    check("a picker still open at the last look is replaced",
          relaunchIsHappening(plan: move, watcher: &undecided) { _ in looked += 1 } && looked == 1
              && undecided.sessionID(for: "pin") == nil)
    var decided = pickerWatcher(lookScene)
    writeTranscriptIdentity(TranscriptIdentity(id: "older", claudeCode: child), pid: "5105", dir: stateDir)
    check("one chosen from since the plan stands the move down, bound to that conversation",
          !relaunchIsHappening(plan: move, watcher: &decided) {
              _ = adoptReportedTranscript(watcher: &$0, sessionKey: "5105", child: child, dir: stateDir)
          } && decided.file?.lastPathComponent == "older.jsonl")
    var ordinary = TranscriptWatcher(projectDir: lookScene.dir, since: lookScene.launchedAt)
    ordinary.auditLog = testAuditLog
    var asked = 0
    check("a launch that is not on the picker never takes the look",
          relaunchIsHappening(plan: move, watcher: &ordinary) { _ in asked += 1 } && asked == 0)

    // MARK: - 35d3. A guess by file time is a place to look, never a key (jettoai/tally#30, package 1)

    // A LAUNCH THAT IS NOT ON THE PICKER BINDS A SIBLING FOR A WHILE: with no file of its own yet, the
    // newest file in the directory is the sibling's OLDER conversation, written to a second ago, and
    // the mtime guess takes it. The watcher may LOOK at it (`transcriptSessionID`), and nothing may be
    // written under it: no pin, no directory pointer, no published address, no shared copy, no resume.
    // What does count is the status line, a verified request, or an id the launch was told: never a
    // file time, birth included.
    let sibScene = ForkFixture("guess-old-sibling")
    sibScene.write("sibling.jsonl", [sibScene.marker(own: "sibling", launched: "sibling")], born: -3600, wrote: 200)
    var sibWatcher = TranscriptWatcher(projectDir: sibScene.dir, since: sibScene.launchedAt)
    sibWatcher.auditLog = testAuditLog
    sibWatcher.locateFile()
    check("a non-picker launch that guessed a sibling's older conversation still reads it as the file it tails",
          sibWatcher.transcriptSessionID == "sibling" && !sibWatcher.boundByEvidence)
    check("…but names no conversation to write under",
          sibWatcher.sessionID(for: "pin") == nil)
    // The raw request is no fallback: a name nobody verified (adoptRequestedTranscript) is no key, so the
    // old assertion that `pinConversation(requested: "other")` returned the unadopted name endorsed
    // keying a pin by a guess (Astra ruling on 1af8f35: zero pin).
    check("…so no pin is keyed: not by the guess, and not by a name the request carried but nobody verified",
          sibWatcher.pinConversation(requested: nil) == nil
              && sibWatcher.pinConversation(requested: "other") == nil)
    check("…and the handoff it ends in resumes nothing of the sibling's",
          relaunchArgs(["--model", "sonnet"], sessionID: sibWatcher.sessionID(for: "pin"), sameAccount: false)
              == ["--model", "sonnet"])
    // THE CHILD'S OWN NEW FILE is NOT a key either, however it was born. With the sibling writing in the
    // same directory, a file born after the launch can be the sibling's: here both are, and the
    // sibling's is the newer, so the mtime guess lands on it. No file time (modified, created, or a
    // tolerance around either) may stand in for the child's own report or a verified request.
    let ownScene = twoSessions("guess-own")
    var guessedOwn = TranscriptWatcher(projectDir: ownScene.dir, since: ownScene.launchedAt)
    guessedOwn.auditLog = testAuditLog
    guessedOwn.locateFile()
    check("both files born after the launch, the sibling's newer: the guess is the sibling's, and no key",
          guessedOwn.file?.lastPathComponent == "sibling.jsonl" && guessedOwn.sessionID(for: "pin") == nil
              && guessedOwn.sessionID(for: "carry") == nil && guessedOwn.sessionID(for: "publish") == nil
              && guessedOwn.sessionID(for: "send") == nil && guessedOwn.sessionID(for: "joinkey") == nil
              && !guessedOwn.hasOwnTranscript)
    check("…even when the foreign filter excludes the sibling, the file left (born after the launch) is still no key",
          { var filtered = TranscriptWatcher(projectDir: ownScene.dir, since: ownScene.launchedAt,
                                             isForeign: { $0 == "sibling" })
            filtered.auditLog = testAuditLog
            filtered.locateFile()
            return filtered.file?.lastPathComponent == "ours.jsonl" && filtered.sessionID(for: "pin") == nil
                && !filtered.hasOwnTranscript
                && filtered.pinConversation(requested: "ours") == nil }())
    // A GUESS THAT PREDATES THE LAUNCH is a candidate until the child reports it.
    let oldScene = ForkFixture("guess-old-own")
    oldScene.write("ours.jsonl", [oldScene.marker(own: "ours", launched: "ours")], born: -3600, wrote: 100)
    var guessedOld = TranscriptWatcher(projectDir: oldScene.dir, since: oldScene.launchedAt)
    guessedOld.auditLog = testAuditLog
    guessedOld.locateFile()
    check("a guessed file older than the launch is a candidate until the child reports it",
          guessedOld.file?.lastPathComponent == "ours.jsonl" && guessedOld.sessionID(for: "pin") == nil)
    writeTranscriptIdentity(TranscriptIdentity(id: "ours", claudeCode: child), pid: "5110", dir: stateDir)
    adoptReportedTranscript(watcher: &guessedOld, sessionKey: "5110", child: child, dir: stateDir)
    check("…and the child's own report of that file makes it one",
          guessedOld.sessionID(for: "pin") == "ours" && guessedOld.pinConversation(requested: nil) == "ours")

    // A LATE REPORT FROM A CHILD THIS SUPERVISOR HAS REPLACED vouches for nothing: the file stays a
    // candidate, whichever way the stale report arrives.
    let lateScene = ForkFixture("guess-late")
    lateScene.write("ours.jsonl", [lateScene.marker(own: "ours", launched: "ours")], born: -3600, wrote: 100)
    var lateWatcher = TranscriptWatcher(projectDir: lateScene.dir, since: lateScene.launchedAt)
    lateWatcher.auditLog = testAuditLog
    lateWatcher.locateFile()
    clearTranscriptIdentity(pid: "5111", dir: stateDir)                        // the spawn
    writeTranscriptIdentity(TranscriptIdentity(id: "ours", claudeCode: synthetic(child.pid + 1)),
                            pid: "5111", dir: stateDir)                        // the ended child's late write
    check("a stale child's report neither binds nor vouches",
          !adoptReportedTranscript(watcher: &lateWatcher, sessionKey: "5111", child: child, dir: stateDir)
              && lateWatcher.vouchedAt == nil && lateWatcher.sessionID(for: "pin") == nil)

    // TWO `/clear`S IN A ROW: each one moves the conversation to a file the fork scan proves, and the
    // key follows the live file both times - the id a relaunch resumes is the second one's.
    let twoClears = ForkFixture("two-clears")
    twoClears.write("parent.jsonl", ["{}"], born: -3600, wrote: -30)
    twoClears.write("first.jsonl", [twoClears.marker(own: "first", launched: "parent")], born: 30, wrote: 100)
    twoClears.write("second.jsonl", [twoClears.marker(own: "second", launched: "parent")], born: 120, wrote: 200)
    var clearedTwice = twoClears.watcher(pinnedTo: "parent")
    clearedTwice.locateFile()
    check("after two clears the key is the live file's, and the next relaunch resumes it",
          clearedTwice.sessionID(for: "pin") == "second"
              && relaunchArgs(["--resume", "parent"], sessionID: clearedTwice.sessionID(for: "pin"),
                              sameAccount: false) == ["--resume", "second"])


    // MARK: - 35e. A new child does not inherit the last one's report

    // WHAT THE VOIDING ACTUALLY PROMISES, stated as the state it leaves rather than as a defect it
    // prevents: after a spawn there is no report on file. The fixture hands the reader a stamp it
    // would otherwise ACCEPT, so what is asserted here is the voiding and not the comparison next
    // door.
    let recycled = twoSessions("recycled-pid")
    writeTranscriptIdentity(TranscriptIdentity(id: "ours", claudeCode: child), pid: "5007",
                            dir: stateDir)
    check("the previous child's report is on file",
          readTranscriptIdentity(pid: "5007", dir: stateDir) != nil)
    clearTranscriptIdentity(pid: "5007", dir: stateDir)     // what every spawn does
    check("the spawn leaves no report behind it",
          readTranscriptIdentity(pid: "5007", dir: stateDir) == nil)
    var recycledWatcher = TranscriptWatcher(projectDir: recycled.dir, since: recycled.launchedAt)
    recycledWatcher.auditLog = testAuditLog
    check("…so there is nothing for the new child to adopt",
          !adoptReportedTranscript(watcher: &recycledWatcher, sessionKey: "5007", child: child,
                                   dir: stateDir))
    check("…so a new child starts on nothing rather than on the conversation it replaced",
          recycledWatcher.file == nil)
    // Idempotent: a first launch has no report to void, and the removal is best-effort.
    clearTranscriptIdentity(pid: "5007", dir: stateDir)
    check("voiding a report that is not there is not an error",
          readTranscriptIdentity(pid: "5007", dir: stateDir) == nil)
    writeTranscriptIdentity(TranscriptIdentity(id: "ours", claudeCode: child), pid: "5008",
                            dir: stateDir)
    clearTranscriptIdentity(pid: "5007", dir: stateDir)
    check("…and one session's spawn does not void another session's report",
          readTranscriptIdentity(pid: "5008", dir: stateDir)?.id == "ours")

    // THE WINDOW THE VOIDING CANNOT CLOSE, which the previous round's commit message claimed it did
    // (codex review of 4b4454a): an unlink cannot beat a rename already in flight, so the ended
    // child's report comes back and a reused pid makes it read as the successor's own. Written AFTER
    // the void here, which is a REPRODUCTION of the losing race rather than a hypothetical.
    let ghost = twoSessions("late-write")
    clearTranscriptIdentity(pid: "5009", dir: stateDir)                      // the spawn
    let replaced = ProcessStamp(pid: child.pid, startedAt: child.startedAt)  // the ended child
    let successor = ProcessStamp(pid: child.pid, startedAt: child.startedAt + 1)
    check("the successor took the ended child's pid back", replaced.pid == successor.pid)
    writeTranscriptIdentity(TranscriptIdentity(id: "ours", claudeCode: replaced), pid: "5009",
                            dir: stateDir)                                   // the late rename
    var ghostWatcher = TranscriptWatcher(projectDir: ghost.dir, since: ghost.launchedAt)
    ghostWatcher.auditLog = testAuditLog
    check("a report that landed after the spawn is refused even on a reused pid",
          !adoptReportedTranscript(watcher: &ghostWatcher, sessionKey: "5009", child: successor,
                                   dir: stateDir))
    check("…so the ended conversation does not become the new child's",
          ghostWatcher.file == nil)
    // And the same report IS taken by the child that actually wrote it, or the refusal above would
    // be a refusal of everything rather than of the wrong process.
    var ownWatcher = TranscriptWatcher(projectDir: ghost.dir, since: ghost.launchedAt)
    ownWatcher.auditLog = testAuditLog
    check("…while the child that wrote it is still bound by it",
          adoptReportedTranscript(watcher: &ownWatcher, sessionKey: "5009", child: replaced,
                                  dir: stateDir)
              && ownWatcher.file?.lastPathComponent == "ours.jsonl")
    try? FileManager.default.removeItem(at: stateDir)

    runReportedPathChecks(child: child)

    // MARK: - 35f. Both ends are actually wired

    // The two calls that make this a channel rather than a library. Asserted from the sources they
    // live in, because nothing else in this suite can see them: the status line is a `Never`-
    // returning entry point and the supervisor's loop needs a live child to run.
    let statusline = (try? String(contentsOfFile: "TallyCLI/Statusline.swift", encoding: .utf8)) ?? ""
    check("the statusline source is readable from the suite", !statusline.isEmpty)
    // BOTH CHANNELS, THROUGH THE ONE COMPOSITION the suite can call with injected inputs
    // (`publishConversationIdentity`, UnmanagedLaunch.swift): the status line hands it what Claude
    // Code reported and nothing else, so the rule about which channel runs is asserted there rather
    // than read off this entry point.
    check("the status line publishes what Claude Code told it",
          statusline.contains("publishConversationIdentity(sessionID: sessionJSON?[\"session_id\"]")
              && statusline.contains("cwd: sessionJSON?[\"cwd\"] as? String,")
              && statusline.contains("transcriptPath: sessionJSON?[\"transcript_path\"] as? String,")
              && statusline.contains("modelID: (sessionJSON?[\"model\"] as? [String: Any])?[\"id\"] as? String)"))
    let loop = supervisorAllFiles()
    check("the supervisor source is readable from the identity checks", !loop.isEmpty)
    // The tick asks `arbitrateIdentity` (Rust's arbiter, or the status line's own adoption without a channel).
    let identitySource = supervisorFile("SupervisorIdentity")
    if let adopt = loop.range(of: "arbitrateIdentity(&watcher)"),
       let capScan = loop.range(of: "observeCapHit("),
       identitySource.contains("_ = adoptReportedTranscript(watcher: &watcher, sessionKey: supervisorPID, child: processStamp(childPID))") {
        // BEFORE the first gate that reads the watcher: by the time anything asks, it is on the right file.
        check("the supervisor takes the report before anything reads the watcher",
              adopt.lowerBound < capScan.lowerBound)
    } else {
        check("both the adoption and the cap scan were found in the loop", false)
    }
    // A PID WOULD COMPILE HERE, and it is what shipped: the reader has to be handed a process.
    check("the supervisor identifies its child by process, not by pid",
          loop.contains("child: processStamp(childPID)") && identitySource.contains("child: processStamp(childPID)"))
    // A bare flag read would make `--resume --model x` pin a conversation called `--model`.
    check("the supervisor pins only a conversation the launch actually named",
          loop.contains("let resumeID = resumedConversationID(launchArgs)"))
    // jettoai/tally#30: the flag that keeps the directory guess away is set per child, from the args
    // THAT child was launched with, and a handoff hands the picker on rather than dropping it.
    check("every child's watcher knows whether it is on the bare picker",
          loop.contains("watcher.bareResumePicker = provider.id == \"claude\" && opensResumePicker(launchArgs)"))
    check("the move's relaunch drops the picker only for an empty window",
          loop.contains("fresh: fresh)\n        handoff = true"))
    check("and the last look at the picker reads the child's own report",
          loop.contains("relaunchIsHappening(plan: plan, watcher: &watcher) { [self] in")
              && loop.contains("arbitrateIdentity(&$0)\n        }"))
    // The model file is voided in the same breath, for the same reason: it names the old child.
    if let void = loop.range(of: "clearStatuslineModel(pid: supervisorPID)"),
       let spawn = loop.range(of: "spawnChild(") {
        check("a child is spawned only after the last one's model report is voided",
              void.lowerBound < spawn.lowerBound)
    } else {
        check("both the model voiding and the spawn were found in the loop", false)
    }
    if let void = loop.range(of: "clearTranscriptIdentity(pid: supervisorPID)"),
       let spawn = loop.range(of: "spawnChild(") {
        // THE ORDER IS THE GUARD. Voided after the spawn, the pid the file names could already have
        // been handed to the child that spawn just started, and the removal would be undoing a
        // report that has become true.
        check("a child is spawned only after the last one's report is voided",
              void.lowerBound < spawn.lowerBound)
    } else {
        check("both the voiding and the spawn were found in the loop", false)
    }
}

// MARK: - 35g. A conversation filed outside the launch project folder

/// A bare `--resume` can pick a conversation filed under another project folder, and only the path
/// in the report says which (#26). The layout is the one a machine with several accounts has: the
/// account's `projects` folder is a LINK to a shared tree.
private func runReportedPathChecks(child: ProcessStamp) {
    let files = FileManager.default
    let top = files.temporaryDirectory
        .appendingPathComponent("tally-identity-path-\(UUID().uuidString)")
    defer { try? files.removeItem(at: top) }
    let shared = top.appendingPathComponent("shared-projects")
    let outside = top.appendingPathComponent("outside/slug")
    let home = top.appendingPathComponent("home")
    let linked = home.appendingPathComponent("projects")
    let launch = linked.appendingPathComponent("launch")
    let stateDir = top.appendingPathComponent("state")
    for dir in [shared.appendingPathComponent("launch"), shared.appendingPathComponent("other"),
                outside, home] {
        try! files.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    try! files.createSymbolicLink(at: linked, withDestinationURL: shared)

    /// Writes `<folder>/<name>` and answers its path.
    func put(_ folder: URL, _ name: String) -> String {
        try! files.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try! "{}\n".write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    var key = 6000
    var lastMoved = false
    /// The file a watcher on the launch folder ends up bound to after one report.
    func bound(_ id: String, path: String?, from: ProcessStamp? = nil,
               watcher: inout TranscriptWatcher) -> String? {
        key += 1
        writeTranscriptIdentity(TranscriptIdentity(id: id, claudeCode: from ?? child, path: path),
                                pid: String(key), dir: stateDir)
        lastMoved = adoptReportedTranscript(watcher: &watcher, sessionKey: String(key),
                                            child: child, dir: stateDir)
        return watcher.file?.path
    }
    let log = top.appendingPathComponent("audit.log")
    func fresh() -> TranscriptWatcher {
        var watcher = TranscriptWatcher(projectDir: launch, since: Date())
        watcher.auditLog = log
        return watcher
    }
    func refused(_ id: String, _ path: String?, from: ProcessStamp? = nil) -> Bool {
        var watcher = fresh()
        return bound(id, path: path, from: from, watcher: &watcher) == nil
    }

    _ = put(shared.appendingPathComponent("other"), "away.jsonl")
    let throughLink = linked.appendingPathComponent("other/away.jsonl").path
    var linkedWatcher = fresh()
    check("a reported path in another project folder is bound, under a linked projects root",
          bound("away", path: throughLink, watcher: &linkedWatcher) == throughLink
              && linkedWatcher.resumeID == "away" && linkedWatcher.boundByEvidence)
    check("…and the rebind is written down",
          ((try? String(contentsOf: log, encoding: .utf8)) ?? "")
              .contains("session=away rebind=reported-path folder=other\n"))
    let resolved = shared.appendingPathComponent("other/away.jsonl").path
    var resolvedWatcher = fresh()
    check("…and the same file spelled through the link's target is bound too",
          bound("away", path: resolved, watcher: &resolvedWatcher) == resolved)
    check("the same path from another child is refused",
          refused("away", throughLink,
                  from: ProcessStamp(pid: child.pid, startedAt: child.startedAt + 1)))
    check("a path outside the projects root is refused",
          refused("stray", put(outside, "stray.jsonl")))
    check("a subagent transcript, two folders deeper, is refused",
          refused("deep", put(shared.appendingPathComponent("other/x/subagents"), "deep.jsonl")))
    check("a file directly in the projects root is refused",
          refused("flat", put(shared, "flat.jsonl")))
    check("a path named for another conversation is refused",
          refused("mismatch", put(shared.appendingPathComponent("other"), "someone.jsonl")))
    _ = put(outside, "escaped.jsonl")
    let escape = shared.appendingPathComponent("other/escaped.jsonl")
    try! files.createSymbolicLink(at: escape, withDestinationURL:
        outside.appendingPathComponent("escaped.jsonl"))
    check("a link inside the root that leaves it is refused", refused("escaped", escape.path))
    try! files.createDirectory(at: shared.appendingPathComponent("other/folder.jsonl"),
                               withIntermediateDirectories: true)
    check("a folder wearing the transcript's name is refused",
          refused("folder", shared.appendingPathComponent("other/folder.jsonl").path))

    // TWO FILES WITH ONE ID: the child's report says which one it is writing, and the launch
    // folder's copy does not get a vote just for being local.
    let own = put(shared.appendingPathComponent("launch"), "twice.jsonl")
    _ = put(shared.appendingPathComponent("other"), "twice.jsonl")
    var ownWatcher = fresh()
    check("two files with one id: the reported path wins over the launch folder's copy",
          bound("twice", path: linked.appendingPathComponent("other/twice.jsonl").path,
                watcher: &ownWatcher) == linked.appendingPathComponent("other/twice.jsonl").path
              && files.fileExists(atPath: own))
    // Bound to the stale local copy first (a three-line report), then told where the child writes.
    _ = put(shared.appendingPathComponent("launch"), "dup.jsonl")
    _ = put(shared.appendingPathComponent("other"), "dup.jsonl")
    var dupWatcher = fresh()
    check("a three-line report binds the launch folder's copy of a duplicated id",
          bound("dup", path: nil, watcher: &dupWatcher)
              == launch.appendingPathComponent("dup.jsonl").path)
    dupWatcher.vouchedAt = nil
    let dupOther = linked.appendingPathComponent("other/dup.jsonl").path
    check("bound to the launch folder's stale copy, a report naming the other copy moves the watcher",
          bound("dup", path: dupOther, watcher: &dupWatcher) == dupOther && lastMoved)
    check("…and the launch folder's copy is not vouched for while the child writes the other one",
          dupWatcher.vouchedAt != nil
              && ((try? String(contentsOf: log, encoding: .utf8)) ?? "")
                  .contains("session=dup rebind=reported-path folder=other\n"))
    // The same local file reached through another account's link is still the launch folder's own.
    let home2 = top.appendingPathComponent("home2")
    try! files.createDirectory(at: home2, withIntermediateDirectories: true)
    try! files.createSymbolicLink(at: home2.appendingPathComponent("projects"),
                                  withDestinationURL: shared)
    _ = put(shared.appendingPathComponent("launch"), "samefile.jsonl")
    var sameWatcher = fresh()
    check("the same local file spelled through another home binds as the launch folder's own",
          bound("samefile",
                path: home2.appendingPathComponent("projects/launch/samefile.jsonl").path,
                watcher: &sameWatcher) == launch.appendingPathComponent("samefile.jsonl").path
              && !((try? String(contentsOf: log, encoding: .utf8)) ?? "")
                  .contains("session=samefile rebind"))

    // A three-line report, as an older status line writes it.
    var older = fresh()
    check("a three-line report still binds a file in the launch folder",
          bound("twice", path: nil, watcher: &older)
              == launch.appendingPathComponent("twice.jsonl").path)
    _ = put(shared.appendingPathComponent("other"), "cleared.jsonl")
    check("a three-line report finds nothing elsewhere while nothing is bound there",
          refused("cleared", nil))
    check("…and a three-line report naming a file beside the bound conversation still finds it",
          bound("cleared", path: nil, watcher: &linkedWatcher)
              == linked.appendingPathComponent("other/cleared.jsonl").path)
}
