import Foundation

// A window opened on the bare `--resume` picker whose status line NEVER reports (the integration is
// optional, or a project overrides statusLine): jettoai/tally#30 review, finding 1. The window must
// still be OBSERVED (quiet gate, cap detection) while no file chosen by mtime becomes a key (pin,
// shared copy, resume): the identity table of the switch design lets only the status line, a verified
// request, the launch's own id or the fork marker name a conversation.
//
// The failing sample is the reviewer's probe: the chosen conversation was created an hour ago,
// written a second ago, and holds a cap event; no report arrives.

func runPickerObserveChecks() {
    func stamp(_ pid: pid_t) -> ProcessStamp { ProcessStamp(pid: pid, startedAt: Int64(pid) * 1_000) }
    let stateDir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-picker-observe-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: stateDir) }
    let child = stamp(4343)

    func scene(_ label: String, chosenWrote: TimeInterval) -> ForkFixture {
        let fixture = ForkFixture(label)
        fixture.write("chosen.jsonl", [fixture.plainTurn(own: "chosen", at: 30), fixture.capLine(40)],
                      born: -3600, wrote: chosenWrote)
        return fixture
    }
    func picker(_ fixture: ForkFixture) -> TranscriptWatcher {
        var watcher = TranscriptWatcher(projectDir: fixture.dir, since: fixture.launchedAt)
        watcher.auditLog = testAuditLog
        watcher.bareResumePicker = true
        return watcher
    }

    // MARK: - 1. Observed without a report

    let quiet = scene("observe-quiet", chosenWrote: 100)
    var watching = picker(quiet)
    // WAS `sawCapHit()` == true here, and that was the defect (P2-1): the cap in a file nobody vouched
    // for is that file's writer's wall, so the window is OBSERVED on it and the wall is left unread
    // until a witness comes (capidentitychecks.swift holds the rest of that rule).
    check("a picker window with no report is observed on the conversation written since it launched",
          !watching.sawCapHit() && watching.capWithheld && watching.file?.lastPathComponent == "chosen.jsonl")
    check("…and its quiet gate reads that file, so a finished window may be moved",
          watching.isQuiet(5, moving: true))
    check("…but the observation names no key: nothing is pinned, shared, published or resumed from it",
          watching.sessionID(for: "pin") == nil && !watching.boundByEvidence && watching.resumeID == nil
              && watching.pinConversation(requested: nil) == nil)
    check("…so the move that follows reopens the picker rather than resuming a guess",
          relaunchArgs(["--resume", "--model", "sonnet"], sessionID: watching.sessionID(for: "pin"),
                       sameAccount: false) == ["--resume", "--model", "sonnet"])

    // THE TURN IN PROGRESS: the child wrote a second ago, so the gate says busy and nothing is killed.
    let busy = scene("observe-busy", chosenWrote: 599)
    var midTurn = picker(busy)
    check("a window whose conversation is being written is busy, not quiet",
          !midTurn.isQuiet(5, moving: true) && midTurn.file?.lastPathComponent == "chosen.jsonl")

    // A SIBLING WROTE FIRST: the first look takes the newest file, and the person's choice, written
    // later, replaces it - as a guess, still not a key.
    let both = ForkFixture("observe-resguess")
    both.write("sibling.jsonl", [both.plainTurn(own: "sibling", at: 20)], born: 20, wrote: 200)
    var resguessed = picker(both)
    resguessed.locateFile()
    check("the first look can land on the sibling's file", resguessed.file?.lastPathComponent == "sibling.jsonl")
    both.write("chosen.jsonl", [both.plainTurn(own: "chosen", at: 300)], born: -3600, wrote: 400)
    resguessed.locateFile()
    check("…and is replaced by the conversation chosen and written after it, still without a key",
          resguessed.file?.lastPathComponent == "chosen.jsonl" && resguessed.resumeID == nil
              && resguessed.sessionID(for: "pin") == nil)

    // MARK: - 2. What turns the observation into a key

    // A VERIFIED REQUEST naming the observed file: the prompt was typed in this window and nobody else
    // claims the file, so the guess is confirmed and becomes the key.
    check("a request naming the observed conversation confirms it",
          adoptRequestedTranscript("chosen", watcher: &watching, sessionKey: "5301", dir: stateDir)
              && watching.boundByEvidence && watching.sessionID(for: "pin") == "chosen"
              && watching.pinConversation(requested: nil) == "chosen")
    check("…and the move that follows resumes that conversation by id",
          relaunchArgs(["--resume", "--model", "sonnet"], sessionID: watching.sessionID(for: "pin"),
                       sameAccount: false) == ["--resume", "chosen", "--model", "sonnet"])
    // The same request is refused when another live supervisor says it watches the file.
    let claimed = scene("observe-claimed", chosenWrote: 100)
    var claimedWatcher = picker(claimed)
    claimedWatcher.locateFile()
    let rival = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tally-picker-rival-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: rival, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rival) }
    // A presence entry for a pid that really is alive (this process) that publishes the file.
    let neighbour = String(getpid())
    try! "".write(to: rival.appendingPathComponent(neighbour), atomically: true, encoding: .utf8)
    writeSessionContext(SupervisedSession(accountID: "A", contextTokens: 1, updatedAt: Date(),
                                          sessionPin: nil, axes: SessionAxes(), transcript: "chosen"),
                        pid: neighbour, dir: rival)
    check("a request for a file another live supervisor watches confirms nothing",
          !adoptRequestedTranscript("chosen", watcher: &claimedWatcher, sessionKey: "5302", dir: rival)
              && claimedWatcher.sessionID(for: "pin") == nil)

    // A request for a conversation the picker chose that is NOT yet the observed file: its birth is
    // old (a person picked it), what counts is that it was written since the child launched.
    let notYet = scene("observe-request-first", chosenWrote: 100)
    var requestFirst = picker(notYet)
    check("a request naming a chosen conversation older than the child is adopted once it was written since",
          adoptRequestedTranscript("chosen", watcher: &requestFirst, sessionKey: "5303", dir: stateDir)
              && requestFirst.file?.lastPathComponent == "chosen.jsonl" && requestFirst.sessionID(for: "pin") == "chosen")
    let untouched = ForkFixture("observe-request-old")
    untouched.write("older.jsonl", ["{}"], born: -3600, wrote: -3000)
    var staleRequest = picker(untouched)
    check("…and one named for a conversation nothing has written since the launch is still refused",
          !adoptRequestedTranscript("older", watcher: &staleRequest, sessionKey: "5304", dir: stateDir)
              && staleRequest.sessionID(for: "pin") == nil)

    // THE STATUS LINE, as before: the report of the observed file is the evidence.
    let reported = scene("observe-reported", chosenWrote: 100)
    var reportedWatcher = picker(reported)
    reportedWatcher.locateFile()
    writeTranscriptIdentity(TranscriptIdentity(id: "chosen", claudeCode: child), pid: "5305", dir: stateDir)
    adoptReportedTranscript(watcher: &reportedWatcher, sessionKey: "5305", child: child, dir: stateDir)
    check("the child's report of the observed file makes it a key",
          reportedWatcher.sessionID(for: "pin") == "chosen")

    // MARK: - 3. Flags that decide what a launch may do are read by Rust, in one place
    // (`start_mode.rs`): a `-c` past a bare `--` is the prompt, a `-p` that is another option's value
    // is not print, and fork, print and continue read the same everywhere they are asked.
    let uuid = "5b1b1b1b-0000-4000-8000-0000000000aa"
    check("a `-c` after a bare `--` is the prompt, not a continue",
          !launchResumesConversation(["--", "-c"]) && launchResumesConversation(["-c"])
              && launchResumesConversation(["--resume", uuid]))
    check("a fork names its parent and resumes nothing in place",
          forkParentID(["--fork-session", "--resume", uuid]) == uuid
              && !launchResumesConversation(["--fork-session", "--resume", uuid])
              && forkParentID(["--", "--fork-session", "--resume", uuid]) == nil)
    check("`--name -p` names a session `-p`: it is not print, so the launch is supervised",
          shouldSupervise(args: ["--name", "-p"], stdoutIsTTY: true, environment: [:])
              && !shouldSupervise(args: ["-p", "hi"], stdoutIsTTY: true, environment: [:]))
}
