import Foundation

// B-6067 (review of 89347ca4): an axis held by the session's PIN keeps the pin's value, not the one
// in the args, and a late-confirmed `/model` never moves a pin's time backwards. Native `/model`
// changes the pin and leaves the args alone, so every fixture here has the pin value ABSENT from
// the args while the other axis keeps following a moved default (1a/1b of relaunchfoldchecks put
// the pin value in the args first, which is the one shape that could not show this).

func heldPair(_ args: [String]) -> String {
    "\(flagValue(args, "--model") ?? "-")/\(flagValue(args, "--effort") ?? "-")"
}

/// `effort` nil is a picker that printed no depth (the line carries no "with X effort").
func heldModelCommand(at offset: TimeInterval, effort: String?) -> [String] {
    let tail = effort.map { #" and saved as your default for new sessions with \u001b[1m\#($0)\u001b[22m effort"# } ?? ""
    return [#"{"type":"user","isSidechain":false,"timestamp":"\#(stamp(offset))","message":{"role":"user","content":"<command-name>/model</command-name>\n<command-message>model</command-message>"}}"#,
     #"{"type":"user","isSidechain":false,"timestamp":"\#(stamp(offset))","message":{"role":"user","content":"<local-command-stdout>Set model to \u001b[1mOpus 5 (1M context)\u001b[22m\#(tail)</local-command-stdout>"}}"#]
}

func heldAnswer(asked: TimeInterval, served: TimeInterval, id: String) -> [String] {
    [userLine(asked, uuid: "u-\(id)", text: "carry on then"),
     #"{"parentUuid":"u-\#(id)","type":"assistant","isSidechain":false,"uuid":"a-\#(id)","timestamp":"\#(stamp(served))","message":{"model":"claude-opus-4-8"}}"#,
     userLine(served + 20, uuid: "u-closer-\(id)", text: "and then?")]
}

func runPinHeldValueChecks() {
    let dir = testScratchRoot.appendingPathComponent("tally-b6067-held-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let target = switchAccount("A")
    let resume = ["--resume", "6d14659e-0000-0000-0000-000000000000"]
    let snapshot: () -> (Snapshot?, String?) = {
        (Snapshot(version: 2, generatedAt: Date(), accounts: [target]), nil)
    }

    // (name, args the child launched with, effort the `/model` picker printed, primary, moved default,
    //  pair every restart path must run: the pin's axis, the default's other axis)
    let cases: [(String, [String], String, String, LaunchPolicy, String)] = [
        ("model pin, effort follows", resume + ["--model", "sonnet", "--effort", "high"], "high", "sonnet",
         LaunchPolicy(mode: "auto", model: "sonnet", effort: "medium"), "claude-opus-4-8/medium"),
        ("effort pin, model follows", resume + ["--model", "opus", "--effort", "high"], "xhigh", "opus",
         LaunchPolicy(mode: "auto", model: "haiku", effort: "high"), "haiku/xhigh"),
    ]
    for (index, c) in cases.enumerated() {
        let (name, args, cmdEffort, primary, policy, expected) = c
        var state = SessionModelState(sessionKey: "6067\(index)", servedEpoch: 0, dir: dir)
        var follow = FollowState(launchArgs: args)
        let watcher = watcherAfterScanning(heldModelCommand(at: 30, effort: cmdEffort)
            + heldAnswer(asked: 50, served: 60, id: "h\(index)"))
        let adopted = adoptNativeModelChoice(state: &state, follow: &follow, watcher: watcher,
                                             primaryModel: primary, launchArgs: args, log: testAuditLog)
        let pin = state.pin
        let following = followBeyondPin(.both, pin)
        let pinned = [pin.model, pin.effort].compactMap { $0 }.count == 1 ? pin : nil
        check("\(name): the /model is adopted as a pin on exactly one axis, the other follows",
              adopted && pinned != nil && following.any && !(following.model && following.effort))
        // The shape that matters: the pinned value is not in the args.
        let heldInArgs = pin.model.map { flagValue(args, "--model") == $0 } ?? (pin.effort.map { flagValue(args, "--effort") == $0 } ?? false)
        check("\(name): the pin value is absent from the args", !heldInArgs)

        // A plain restart (reload, switch, cap handoff): the fold plus the pin top-up.
        var restartState = follow
        var restartGap = ModelGapLedger()
        var restartPlan = RelaunchPlan(target: target, reason: "reload", countsFuse: false)
        foldFollowIntoRelaunch(&restartPlan, state: &restartState, gap: &restartGap, following: following,
                               policy: policy, launchArgs: args, pin: pin)
        check("\(name): a plain restart runs \(expected)",
              heldPair(planLaunchArgs(args, plan: restartPlan, sessionPin: pin)) == expected)

        // The poll tick standing alone, then its plan at the execution point.
        var tickState = follow
        var tickGap = ModelGapLedger()
        let tickDir = dir.appendingPathComponent("tick-\(index)")
        try! FileManager.default.createDirectory(at: tickDir, withIntermediateDirectories: true)
        let tickFile = tickDir.appendingPathComponent("session.jsonl")
        try! "{}".write(to: tickFile, atomically: true, encoding: .utf8)
        try! FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-9999)],
                                               ofItemAtPath: tickFile.path)
        var tickWatcher = TranscriptWatcher(projectDir: tickDir, file: tickFile,
                                            since: Date().addingTimeInterval(-20000))
        var tickPlan: RelaunchPlan?
        for _ in 0 ..< 2 {
            applyFollowAdoption(plan: &tickPlan, state: &tickState, gap: &tickGap, following: following,
                                policy: policy, account: target, providerID: "claude", steering: true,
                                launchArgs: args, quarantine: [:], watcher: &tickWatcher,
                                keyboardIdle: { _ in true }, pin: pin, snapshot: snapshot)
            tickState.pendingSince = tickState.pendingSince.map { _ in
                Date().addingTimeInterval(-followDebounce - 1)
            }
        }
        check("\(name): the tick's own follow restart runs \(expected)",
              tickPlan.map { heldPair(planLaunchArgs(args, plan: $0, sessionPin: pin)) } == expected)

        // A cap handoff planned this tick, the follow folded into it.
        var capState = follow
        var capGap = ModelGapLedger()
        var capPlan: RelaunchPlan? = RelaunchPlan(target: target, reason: "cap", countsFuse: true)
        for _ in 0 ..< 2 {
            applyFollowAdoption(plan: &capPlan, state: &capState, gap: &capGap, following: following,
                                policy: policy, account: target, providerID: "claude", steering: true,
                                launchArgs: args, quarantine: [:], watcher: &tickWatcher,
                                keyboardIdle: { _ in false }, pin: pin, snapshot: snapshot)
        }
        check("\(name): a cap handoff with the follow folded in runs \(expected)",
              capPlan.map { heldPair(planLaunchArgs(args, plan: $0, sessionPin: pin)) } == expected)

        // Self-update: the exec args, then the new image's first child.
        var execState = follow
        var execGap = ModelGapLedger()
        var execPlan = RelaunchPlan(target: target, reason: "self-update", countsFuse: false)
        foldFollowIntoRelaunch(&execPlan, state: &execState, gap: &execGap, following: following,
                               policy: policy, launchArgs: args, pin: pin)
        let execArgs = planLaunchArgs(args, plan: execPlan, sessionPin: pin)
        let parsed = parseResuperviseArgs(Array(selfUpdateArgv(
            binary: "/t", id: "a", label: "A", home: "/h", follow: .both, sessionModel: pin,
            args: execArgs).dropFirst(2)))
        let second = resumedLaunch(args: parsed.childArgs, carriedPin: parsed.sessionModel, follow: .both,
                                   launched: [], policy: policy, projectWrittenAt: nil, target: target)
        check("\(name): the self-update exec and its first child run \(expected), the pin kept",
              heldPair(execArgs) == expected && heldPair(second.args) == expected
                  && second.pin?.model == pin.model && second.pin?.effort == pin.effort)
    }

    // Both axes pinned, none in the args: neither follows, both take the pin.
    do {
        let args = resume + ["--model", "sonnet", "--effort", "high"]
        let both = SessionModelPin(model: "opus", effort: "xhigh", modelSource: .explicit,
                                   effortSource: .explicit, modelSetAt: 300, effortSetAt: 300)
        var state = FollowState(launchArgs: args)
        var gap = ModelGapLedger()
        var plan = RelaunchPlan(target: target, reason: "reload", countsFuse: false)
        foldFollowIntoRelaunch(&plan, state: &state, gap: &gap, following: followBeyondPin(.both, both),
                               policy: LaunchPolicy(mode: "auto", model: "haiku", effort: "low"),
                               launchArgs: args, pin: both)
        check("both axes pinned: a restart runs the pin, the default moves nothing",
              heldPair(planLaunchArgs(args, plan: plan, sessionPin: both)) == "opus/xhigh")
    }

    // No pin: both axes still follow the default.
    do {
        let args = resume + ["--model", "sonnet", "--effort", "high"]
        var state = FollowState(launchArgs: args)
        var gap = ModelGapLedger()
        var plan = RelaunchPlan(target: target, reason: "reload", countsFuse: false)
        foldFollowIntoRelaunch(&plan, state: &state, gap: &gap, following: followBeyondPin(.both, nil),
                               policy: LaunchPolicy(mode: "auto", model: "haiku", effort: "low"),
                               launchArgs: args, pin: nil)
        check("no pin: a restart runs the new default on both axes",
              heldPair(planLaunchArgs(args, plan: plan, sessionPin: SessionModelPin())) == "haiku/low")
    }

    // Critical 2: `tally model opus high` stamped t=40; the `/model` typed at t=30 is confirmed later.
    func stampAt(_ offset: Double) -> Double { launch.addingTimeInterval(offset).timeIntervalSince1970 }
    for (label, requestAt) in [("request at t=40, later than the /model", 40.0),
                               ("request at t=20, earlier than the /model", 20.0)] {
        let args = ["--model", "opus", "--effort", "high"]
        var state = SessionModelState(sessionKey: "6067t\(Int(requestAt))", servedEpoch: 0, dir: dir)
        state.pin = ModelRequest(epoch: Int(stampAt(requestAt) * 1000), model: "opus", effort: "high").pin
        var follow = FollowState(launchArgs: args)
        let late = watcherAfterScanning(heldModelCommand(at: 30, effort: "high")
            + heldAnswer(asked: 45, served: 50, id: "t\(Int(requestAt))"))
        _ = adoptNativeModelChoice(state: &state, follow: &follow, watcher: late, primaryModel: "opus",
                                   launchArgs: args, log: testAuditLog)
        let newest = max(stampAt(30), stampAt(requestAt))
        check("\(label): the confirmation leaves the later of the two times on both axes",
              state.pin.modelSetAt == newest && state.pin.effortSetAt == newest)
        let resumed = resumedLaunch(args: args, carriedPin: state.pin, follow: .both, launched: [],
                                    policy: LaunchPolicy(mode: "auto", model: "sonnet", effort: "medium"),
                                    projectWrittenAt: stampAt(35), target: target)
        // A project entry at t=35 releases a pin older than it and keeps a newer one.
        check("\(label): a project entry at t=35 \(requestAt > 35 ? "keeps" : "releases") the pin",
              (resumed.pin != nil) == (requestAt > 35))
    }

    // The value-changing branch stamps forward only too: a pin at t=40 on the model, a late `/model`
    // that moves it to another model keeps 40 as the pin's time.
    do {
        let args = ["--model", "sonnet", "--effort", "high"]
        var state = SessionModelState(sessionKey: "6067tv", servedEpoch: 0, dir: dir)
        state.pin = SessionModelPin(model: "haiku", effort: nil, modelSource: .explicit,
                                    modelSetAt: stampAt(40))
        var follow = FollowState(launchArgs: args)
        let late = watcherAfterScanning(heldModelCommand(at: 30, effort: "high")
            + heldAnswer(asked: 45, served: 50, id: "tv"))
        _ = adoptNativeModelChoice(state: &state, follow: &follow, watcher: late, primaryModel: "sonnet",
                                   launchArgs: args, log: testAuditLog)
        check("a late /model that changes the value does not rewind the pin's time, nor replace its value",
              state.pin.modelSetAt == stampAt(40) && state.pin.model == "haiku")
    }
    try? FileManager.default.removeItem(at: dir)
}
