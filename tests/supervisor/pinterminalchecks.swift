import Foundation

// B-6067 round 2: `relaunchChildArgs` is the ONE place a restart's args are decided, so its
// invariants are asserted over the whole input space instead of along the paths a review named.
// Matrix T1: pin form x model argv x effort argv x follow axes x plan form x baseline x moved
// declaration. Then three source locks that keep the restart points from growing a second route.

func runPinTerminalChecks() {
    let target = switchAccount("A")
    let resume = ["--resume", "6d14659e-0000-0000-0000-000000000000"]
    let policy = LaunchPolicy(mode: "auto", model: "sonnet", effort: "medium")
    let both = SessionModelPin(model: "opus", effort: "xhigh", modelSource: .explicit,
                               effortSource: .explicit, modelSetAt: 300, effortSetAt: 300)
    let pins: [(String, SessionModelPin?)] = [
        ("none", nil), ("model", SessionModelPin(model: "opus", modelSource: .explicit, modelSetAt: 300)),
        ("effort", SessionModelPin(effort: "xhigh", effortSource: .explicit, effortSetAt: 300)),
        ("both", both)]
    let follows: [(String, FollowAxes)] = [("both", .both), ("model", FollowAxes(model: true, effort: false)),
                                           ("effort", FollowAxes(model: false, effort: true)), ("none", .none)]
    let plans: [(String, (Snapshot.Account) -> RelaunchPlan)] = [
        ("bare", { RelaunchPlan(target: $0, reason: "reload", countsFuse: false) }),
        ("pair", { RelaunchPlan(target: $0, reason: "fallback", countsFuse: false, model: "fable", effort: "high") }),
        ("clears", { var plan = RelaunchPlan(target: $0, reason: "model", countsFuse: false)
                     plan.clearsAxes = true; return plan }),
        ("extra", { var plan = RelaunchPlan(target: $0, reason: "reload", countsFuse: false)
                    plan.extraArgs = ["--append-system-prompt", "x"]; return plan })]
    var cells = 0
    for (pinName, pin) in pins {
        for (planName, makePlan) in plans {
            var failures: [String] = []
            var groupCells = 0
            for modelVariant in 0 ..< 3 {
                for effortVariant in 0 ..< 3 {
                    for (followName, follow) in follows {
                        for seeded in [true, false] {
                            for moved in [false, true] {
                                groupCells += 1
                                // equal to what the pin (or else the default) holds, different, absent
                                let modelValue = [pin?.model ?? policy.model, "haiku", nil][modelVariant]
                                let effortValue = [pin?.effort ?? policy.effort, "low", nil][effortVariant]
                                let args = resume + (modelValue.map { ["--model", $0] } ?? [])
                                    + (effortValue.map { ["--effort", $0] } ?? [])
                                func freshState() -> FollowState {
                                    var state = FollowState(launchArgs: args)
                                    if !seeded { state.adopt(model: "zzz", effort: "zzz") }
                                    return state
                                }
                                func freshGap() -> ModelGapLedger {
                                    var gap = ModelGapLedger()
                                    if moved { gap.noteAttributed(.declarationMoved(source: .project)) }
                                    return gap
                                }
                                var plan = makePlan(target)
                                var state = freshState()
                                var gap = freshGap()
                                let out = relaunchChildArgs(args, plan: &plan, pin: pin, state: &state, gap: &gap,
                                                            follow: follow, policy: policy)
                                var want: [String] = []
                                switch planName {
                                case "pair": if heldPair(out) != "fable/high" { want.append("plan pair") }
                                case "clears": if heldPair(out) != "-/-" { want.append("clears") }
                                default:
                                    // `extra` with no pin strips a typed axis (planLaunchArgs's guard passes on
                                    // the extra args alone); no production plan is built that way, and the
                                    // regression guard below pins today's behaviour, so typed axes cover `bare` only.
                                    if let pinned = pin?.model { if flagValue(out, "--model") != pinned { want.append("pin model") } }
                                    else if planName == "bare", !follow.model, flagValue(out, "--model") != modelValue { want.append("typed model") }
                                    if let pinned = pin?.effort { if flagValue(out, "--effort") != pinned { want.append("pin effort") } }
                                    else if planName == "bare", !follow.effort, flagValue(out, "--effort") != effortValue { want.append("typed effort") }
                                }
                                if planName == "extra", !out.contains("--append-system-prompt") { want.append("extra lost") }
                                if pin == nil {
                                    // Regression guard: with no pin the old pipeline and the new one agree word for word.
                                    var referencePlan = makePlan(target)
                                    var referenceState = freshState()
                                    var referenceGap = freshGap()
                                    foldFollowIntoRelaunch(&referencePlan, state: &referenceState, gap: &referenceGap,
                                                           following: follow, policy: policy, launchArgs: args, pin: nil)
                                    if planLaunchArgs(args, plan: referencePlan, sessionPin: SessionModelPin()) != out {
                                        want.append("differs from the pre-pin pipeline")
                                    }
                                }
                                if !want.isEmpty {
                                    failures.append("model=\(modelValue ?? "-") effort=\(effortValue ?? "-") follow=\(followName) seeded=\(seeded) moved=\(moved) -> \(heldPair(out)): \(want.joined(separator: ","))")
                                }
                            }
                        }
                    }
                }
            }
            cells += groupCells
            check("T1 pin=\(pinName) plan=\(planName): all \(groupCells) cells hold", failures.isEmpty)
            for line in failures.prefix(3) { print("  \(line)") }
        }
    }
    check("T1: expected 2304 cells, ran \(cells)", cells == 2304)

    // The tick (SessionDirectives.swift hands `applyFollowAdoption` the args as the pin holds them): the
    // child already runs the pin's model and the following effort is already at the default, so the
    // follow has nothing to adopt. Judged against the raw argv it would see sonnet against opus and
    // fold a restart that changes nothing.
    do {
        let args = resume + ["--model", "sonnet", "--effort", "medium"]
        let pin = SessionModelPin(model: "opus", modelSource: .explicit, modelSetAt: 300)
        var state = FollowState(launchArgs: args)
        state.adopt(model: "sonnet", effort: "high")
        var gap = ModelGapLedger()
        var plan: RelaunchPlan? = RelaunchPlan(target: target, reason: "cap", countsFuse: true)
        var watcher = watcherAfterScanning([])
        for _ in 0 ..< 2 {
            applyFollowAdoption(plan: &plan, state: &state, gap: &gap, following: followBeyondPin(.both, pin),
                                policy: policy, account: target, providerID: "claude", steering: true,
                                launchArgs: argsHoldingPin(args, pin), quarantine: [:], watcher: &watcher,
                                keyboardIdle: { _ in false }, pin: pin,
                                snapshot: { (Snapshot(version: 2, generatedAt: Date(), accounts: [target]), nil) })
        }
        check("tick: a follow whose pair the child already runs (pin held) folds no restart into a plan",
              plan?.followFolded == false && state.followedEffort == "medium")
        let directives = (try? String(contentsOfFile: "TallyCLI/SessionDirectives.swift", encoding: .utf8)) ?? ""
        check("lock: the tick hands the follow the args as the pin holds them",
              directives.contains("launchArgs: argsHoldingPin(launchArgs, model.pin)"))
    }

    // Source locks (text-level, comments filtered; the matrix above is the behavioural half). They
    // cannot see a second argv built in another variable and handed to the spawn.
    func code(_ file: String) -> [String] {
        ((try? String(contentsOfFile: file, encoding: .utf8)) ?? "").split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
    }
    let cliFiles = ((try? FileManager.default.contentsOfDirectory(atPath: "TallyCLI")) ?? [])
        .filter { $0.hasSuffix(".swift") }.map { "TallyCLI/" + $0 }
    check("lock: the TallyCLI sources were found", cliFiles.count > 50)
    func productionCalls(_ name: String) -> Int {
        cliFiles.flatMap(code).filter { $0.contains(name + "(") && !$0.contains("func " + name) }.count
    }
    check("lock 1: planLaunchArgs( has exactly one production call (relaunchChildArgs)",
          productionCalls("planLaunchArgs") == 1)
    check("lock 2: foldFollowIntoRelaunch( has exactly one production call (relaunchChildArgs)",
          productionCalls("foldFollowIntoRelaunch") == 1)
    let assignment = try! NSRegularExpression(pattern: #"(?:^|[\s{])launchArgs = (\w+)\("#)
    let supervisorCode = supervisorSourceNames.flatMap { code("TallyCLI/\($0).swift") }
    let assigned = supervisorCode.compactMap { line -> String? in
        assignment.firstMatch(in: line, range: NSRange(line.startIndex..., in: line))
            .flatMap { Range($0.range(at: 1), in: line) }.map { String(line[$0]) }
    }
    check("lock 3: the supervisor files assign launchArgs only from the four known builders",
          Set(assigned) == ["removingOption", "withoutPositionals", "relaunchArgs", "effectiveRelaunchArgs"]
              && assigned.count == 4
              && supervisorCode.filter { $0.contains("(launchArgs, sessionModel, followState) = ") }.count == 1)
}
