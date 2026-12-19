import Foundation

// B-1091: a relaunch that names no pair of its own (a self-update, a switch, a cap handoff, a
// reload) runs the effective model/effort as of NOW, not the pair the previous child carried.
//
// The failing sample: ~/.claude declares `claude-opus-5-5 / medium` over an app default of
// `opus / high`. The PM session was launched while the profile still said high, so its child args
// carry `--effort high`, and every later restart copied them forward untouched, because the project
// profile had also switched the follow off (`--no-follow`).

func runRelaunchFoldChecks() {
    // No profile was written again in these cases: the ledger the fold reads is empty.
    var noGap = ModelGapLedger()
    let sample = ["--resume", "6d14659e-0000-0000-0000-000000000000",
                  "--dangerously-skip-permissions", "--model", "claude-opus-5-5",
                  "--fallback-model", "opus", "--effort", "high"]
    let mediumProject = ProjectPolicy(model: "claude-opus-5-5", effort: "medium")
    let policy = effectivePolicy(LaunchPolicy(mode: "auto", model: "opus", effort: "high"),
                                 project: mediumProject)
    let target = Snapshot.Account(
        id: "claude:.claude3", provider: "claude", label: "albert", launchHome: "/h",
        sessionRemaining: nil, weeklyRemaining: nil, modelRemaining: nil, sessionResetsAt: nil,
        weeklyResetsAt: nil, modelResetsAt: nil, modelWindowName: nil,
        resetCreditsAvailable: nil, isStale: false, error: nil)
    func count(_ args: [String], _ flag: String, _ value: String) -> Int {
        zip(args, args.dropFirst()).filter { $0 == flag && $1 == value }.count
    }

    // T1. Every reason that names no pair lands the effective one, in one restart.
    for reason in ["self-update", "reload", "switch", "cap"] {
        var state = FollowState(launchArgs: sample)
        var plan = RelaunchPlan(target: target, reason: reason, countsFuse: false)
        let folded = foldFollowIntoRelaunch(&plan, state: &state, gap: &noGap, following: true, policy: policy,
                                            launchArgs: sample)
        let next = planLaunchArgs(sample, plan: plan)
        check("a \(reason) relaunch folds the effective pair in", folded)
        check("…so the child runs --effort medium and no longer high",
              count(next, "--effort", "medium") == 1 && !next.contains("high"))
        check("…with one --model, and the resume and fallback kept",
              count(next, "--model", "claude-opus-5-5") == 1
                  && next.filter { $0 == "--model" }.count == 1
                  && count(next, "--resume", "6d14659e-0000-0000-0000-000000000000") == 1
                  && count(next, "--fallback-model", "opus") == 1)
        check("…and the baseline moves with it, so the next tick plans nothing",
              state.followedEffort == "medium" && state.followedModel == "claude-opus-5-5")
    }

    // T2. A hand-typed --effort high is not following: nothing changes.
    var handState = FollowState(launchArgs: sample)
    var handPlan = RelaunchPlan(target: target, reason: "self-update", countsFuse: false)
    check("a session that is not following is not folded",
          !foldFollowIntoRelaunch(&handPlan, state: &handState, gap: &noGap, following: false, policy: policy,
                                  launchArgs: sample))
    check("…and keeps its hand-typed --effort high", planLaunchArgs(sample, plan: handPlan) == sample)

    // T3. A plan that names a pair of its own, or releases one, is more specific.
    var ownState = FollowState(launchArgs: sample)
    var ownPlan = RelaunchPlan(target: target, reason: "fallback", countsFuse: false,
                               model: "sonnet")
    check("a plan naming its own model is left alone",
          !foldFollowIntoRelaunch(&ownPlan, state: &ownState, gap: &noGap, following: true, policy: policy,
                                  launchArgs: sample)
              && ownPlan.model == "sonnet" && ownPlan.effort == nil)
    var releaseState = FollowState(launchArgs: sample)
    var releasePlan = RelaunchPlan(target: target, reason: "model", countsFuse: false)
    releasePlan.clearsAxes = true
    check("a release is left alone",
          !foldFollowIntoRelaunch(&releasePlan, state: &releaseState, gap: &noGap, following: true,
                                  policy: policy, launchArgs: sample)
              && releasePlan.model == nil && releasePlan.effort == nil)

    // T4. The fallback rewrote the args without moving the baseline on purpose: a relaunch while it
    //     is in effect must not quietly undo it.
    let fallbackArgs = ["--resume", "x", "--model", "sonnet", "--effort", "medium"]
    var fallbackState = FollowState(launchArgs: sample)
    fallbackState.adopt(model: "claude-opus-5-5", effort: "medium")
    var fallbackPlan = RelaunchPlan(target: target, reason: "cap", countsFuse: false)
    check("a fallback in effect is not folded back",
          !foldFollowIntoRelaunch(&fallbackPlan, state: &fallbackState, gap: &noGap, following: true,
                                  policy: policy, launchArgs: fallbackArgs)
              && planLaunchArgs(fallbackArgs, plan: fallbackPlan) == fallbackArgs)

    // T5. An alias already served by the full id: no restart change, but the baseline is re-pointed.
    let aliasArgs = ["--model", "claude-opus-4-8", "--effort", "high"]
    var aliasState = FollowState(launchArgs: aliasArgs)
    var aliasPlan = RelaunchPlan(target: target, reason: "switch", countsFuse: false)
    check("an alias the args already serve is not folded",
          !foldFollowIntoRelaunch(&aliasPlan, state: &aliasState, gap: &noGap, following: true,
                                  policy: LaunchPolicy(model: "opus", effort: "high"),
                                  launchArgs: aliasArgs)
              && aliasPlan.model == nil)
    check("…but the baseline adopts it", aliasState.followedModel == "opus")

    // T6. The first child of a self-update image re-derives the pair before it spawns.
    var resumedState = FollowState(launchArgs: sample)
    let resumed = resumedLaunchArgs(sample, state: &resumedState, following: true,
                                    policy: policy, target: target, pin: nil)
    check("a self-update image's first child runs --effort medium",
          count(resumed, "--effort", "medium") == 1 && !resumed.contains("high"))
    var resumedHandState = FollowState(launchArgs: sample)
    check("…unless the session is not following",
          resumedLaunchArgs(sample, state: &resumedHandState, following: false, policy: policy,
                            target: target, pin: nil) == sample)

    // T7. The exec contract marks a hand opt-out, so the new build never mistakes it for a project's.
    let handArgv = selfUpdateArgv(binary: "/t", id: "a", label: "A", home: "/h", follow: false,
                                  args: ["--resume", "x"])
    let handParsed = parseResuperviseArgs(Array(handArgv.dropFirst(2)))
    check("a hand opt-out is written with its marker",
          handArgv.contains("--no-follow") && handArgv.contains(resuperviseHandOptOutFlag))
    check("…parsed back as one", handParsed.handOptOut && !handParsed.follow
              && handParsed.childArgs == ["--resume", "x"])
    check("…and never overwritten by a project that declares a pair",
          resupervisedFollow(handParsed, project: mediumProject, environmentAllows: true) == .none)
    check("a following session writes no marker (T10)",
          !selfUpdateArgv(binary: "/t", id: "a", label: "A", home: "/h", follow: true, args: [])
              .contains(resuperviseHandOptOutFlag))

    // T8. An argv from a build before the marker: the failing sample's own supervisor.
    let legacy = parseResuperviseArgs(["--id", "claude:.claude3", "--label", "albert", "--home",
                                       "/h", "--no-follow", "--session-pin", "claude:.claude3",
                                       "--"] + sample)
    check("an unmarked --no-follow in a project that declares a pair follows",
          resupervisedFollow(legacy, project: mediumProject, environmentAllows: true) == .both)
    check("…in a project that declares none stays opted out",
          resupervisedFollow(legacy, project: ProjectPolicy(), environmentAllows: true) == .none)
    check("…and the environment opt-out wins either way",
          resupervisedFollow(legacy, project: mediumProject, environmentAllows: false) == .none)
    check("an old --follow is taken as written",
          resupervisedFollow(parseResuperviseArgs(["--home", "/h", "--follow"]),
                             project: ProjectPolicy(), environmentAllows: true) == .both)

    // T9. The whole chain for the failing sample: one upgrade, one restart, medium.
    var chainState = FollowState(launchArgs: legacy.childArgs)
    let chain = resumedLaunchArgs(
        legacy.childArgs, state: &chainState,
        following: resupervisedFollow(legacy, project: mediumProject, environmentAllows: true),
        policy: policy, target: target, pin: nil)
    check("the failing sample's PM lands on --effort medium after one upgrade",
          count(chain, "--effort", "medium") == 1 && !chain.contains("high"))

    // T11-T13. The call sites, asserted from source: the loop needs a live child to run.
    let mainSource = (try? String(contentsOfFile: "TallyCLI/main.swift", encoding: .utf8)) ?? ""
    let loop = supervisorAllFiles()
    let entry = (try? String(contentsOfFile: "TallyCLI/SelfUpdate.swift", encoding: .utf8)) ?? ""
    check("the fold checks can read their sources",
          !mainSource.isEmpty && !loop.isEmpty && !entry.isEmpty)
    let decisionSource = (try? String(contentsOfFile: "TallyCLI/LaunchDecision.swift",
                                      encoding: .utf8)) ?? ""
    let executor = (try? String(contentsOfFile: "TallyCLI/CodexSupervisor.swift", encoding: .utf8)) ?? ""
    func follows(_ args: [String]) -> FollowAxes {
        launchIntent(providers[0], args: args, accountFlag: nil, stdoutIsTTY: true,
                     environment: [:]).follow
    }
    check("a project profile no longer opts the session out of following",
          executor.contains("follow: decision.follow") && follows([]) == .both
              && follows(["--model", "x"]) == FollowAxes(model: false, effort: true)
              && follows(["--effort", "high"]) == FollowAxes(model: true, effort: false)
              && follows(["--model", "x", "--effort", "high"]) == .none
              && follows(["--no-follow"]) == .none
              && !mainSource.contains("project.model == nil && project.effort == nil")
              && !decisionSource.contains("project.model == nil && project.effort == nil"))
    // B-6067: the fold and the rewrite are ONE call now (`effectiveRelaunchArgs`), so what is read off
    // the source is that the single call sits after the hold; the order inside it is the function's.
    let fold = loop.range(of: "launchArgs = effectiveRelaunchArgs(launchArgs, plan: &plan")
    let restore = loop.range(of: "committed.restore(")
    check("the relaunch point folds and rewrites in one call, after the hold",
          fold != nil && restore != nil && restore!.lowerBound < fold!.lowerBound
              && !loop.contains("launchArgs = planLaunchArgs("))
    check("a self-update image re-derives its first child's args",
          loop.contains("resumedLaunch(") && loop.contains("(launchArgs, sessionModel, followState) = (first.args"))
    check("the resupervise entry point reads the follow through the legacy inference",
          entry.contains("resupervisedFollow(parsed, project:"))

    // T14. Issue #14: `--model X` typed, the default effort injected at launch, then the default
    //      effort goes away. Every relaunch used to keep `--effort high` for the life of the session.
    let typedModel = "opus[1m]"
    let sessionID = "6d14659e-0000-0000-0000-000000000000"
    let typedIntent = launchIntent(providers[0], args: ["--model", typedModel], accountFlag: nil,
                                   stdoutIsTTY: true, environment: [:])
    let launched = applyLaunchDefaults(typedIntent.passthrough, policy: LaunchPolicy(effort: "high"),
                                       providerID: "claude")
    check("the typed model launch carries the injected effort", count(launched, "--effort", "high") == 1)
    check("…and follows on the effort axis only",
          typedIntent.follow == FollowAxes(model: false, effort: true))
    let noEffort = LaunchPolicy(effort: nil)
    let resumeArgs = relaunchArgs(launched, sessionID: sessionID, sameAccount: true)
    let wanted = ["--resume", sessionID, "--model", typedModel]
    var fixState = FollowState(launchArgs: launched)
    var fixPlan = RelaunchPlan(target: target, reason: "cap", countsFuse: false)
    check("a cap relaunch folds the dropped default effort",
          foldFollowIntoRelaunch(&fixPlan, state: &fixState, gap: &noGap, following: typedIntent.follow,
                                 policy: noEffort, launchArgs: launched))
    let fixed = planLaunchArgs(resumeArgs, plan: fixPlan)
    check("…and the child runs the typed model verbatim with no --effort", fixed == wanted)
    var viaResumedState = FollowState(launchArgs: launched)
    check("a self-update image's first child does the same",
          resumedLaunchArgs(resumeArgs, state: &viaResumedState, following: typedIntent.follow,
                            policy: noEffort, target: target, pin: nil) == wanted)
    // The exec contract in the middle: what the old supervisor writes is what the new image reads.
    let viaArgv = selfUpdateArgv(binary: "/t", id: "a", label: "A", home: "/h",
                                 follow: typedIntent.follow, args: resumeArgs)
    let viaParsed = parseResuperviseArgs(Array(viaArgv.dropFirst(2)))
    let viaFollow = resupervisedFollow(viaParsed, project: ProjectPolicy(), environmentAllows: true)
    var viaContractState = FollowState(launchArgs: launched)
    check("the contract carries the axis across the self-update exec",
          viaFollow == typedIntent.follow && !viaArgv.contains("--follow"))
    check("…so the image's first child runs the typed model with no --effort",
          resumedLaunchArgs(viaParsed.childArgs, state: &viaContractState, following: viaFollow,
                            policy: noEffort, target: target, pin: nil) == wanted)

    // T15. The held model never moves, whatever the default becomes.
    var heldState = FollowState(launchArgs: launched)
    var heldPlan = RelaunchPlan(target: target, reason: "reload", countsFuse: false)
    foldFollowIntoRelaunch(&heldPlan, state: &heldState, gap: &noGap, following: typedIntent.follow,
                           policy: LaunchPolicy(model: "sonnet", effort: "medium"),
                           launchArgs: launched)
    let heldNext = planLaunchArgs(resumeArgs, plan: heldPlan)
    check("a changed default moves the effort and leaves the typed model",
          count(heldNext, "--model", typedModel) == 1 && count(heldNext, "--effort", "medium") == 1
              && heldNext.filter { $0 == "--model" }.count == 1)
    check("…and the baseline keeps the typed model", heldState.followedModel == typedModel
              && heldState.followedEffort == "medium")
}

// B-6067: a pin the system carried in (an adopted observation, a launch default) must not outrank the
// project's current setting after a restart, while a person's pin and a pin from a build that
// predates the source field are kept exactly as before. Every case runs `resumedLaunch`, the one
// decision `runSupervised` makes for the first child of a self-update image.
//
// Case 8 (a /model from before the child started is not adopted again) is asserted where the
// watcher is: nativemodelchecks.swift, "a /model replayed out of history is not one".
func runPinSourceChecks() {
    let target = Snapshot.Account(
        id: "claude:.claude3", provider: "claude", label: "albert", launchHome: "/h",
        sessionRemaining: nil, weeklyRemaining: nil, modelRemaining: nil, sessionResetsAt: nil,
        weeklyResetsAt: nil, modelResetsAt: nil, modelWindowName: nil,
        resetCreditsAvailable: nil, isStale: false, error: nil)
    let policy = effectivePolicy(LaunchPolicy(mode: "auto", model: "opus", effort: "high"),
                                 project: ProjectPolicy(model: "sonnet", effort: "medium"))
    let resume = ["--resume", "6d14659e-0000-0000-0000-000000000000"]
    func first(_ pin: SessionModelPin?, args: [String], follow: FollowAxes = .both,
               launched: [String] = [], writtenAt: Double? = nil)
        -> (pin: SessionModelPin?, args: [String], state: FollowState) {
        resumedLaunch(args: args, carriedPin: pin, follow: follow, launched: launched, policy: policy,
                      projectWrittenAt: writtenAt, target: target)
    }
    func pair(_ args: [String]) -> String {
        "\(flagValue(args, "--model") ?? "-")/\(flagValue(args, "--effort") ?? "-") "
            + "x\(args.filter { $0 == "--model" }.count)/x\(args.filter { $0 == "--effort" }.count)"
    }

    // Case 1: both axes the system's, so both are released and the project's pair is what runs.
    let inheritedPin = SessionModelPin(model: "opus", effort: "high", modelSource: .inherited,
                                       effortSource: .inherited)
    let inheritedArgs = resume + ["--model", "opus", "--effort", "high"]
    let one = first(inheritedPin, args: inheritedArgs)
    check("an inherited opus/high pin is released and the project's sonnet/medium runs",
          one.pin == nil && pair(one.args) == "sonnet/medium x1/x1")
    check("…with the resume kept and the follow baseline on the project's pair",
          flagValue(one.args, "--resume") == resume[1]
              && one.state.followedModel == "sonnet" && one.state.followedEffort == "medium")

    // Case 2: one axis the system's, one a person's: only the first goes.
    let mixed = first(SessionModelPin(model: "opus", effort: "xhigh", modelSource: .adopted,
                                      effortSource: .explicit),
                      args: resume + ["--model", "opus", "--effort", "xhigh"])
    check("an adopted model is released and the explicit xhigh effort stays",
          pair(mixed.args) == "sonnet/xhigh x1/x1"
              && mixed.pin == SessionModelPin(effort: "xhigh", effortSource: .explicit))
    check("…and the launch record is rewritten with the effort pin only",
          SessionLaunchPin(mixed.pin) == SessionLaunchPin(model: nil, effort: "xhigh",
                                                          modelSource: nil, effortSource: "explicit"))

    // Case 3: everything explicit is kept untouched, the project's setting notwithstanding.
    let explicitPin = SessionModelPin(model: "opus", effort: "high", modelSource: .explicit,
                                      effortSource: .explicit)
    let three = first(explicitPin, args: inheritedArgs)
    check("an explicit opus/high pin is kept and its args are not touched",
          three.pin == explicitPin && three.args == inheritedArgs)

    // Case 4: a pin with no source (an old payload) is read as explicit.
    let legacy = decodeSessionModel(#"{"effort":"high","model":"opus"}"#)
    let four = first(legacy, args: inheritedArgs)
    check("an exec payload with no source keeps opus/high",
          legacy == SessionModelPin(model: "opus", effort: "high")
              && four.pin == legacy && four.args == inheritedArgs)
    let oldRecord = try? JSONDecoder().decode(SessionLaunchRecord.self, from: Data(
        #"{"cwd":"/x","args":[],"tmuxSession":"","terminal":"","provider":"claude","pin":{"model":"opus","effort":"high"}}"#.utf8))
    check("a launch record with no source decodes, and its sources are unknown",
          oldRecord?.pin == SessionLaunchPin(model: "opus", effort: "high"))
    check("a source word this build does not know keeps the pin",
          first(decodeSessionModel(#"{"model":"opus","modelSource":"bogus"}"#),
                args: resume + ["--model", "opus"]).pin == SessionModelPin(model: "opus"))

    // Case 5: a released pin that covered a hand-typed --model puts the typed value back.
    let five = first(SessionModelPin(model: "haiku", modelSource: .inherited),
                     args: resume + ["--model", "haiku", "--effort", "medium"],
                     follow: FollowAxes(model: false, effort: true), launched: ["--model", "opus"])
    check("the typed --model opus comes back, once, under a released inherited pin",
          five.pin == nil && pair(five.args) == "opus/medium x1/x1")

    // Case 6: the old automatic value was a full name; the project says `sonnet`.
    let full = SessionModelPin(model: "claude-sonnet-5-5", modelSource: .inherited)
    check("a released full-name model runs the project's literal sonnet",
          pair(first(full, args: resume + ["--model", "claude-sonnet-5-5"]).args)
              .hasPrefix("sonnet/medium"))
    let fullExplicit = SessionModelPin(model: "claude-sonnet-5-5", modelSource: .explicit)
    check("…and the same name from a person is kept as written",
          pair(first(fullExplicit, args: resume + ["--model", "claude-sonnet-5-5"]).args)
              .hasPrefix("claude-sonnet-5-5/"))

    // Case 7: the sources survive the exec contract, twice over.
    let carried = SessionModelPin(model: "opus", effort: "high", modelSource: .explicit,
                                  effortSource: .adopted)
    func exec(_ pin: SessionModelPin) -> SessionModelPin? {
        parseResuperviseArgs(Array(selfUpdateArgv(binary: "/t", id: "a", label: "A", home: "/h",
                                                  follow: true, sessionModel: pin,
                                                  args: resume).dropFirst(2))).sessionModel
    }
    let hop1 = exec(carried)
    let hop2 = hop1.flatMap(exec)
    check("an explicit model and an adopted effort survive two exec hops with their sources",
          hop2 == carried && hop2?.modelSource == .explicit && hop2?.effortSource == .adopted
              && encodeSessionModel(carried)
                  == #"{"effort":"high","effortSource":"adopted","model":"opus","modelSource":"explicit"}"#)
    check("an adopted pin differs from the same value chosen by a person",
          SessionModelPin(model: "opus", modelSource: .adopted) != SessionModelPin(model: "opus")
              && SessionModelPin(model: "opus", modelSource: .explicit) == SessionModelPin(model: "opus"))

    // The order of instructions (second stage): the later of a pin and the project's entry wins.
    let opusArgs = resume + ["--model", "opus", "--effort", "high"]
    func pinAt(modelAt: Double?, effortAt: Double? = nil) -> SessionModelPin {
        SessionModelPin(model: "opus", effort: "high", modelSource: .explicit, effortSource: .explicit,
                        modelSetAt: modelAt, effortSetAt: effortAt)
    }
    // (a) chosen at 100, project written at 200: the project's sonnet runs, whoever chose opus.
    let timeA = first(pinAt(modelAt: 100, effortAt: 100), args: opusArgs, writtenAt: 200)
    check("a) an explicit pin older than the project's entry is released for the project's pair",
          timeA.pin == nil && pair(timeA.args) == "sonnet/medium x1/x1")
    // (b) chosen at 300, project written at 200: kept.
    let timeB = first(pinAt(modelAt: 300, effortAt: 300), args: opusArgs, writtenAt: 200)
    check("b) an explicit pin newer than the project's entry is kept",
          timeB.pin == pinAt(modelAt: 300, effortAt: 300) && timeB.args == opusArgs)
    // (c) no setAt: kept, however new the project's entry is.
    let timeC = first(pinAt(modelAt: nil), args: opusArgs, writtenAt: 200)
    check("c) a pin with no setAt is kept", timeC.pin == pinAt(modelAt: nil) && timeC.args == opusArgs)
    // (d) equal times: kept. And no writtenAt: kept.
    let timeD = first(pinAt(modelAt: 200, effortAt: 200), args: opusArgs, writtenAt: 200)
    check("d) equal times keep the pin", timeD.pin?.model == "opus" && timeD.args == opusArgs)
    check("d) a project entry with no writtenAt keeps the pin",
          first(pinAt(modelAt: 100, effortAt: 100), args: opusArgs, writtenAt: nil).args == opusArgs)
    // (e) per axis: the older model goes, the newer effort stays.
    let timeE = first(pinAt(modelAt: 100, effortAt: 300), args: opusArgs, writtenAt: 200)
    check("e) only the axis older than the project's entry is released",
          pair(timeE.args) == "sonnet/high x1/x1" && timeE.pin?.model == nil
              && timeE.pin?.effort == "high" && timeE.pin?.effortSetAt == 300)
    // The source rule still holds beside it: an adopted axis goes whatever its time says.
    let timeSource = first(SessionModelPin(model: "opus", effort: "high", modelSource: .adopted,
                                           effortSource: .explicit, modelSetAt: 900, effortSetAt: 900),
                           args: opusArgs, writtenAt: 200)
    check("the first stage's source rule is unchanged: an adopted model goes even when newer",
          pair(timeSource.args) == "sonnet/high x1/x1")
    // (f) the times survive two exec hops, and their JSON spelling is fixed.
    let stamped = pinAt(modelAt: 100.5, effortAt: 300)
    func hop(_ pin: SessionModelPin) -> SessionModelPin? {
        parseResuperviseArgs(Array(selfUpdateArgv(binary: "/t", id: "a", label: "A", home: "/h",
                                                  follow: true, sessionModel: pin,
                                                  args: resume).dropFirst(2))).sessionModel
    }
    let hopped = hop(stamped).flatMap(hop)
    check("f) setAt survives two exec hops unchanged",
          hopped?.modelSetAt == 100.5 && hopped?.effortSetAt == 300 && hopped == stamped
              && encodeSessionModel(stamped) == #"{"effort":"high","effortSetAt":300,"effortSource":"explicit","model":"opus","modelSetAt":100.5,"modelSource":"explicit"}"#)
    check("f) the launch record carries them too",
          SessionLaunchPin(stamped) == SessionLaunchPin(model: "opus", effort: "high",
              modelSource: "explicit", effortSource: "explicit", modelSetAt: 100.5, effortSetAt: 300))
    // (g) a `tally model` commit stamps the request's own time, per axis it named.
    let request = ModelRequest(epoch: 1_800_000_100_500, model: "opus", effort: nil)
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-pin-setat-\(UUID().uuidString)")
    var committed = SessionModelState(sessionKey: "6401", servedEpoch: 0, dir: dir)
    PendingModelConsumption(epoch: request.epoch, pin: request.pin, dir: dir).commit(&committed)
    check("g) a committed request stamps the model axis with its own time and leaves the effort unstamped",
          committed.pin.modelSetAt == 1_800_000_100.5 && committed.pin.effortSetAt == nil
              && committed.pin.modelSource == .explicit)
    // (h) a payload with no setAt is the old behaviour (the first stage's legacy case, with a project
    // written later than anything).
    let legacyTimed = first(decodeSessionModel(#"{"effort":"high","model":"opus"}"#), args: opusArgs,
                       writtenAt: 9_999_999_999)
    check("h) an old payload with no setAt keeps opus/high however new the project's entry is",
          legacyTimed.pin == SessionModelPin(model: "opus", effort: "high") && legacyTimed.args == opusArgs)
}

// B-6067 review fix: a pin holds only the axes it names, in every place that decides what follows
// the default (`followBeyondPin`): the resumed first child, the poll tick, a plain restart and the
// next self-update. The sample: model released on resume (older than the project's entry), effort
// still pinned, then the app default moves to haiku.
func runPinFollowChecks() {
    let target = switchAccount("A")
    let resume = ["--resume", "6d14659e-0000-0000-0000-000000000000"]
    let sonnet = LaunchPolicy(mode: "auto", model: "sonnet", effort: "medium")
    let haiku = LaunchPolicy(mode: "auto", model: "haiku", effort: "medium")
    func pair(_ args: [String]) -> String {
        "\(flagValue(args, "--model") ?? "-")/\(flagValue(args, "--effort") ?? "-")"
    }
    func pin(modelAt: Double, effortAt: Double) -> SessionModelPin {
        SessionModelPin(model: "opus", effort: "xhigh", modelSource: .explicit, effortSource: .explicit,
                        modelSetAt: modelAt, effortSetAt: effortAt)
    }
    /// Everything that happens after the first child, run the way the loop runs it.
    func afterwards(_ first: (pin: SessionModelPin?, args: [String], state: FollowState))
        -> (tick: RelaunchPlan?, restart: String, exec: String, execPin: SessionModelPin?) {
        let following = followBeyondPin(.both, first.pin)
        // The poll tick (applyFollowAdoption), as the loop gates it.
        var tickState = first.state
        var tickGap = ModelGapLedger()
        // Silent for hours: the follow waits for `followIdleSeconds`, longer than `idleWatcher`'s minute.
        let tickDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tally-b6067-follow-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: tickDir, withIntermediateDirectories: true)
        let tickFile = tickDir.appendingPathComponent("session.jsonl")
        try! "{}".write(to: tickFile, atomically: true, encoding: .utf8)
        try! FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-9999)],
                                               ofItemAtPath: tickFile.path)
        var tickWatcher = TranscriptWatcher(projectDir: tickDir, file: tickFile,
                                            since: Date().addingTimeInterval(-20000))
        var plan: RelaunchPlan?
        for _ in 0 ..< 2 {
            applyFollowAdoption(plan: &plan, state: &tickState, gap: &tickGap, following: following,
                                policy: haiku, account: target, providerID: "claude", steering: true,
                                launchArgs: first.args, quarantine: [:], watcher: &tickWatcher,
                                keyboardIdle: { _ in true },
                                snapshot: { (Snapshot(version: 2, generatedAt: Date(), accounts: [target]), nil) })
            tickState.pendingSince = tickState.pendingSince.map { _ in Date().addingTimeInterval(-followDebounce - 1) }
        }
        // A plain restart (a reload, a switch, a cap handoff) naming no pair of its own.
        var restartState = first.state
        var restartGap = ModelGapLedger()
        var restartPlan = RelaunchPlan(target: target, reason: "reload", countsFuse: false)
        foldFollowIntoRelaunch(&restartPlan, state: &restartState, gap: &restartGap, following: following,
                               policy: haiku, launchArgs: first.args)
        let restarted = planLaunchArgs(first.args, plan: restartPlan, sessionPin: first.pin ?? SessionModelPin())
        // The next self-update, through the exec contract and back into the same decision.
        let parsed = parseResuperviseArgs(Array(selfUpdateArgv(
            binary: "/t", id: "a", label: "A", home: "/h", follow: .both,
            sessionModel: first.pin, args: first.args).dropFirst(2)))
        let second = resumedLaunch(args: parsed.childArgs, carriedPin: parsed.sessionModel, follow: .both,
                                   launched: [], policy: haiku, projectWrittenAt: 200, target: target)
        return (plan, pair(restarted), pair(second.args), second.pin)
    }

    // 1a. Model older than the project's entry (released), effort newer (kept).
    let partial = resumedLaunch(args: resume + ["--model", "opus", "--effort", "xhigh"],
                                carriedPin: pin(modelAt: 100, effortAt: 300), follow: .both, launched: [],
                                policy: sonnet, projectWrittenAt: 200, target: target)
    check("1a) the first child runs the default's model and the pinned effort",
          pair(partial.args) == "sonnet/xhigh" && partial.pin?.model == nil && partial.pin?.effort == "xhigh")
    let later = afterwards(partial)
    check("1a) the poll tick moves the released model to the new default and leaves the effort",
          later.tick?.model == "haiku" && later.tick?.effort == "xhigh")
    check("1a) a plain restart runs the new default's model with the pinned effort",
          later.restart == "haiku/xhigh")
    check("1a) the next self-update does too, and keeps the effort pin",
          later.exec == "haiku/xhigh" && later.execPin?.effort == "xhigh" && later.execPin?.model == nil)

    // 1b. Both axes pinned and newer than the project's entry: nothing follows, as before.
    let both = resumedLaunch(args: resume + ["--model", "opus", "--effort", "xhigh"],
                             carriedPin: pin(modelAt: 300, effortAt: 300), follow: .both, launched: [],
                             policy: sonnet, projectWrittenAt: 200, target: target)
    let held = afterwards(both)
    check("1b) with both axes pinned the tick, a restart and the next self-update all hold the pair",
          pair(both.args) == "opus/xhigh" && held.tick == nil && held.restart == "opus/xhigh"
              && held.exec == "opus/xhigh")
    check("a pin on the model alone leaves the effort to follow, and the other way round",
          followBeyondPin(.both, SessionModelPin(model: "opus")) == FollowAxes(model: false, effort: true)
              && followBeyondPin(.both, SessionModelPin(effort: "high")) == FollowAxes(model: true, effort: false)
              && followBeyondPin(.both, nil) == .both
              && followBeyondPin(FollowAxes(model: false, effort: true), SessionModelPin()) == FollowAxes(model: false, effort: true))
}
