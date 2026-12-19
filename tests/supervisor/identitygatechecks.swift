import Foundation

// c11 in the supervisor: without a trusted conversation nothing ends the child. The answer comes from
// Rust (`terminalHostResumeDecision`, terminal-host identity.rs); these checks pin how the supervisor
// feeds it and where it sits. Expected answers come from the ruling's four outcomes, not from the code:
// carry (a witness vouched, the file reads), picker (nobody used the menu), fresh (the operation asked
// for an empty window), wait (everything else).

func runIdentityGateChecks() {
    let account = Snapshot.Account(
        id: "A", provider: "claude", label: "A", launchHome: "/tmp/A", sessionRemaining: 90,
        weeklyRemaining: 90, modelRemaining: 90, sessionResetsAt: nil, weeklyResetsAt: nil,
        modelResetsAt: nil, modelWindowName: nil, resetCreditsAvailable: nil, isStale: false, error: nil)
    let other = Snapshot.Account(
        id: "B", provider: "claude", label: "B", launchHome: "/tmp/B", sessionRemaining: 90,
        weeklyRemaining: 90, modelRemaining: 90, sessionResetsAt: nil, weeklyResetsAt: nil,
        modelResetsAt: nil, modelWindowName: nil, resetCreditsAvailable: nil, isStale: false, error: nil)
    let stateDir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-identity-gate-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: stateDir) }

    func answer(_ plan: RelaunchPlan, _ watcher: TranscriptWatcher, args: [String] = ["--new"],
                typed: Bool = false) -> String {
        resumeDecision(plan: plan, watcher: watcher, from: account, launchArgs: args, typedSinceLaunch: typed)
    }
    let move = RelaunchPlan(target: other, reason: "switch", countsFuse: false)

    // A window alone in its folder whose file was found by its mtime: a guess, no witness.
    let guessed = ForkFixture("gate-guessed")
    guessed.write("own.jsonl", [guessed.plainTurn(own: "own", at: 20)], born: 20, wrote: 100)
    var guess = TranscriptWatcher(projectDir: guessed.dir, since: guessed.launchedAt)
    guess.locateFile()
    check("a guessed file is observed but vouches for nothing: the move waits",
          guess.file?.lastPathComponent == "own.jsonl" && answer(move, guess) == "wait")
    check("…whatever else the launch said: a window asking to continue is held too",
          answer(move, guess, args: ["--continue"]) == "wait")
    check("…a plan that merely reloads on the same account waits the same",
          answer(RelaunchPlan(target: account, reason: "reload", countsFuse: false), guess) == "wait")
    check("…and so does a cap, which no fork hold exempted from identity before",
          answer(RelaunchPlan(target: other, reason: "cap", countsFuse: true), guess) == "wait")

    // THE EVIDENCE THAT LETS IT GO: a request typed in this window naming the file it is watching.
    var request = guess
    check("a verified request naming the observed file is accepted in an ordinary window too",
          adoptRequestedTranscript("own", watcher: &request, sessionKey: "9801", dir: stateDir)
              && request.sessionID(for: "carry") == "own")
    check("…and with it the move carries", answer(move, request) == "carry")

    // The file must also be readable: a witness naming a file that is not there is not enough.
    var missing = request
    if let file = missing.file { try? FileManager.default.removeItem(at: file) }
    check("a vouched id whose file cannot be read does not carry",
          missing.sessionID(for: "carry") == "own" && answer(move, missing) == "wait")

    // The same account with flags that bring the conversation back: nothing of ours has to name it.
    check("a same-account relaunch of a --continue window keeps its conversation by flag",
          resumeDecision(plan: RelaunchPlan(target: account, reason: "reload", countsFuse: false),
                         watcher: guess, from: account, launchArgs: ["--continue"],
                         typedSinceLaunch: false) == "carry")

    // The explicit empty window.
    check("an operation that asks for an empty window may open one, and only that operation",
          answer(RelaunchPlan(target: other, reason: clearBoundaryReason, countsFuse: true, fresh: true), guess) == "fresh"
              && answer(move, guess) == "wait")

    // The bare menu: reopened only while nobody has used it.
    var menu = TranscriptWatcher(projectDir: guessed.dir, since: guessed.launchedAt)
    menu.bareResumePicker = true
    check("a bare --resume menu nobody has used is reopened, not carried and not waited on",
          answer(move, menu, args: ["--resume"], typed: false) == "picker")
    check("…but once somebody used it the choice is unknowable: wait",
          answer(move, menu, args: ["--resume"], typed: true) == "wait")

    // WHERE IT SITS: asked at the execution point, before the child is touched and before any record,
    // pin or request is consumed.
    let loop = supervisorAllFiles()
    let asked = loop.range(of: "let answer = resumeDecision(plan: planned")
    let ended = loop.range(of: "performHandoff(to: plan.target")
    check("the supervisor asks the decision before any hand-over runs",
          asked != nil && ended != nil && asked!.lowerBound < ended!.lowerBound)
    check("a wait restores the planning state and returns the tick without consuming anything",
          loop.contains("if answer == \"wait\" {")
              && loop.contains("identityWaitLogged = held")
              && !loop.contains("never confirmed"))
    let handoff = supervisorAllFiles()
    check("no 'opens fresh' warning remains: a window without an id is held, never emptied",
          !handoff.contains("opens fresh") && !handoff.contains("never confirmed by"))

    check("a clear asks the movers with a located session: it carries nothing, only a print run stays",
          loop.contains("// a clear carries nothing: only a print run is unmovable")
              && loop.contains("sessionLocated: true),"))

    // A request Rust voided is removed only while its slot still holds the request Rust judged (C1 of the
    // switch-account closing review): one written since has another epoch and is judged on the next look.
    check("a voided request goes while its slot holds the epoch Rust named", voidedRequestStands(100, onFile: 100))
    check("…and stays when a newer request took the slot", !voidedRequestStands(100, onFile: 101))
    check("…nothing voided or nothing on file removes nothing, and a stamp that is no epoch never matches",
          !voidedRequestStands(nil, onFile: 100) && !voidedRequestStands(100, onFile: nil) && !voidedRequestStands(0, onFile: -1))
    // C2: an empty window in place of this one takes the requests asked in it, asked past every other gate and
    // right before the hand-over, for that plan only.
    let leaving = loop.range(of: "if plan.fresh { identityLeaving() }")
    check("a plan that opens an empty window voids what was asked in this one, just before the hand-over",
          leaving != nil && ended != nil && leaving!.lowerBound < ended!.lowerBound
              && asked != nil && asked!.lowerBound < leaving!.lowerBound)

    // The unresolved-hold exemption of a cap stays about forks and never about identity.
    let standDown = (try? String(contentsOfFile: "TallyCLI/StandDown.swift", encoding: .utf8)) ?? ""
    check("the cap exemption of the fork hold is a different question from the identity decision",
          standDown.contains("func resumeDecision(") && standDown.contains("terminalHostResumeDecision("))
}
