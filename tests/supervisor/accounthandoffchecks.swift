import Foundation

// `tally account --handoff` (B-5936): the request is a reserved id in the switch request file, the
// supervisor picks the account with the cap handoff's own rules, and serving it ends the session pin
// instead of setting one. Fixtures (`switchAccount`, the watchers, `switchQuarantineDir`) are
// switchchecks.swift's.

func runAccountHandoffChecks() {
    let tickDir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-handoff-tick-\(UUID().uuidString)")
    let session = "5151"
    let base = Date()

    /// An account with a live reset on each window, so the scoring has real numbers to rank.
    func acct(_ id: String, session: Double = 90, weekly: Double = 90) -> Snapshot.Account {
        Snapshot.Account(id: id, provider: "claude", label: id, launchHome: "/tmp/handoff-\(id)",
                         sessionRemaining: session, weeklyRemaining: weekly, modelRemaining: nil,
                         sessionResetsAt: base.addingTimeInterval(4 * 3600),
                         weeklyResetsAt: base.addingTimeInterval(100 * 3600),
                         modelResetsAt: nil, modelWindowName: nil, resetCreditsAvailable: nil,
                         isStale: false, error: nil)
    }
    let onA = acct("A", session: 0, weekly: 40)
    var auto = LaunchPolicy()
    auto.mode = "auto"

    /// A session pinned by hand, with a request for the handoff already on disk.
    func fresh(pin: String? = "A", override: String? = nil) -> (ManualMoveState, SwitchRequest) {
        try! writeSwitchRequest(accountID: switchHandoffRequest, sessionKey: session,
                                origin: .session, dir: tickDir)
        return (ManualMoveState(sessionKey: session, servedEpoch: 100, sessionPin: pin,
                                overriddenPin: override),
                readSwitchRequest(sessionKey: session, dir: tickDir)!)
    }
    func tick(_ state: inout ManualMoveState, _ watcher: inout TranscriptWatcher,
              request: SwitchRequest?, account: Snapshot.Account = onA,
              accounts: [Snapshot.Account], policy: LaunchPolicy = auto,
              quarantine: [String: (model: String?, until: Date)] = [:],
              reserves: AccountReserves = .none, steering: Bool = true, fuseAllows: Bool = true,
              primaryModel: String? = nil,
              now: Date = Date()) -> (plan: RelaunchPlan?, record: PendingSwitchConsumption?,
                                      policy: LaunchPolicy) {
        var plan: RelaunchPlan?
        var record: PendingSwitchConsumption?
        var under = policy
        applyManualMoves(plan: &plan, state: &state, record: &record, policy: &under,
                         account: account, providerID: "claude", primaryModel: primaryModel,
                         quarantine: quarantine, watcher: &watcher, childAge: 9999,
                         keyboardIdle: { _ in true }, dir: tickDir, request: { _ in request },
                         accounts: { accounts }, homeOnDisk: { _, _ in false },
                         loaded: { switchFleetReading(accounts) }, now: now,
                         quarantineIn: switchQuarantineDir, reserves: reserves, steering: steering,
                         fuseAllows: fuseAllows)
        return (plan, record, under)
    }

    // MARK: - the request

    check("the reserved id round-trips through the request file as a handoff, not an unpin",
          { () -> Bool in
              let (_, request) = fresh()
              return request.isHandoff && !request.isUnpin && request.origin == .session
          }())
    check("--handoff alone is the handoff intent, and the terminal menu never opens for it",
          switchIntent(["--handoff"]) == .handoff
              && switchEntry(["--handoff"], interactive: true) == .act(.handoff)
              && switchEntry(["--handoff"], interactive: false) == .act(.handoff))
    check("…and mixing it with --auto or an account name is usage, never a guess",
          switchIntent(["--handoff", "--auto"]) == nil
              && switchIntent(["--handoff", "Claude 2"]) == nil
              && switchIntent(["Claude 2", "--handoff"]) == nil)
    check("the names and the release keep their meaning",
          switchIntent(["Claude 2"]) == .pin("Claude 2") && switchIntent(["--auto"]) == .auto
              && switchEntry([], interactive: true) == .menu
              && switchEntry([], interactive: false) == .usage)
    check("a surface that hands over one name (the hook, the MCP picker) maps the flag the same way",
          switchIntent(named: switchHandoffRequest) == .handoff
              && switchIntent(named: switchAutoRequest) == .auto
              && switchIntent(named: "Claude 2") == .pin("Claude 2"))
    check("/tally --handoff reads as the handoff, and a bare /tally still opens the palette",
          tallyPromptIntent("--handoff") == .handoff && tallyPromptIntent("  --handoff ") == .handoff
              && tallyPromptIntent("") == .palette
              && tallyPromptIntent("Claude 2") == .account("Claude 2"))
    check("a Codex window gets a plain refusal, exit non-zero",
          { () -> Bool in
              let attempt = attemptCodexHandoff(.handoff, pid: "1", snapshot: nil, notes: [],
                                                cwd: "/tmp", reserveGate: false)
              return attempt.result == .refused && attempt.exitCode != 0
                  && attempt.message.contains("Codex")
          }())

    // MARK: - the pick is the cap handoff's, and the pin ends at the execution point

    let best = acct("B", session: 95, weekly: 90)
    let other = acct("C", session: 60, weekly: 60)
    do {
        let made = fresh(pin: "A", override: "X")
        var state = made.0
        let request = made.1
        var watcher = idleWatcher("handoff-basic")
        let r = tick(&state, &watcher, request: request, accounts: [onA, other, best])
        check("a quiet session with accounts to go to is moved to the best of them",
              r.plan?.target.id == "B")
        check("…as an uncounted-for-pin `switch` relaunch that does count the recovery fuse",
              r.plan?.reason == "switch" && r.plan?.countsFuse == true)
        check("…and planning alone consumes nothing: the pin and the request are still there",
              state.sessionPin == "A" && state.overriddenPin == "X" && state.servedEpoch == 100
                  && readSwitchRequest(sessionKey: session, dir: tickDir) == request)
        check("…and the record it carries names no pin and keeps the writer",
              r.record?.sessionPin == nil && r.record?.clearsOverride == true
                  && r.record?.origin == .session)
        r.record?.commit(&state)
        check("at the execution point the session pin AND the legacy override are gone",
              state.sessionPin == nil && state.overriddenPin == nil)
        check("…the request is served exactly once and unlinked",
              state.servedEpoch == request.epoch
                  && readSwitchRequest(sessionKey: session, dir: tickDir) == nil)
        var next = idleWatcher("handoff-after")
        let after = tick(&state, &next, request: nil, account: best, accounts: [onA, other, best])
        check("…so the next tick sees automatic selection in charge, not a manual pin",
              after.policy.mode == "auto" && after.policy.pinnedAccountID == nil && after.plan == nil)
    }

    // The two accounts the cap handoff refuses to spend must not be picked even when they LOOK best.
    let reserved = acct("R", session: 100, weekly: 70)
    let held = AccountReserves(settings: [
        "/tmp/handoff-R": AccountRoleSetting(role: AccountRoles.personal, reserve: 80),
    ])
    do {
        let made = fresh()
        var state = made.0
        let request = made.1
        var watcher = idleWatcher("handoff-reserve")
        let guarded = tick(&state, &watcher, request: request, accounts: [onA, reserved, other],
                           reserves: held)
        check("an account under its owner's reserve is never the target, whatever it shows",
              guarded.plan?.target.id == "C")
        let made2 = fresh()
        var state2 = made2.0
        let request2 = made2.1
        var watcher2 = idleWatcher("handoff-reserve-control")
        let open = tick(&state2, &watcher2, request: request2, accounts: [onA, reserved, other])
        check("…and it WOULD have been picked with no reserve (the premise of the check above)",
              open.plan?.target.id == "R")
    }
    let walled = acct("Q", session: 100, weekly: 100)
    do {
        let made = fresh()
        var state = made.0
        let request = made.1
        var watcher = idleWatcher("handoff-quarantine")
        let wall = ["Q": (model: String?.none, until: base.addingTimeInterval(600))]
        let guarded = tick(&state, &watcher, request: request, accounts: [onA, walled, other],
                           quarantine: wall)
        check("an account a cap just quarantined is never the target, whatever it shows",
              guarded.plan?.target.id == "C")
        let made2 = fresh()
        var state2 = made2.0
        let request2 = made2.1
        var watcher2 = idleWatcher("handoff-quarantine-control")
        let open = tick(&state2, &watcher2, request: request2, accounts: [onA, walled, other])
        check("…and it WOULD have been picked without the quarantine (the premise)",
              open.plan?.target.id == "Q")
    }

    // MARK: - waits keep the request, and it runs once when it can

    do {
        let made = fresh()
        var state = made.0
        let request = made.1
        var watcher = idleWatcher("handoff-wait")
        let dry = acct("B", session: 0, weekly: 0)
        let first = tick(&state, &watcher, request: request, accounts: [onA, dry], now: base)
        check("with no account to go to nothing moves and the request is kept",
              first.plan == nil && state.servedEpoch == 100
                  && readSwitchRequest(sessionKey: session, dir: tickDir) == request)
        check("…and the status line says what it is waiting for",
              state.waiting?.badge == "handoff: no quota yet"
                  && state.waiting?.detail?.contains("staying on A") == true)
        let soon = tick(&state, &watcher, request: request, accounts: [onA, best],
                        now: base.addingTimeInterval(5))
        check("…and it does not re-read the fleet on every tick (the retry gate holds)",
              soon.plan == nil)
        let later = tick(&state, &watcher, request: request, accounts: [onA, best],
                         now: base.addingTimeInterval(20))
        check("once an account has quota the session moves to it",
              later.plan?.target.id == "B" && state.waiting == nil)
        later.record?.commit(&state)
        let again = tick(&state, &watcher, request: nil, account: best, accounts: [onA, best],
                         now: base.addingTimeInterval(40))
        check("…exactly once", again.plan == nil && state.servedEpoch == request.epoch)
    }
    do {
        let made = fresh()
        var state = made.0
        let request = made.1
        var watcher = idleWatcher("handoff-fuse")
        let held = tick(&state, &watcher, request: request, accounts: [onA, best], fuseAllows: false)
        check("a cooling recovery fuse holds the request rather than dropping it",
              held.plan == nil && state.servedEpoch == 100
                  && state.waiting?.badge == "handoff: cooling down")
    }
    do {
        let made = fresh()
        var state = made.0
        let request = made.1
        var watcher = midTurnWatcher("handoff-midturn")
        let busy = tick(&state, &watcher, request: request, accounts: [onA, best])
        check("the turn that asked is never cut short: the request waits for it to end",
              busy.plan == nil && state.servedEpoch == 100
                  && state.waiting?.badge.isEmpty == false)
    }

    // MARK: - what cancels instead of waiting, and what has already been answered

    do {
        let made = fresh()
        var state = made.0
        let request = made.1
        var watcher = idleWatcher("handoff-off")
        let off = tick(&state, &watcher, request: request, accounts: [onA, best], steering: false)
        check("a fleet set to observe only is never steered: the request is cancelled with news",
              off.plan == nil && state.servedEpoch == request.epoch
                  && state.cancelled?.badge == "handoff: observe only"
                  && state.sessionPin == "A")
        var pinned = LaunchPolicy()
        pinned.mode = "manual"
        pinned.pinnedAccountID = "Z"
        let made2 = fresh()
        var state2 = made2.0
        let request2 = made2.1
        var watcher2 = idleWatcher("handoff-pinned")
        let held = tick(&state2, &watcher2, request: request2, accounts: [onA, best], policy: pinned)
        check("a project or app pin that holds the session cancels it too, keeping the session pin",
              held.plan == nil && state2.servedEpoch == request2.epoch
                  && state2.cancelled?.badge == "handoff: pinned" && state2.sessionPin == "A")
    }
    do {
        let made = fresh()
        var state = made.0
        let request = made.1
        var watcher = midTurnWatcher("handoff-capfirst")
        _ = tick(&state, &watcher, request: request, accounts: [onA, best])
        var quiet = idleWatcher("handoff-capfirst-quiet")
        let moved = tick(&state, &quiet, request: request, account: best, accounts: [onA, best, other])
        check("a hard cap that already moved the session answers the request: no second move",
              moved.plan == nil && state.servedEpoch == request.epoch
                  && readSwitchRequest(sessionKey: session, dir: tickDir) == nil)
        check("…and the pin it was holding is gone",
              state.sessionPin == nil)
    }

    // The policy is judged on the FIRST tick, mid-turn included: a request the policy forbids is
    // never queued behind the turn, so turning the policy back to auto cannot revive it.
    do {
        let made = fresh()
        var state = made.0
        let request = made.1
        var watcher = midTurnWatcher("handoff-off-busy")
        let busy = tick(&state, &watcher, request: request, accounts: [onA, best], steering: false)
        check("observe only, mid-turn: cancelled on the first tick, not queued behind the turn",
              busy.plan == nil && state.servedEpoch == request.epoch
                  && state.cancelled?.badge == "handoff: observe only" && state.waiting == nil
                  && state.sessionPin == "A")
        var quiet = idleWatcher("handoff-off-busy-quiet")
        let back = tick(&state, &quiet, request: nil, accounts: [onA, best], steering: true)
        check("…and turning the policy back to auto afterwards moves nothing",
              back.plan == nil && readSwitchRequest(sessionKey: session, dir: tickDir) == nil)
        var pinned = LaunchPolicy()
        pinned.mode = "manual"
        pinned.pinnedAccountID = "Z"
        let made2 = fresh()
        var state2 = made2.0
        let request2 = made2.1
        var watcher2 = midTurnWatcher("handoff-pinned-busy")
        let held = tick(&state2, &watcher2, request: request2, accounts: [onA, best], policy: pinned)
        check("a project or app pin, mid-turn: cancelled on the first tick, session pin kept",
              held.plan == nil && state2.servedEpoch == request2.epoch
                  && state2.cancelled?.badge == "handoff: pinned" && state2.sessionPin == "A")
        var quiet2 = idleWatcher("handoff-pinned-busy-quiet")
        let back2 = tick(&state2, &quiet2, request: nil, accounts: [onA, best])
        check("…and releasing the pin afterwards moves nothing",
              back2.plan == nil && readSwitchRequest(sessionKey: session, dir: tickDir) == nil)
    }
    do {
        let made = fresh()
        var state = made.0
        let request = made.1
        var watcher = idleWatcher("handoff-off-backoff")
        let dry = acct("B", session: 0, weekly: 0)
        let first = tick(&state, &watcher, request: request, accounts: [onA, dry], now: base)
        check("(premise) with nothing to go to the request waits and sets its retry gate",
              first.plan == nil && state.handoffRetryAt != nil && state.cancelled == nil)
        let off = tick(&state, &watcher, request: request, accounts: [onA, best], steering: false,
                       now: base.addingTimeInterval(5))
        check("observe only turning on inside the retry backoff cancels at once",
              off.plan == nil && state.servedEpoch == request.epoch
                  && state.cancelled?.badge == "handoff: observe only")
    }

    // MARK: - a cap that moved the session, then a self-update image that starts with nothing bound

    do {
        let made = fresh()
        var state = made.0
        let request = made.1
        var watcher = midTurnWatcher("handoff-relaunch")
        _ = tick(&state, &watcher, request: request, accounts: [onA, best])
        handoffAnsweredByRelaunch(&state, request: readSwitchRequest(sessionKey: session, dir: tickDir),
                                  leaving: "A", target: "C", dir: tickDir)
        check("a relaunch that leaves the account answers the waiting request, pin and file included",
              state.servedEpoch == request.epoch && state.sessionPin == nil
                  && readSwitchRequest(sessionKey: session, dir: tickDir) == nil)
        // The self-update image: servedEpoch 0 (`resumed`), nothing bound, on the account the cap chose.
        var image = ManualMoveState(sessionKey: session, servedEpoch: 0)
        var quiet = idleWatcher("handoff-relaunch-image")
        let next = tick(&image, &quiet, request: readSwitchRequest(sessionKey: session, dir: tickDir),
                        account: other, accounts: [onA, other, acct("D", session: 80, weekly: 80)])
        check("…so the image that starts after it plans nothing and finds no request",
              next.plan == nil && readSwitchRequest(sessionKey: session, dir: tickDir) == nil)
        let control = fresh()
        var cStart = ManualMoveState(sessionKey: session, servedEpoch: 0)
        var cw = idleWatcher("handoff-relaunch-control")
        let reborn = tick(&cStart, &cw, request: control.1, account: other,
                          accounts: [onA, other, acct("D", session: 80, weekly: 80)])
        check("…and WITHOUT that answer the same image moves it a second time (the premise)",
              reborn.plan?.target.id == "D")
    }
    do {
        let made = fresh()
        var state = made.0
        let request = made.1
        handoffAnsweredByRelaunch(&state, request: request, leaving: "A", target: "A", dir: tickDir)
        check("a restart that stays on the account answers nothing: the request is still there",
              state.servedEpoch == 100 && state.sessionPin == "A"
                  && readSwitchRequest(sessionKey: session, dir: tickDir) == request)
        try! writeSwitchRequest(accountID: "B", sessionKey: session,
                                now: Date(timeIntervalSince1970: Double(request.epoch + 2) / 1000), dir: tickDir)
        handoffAnsweredByRelaunch(&state, request: readSwitchRequest(sessionKey: session, dir: tickDir),
                                  leaving: "A", target: "C", dir: tickDir)
        check("…and a named request is never consumed by it",
              state.servedEpoch == 100 && readSwitchRequest(sessionKey: session, dir: tickDir) != nil)
    }
    let supervisorSource = supervisorAllFiles()
    check("the restart point consumes the request before the exec can carry the state away",
          { () -> Bool in
              guard let answer = supervisorSource.range(of: "handoffAnsweredByRelaunch("),
                    let exec = supervisorSource.range(of: "execPlannedSelfUpdate(upgrade") else { return false }
              return answer.lowerBound < exec.lowerBound
          }())

    check("the advisory knock is told whether this tick may steer, so observe only never gets a dead command",
          { () -> Bool in
              guard let call = supervisorSource.range(of: "applyQuotaKnock(&quotaKnock") else { return false }
              return supervisorSource[call.lowerBound...].prefix(2500).contains("steering: steering")
          }())

    // MARK: - a current account the snapshot does not list does not make the snapshot stale

    do {
        let made = fresh()
        var state = made.0
        let request = made.1
        var watcher = idleWatcher("handoff-unlisted")
        let moved = tick(&state, &watcher, request: request, accounts: [other])
        check("an account the snapshot no longer lists still hands off to one that is listed",
              moved.plan?.target.id == "C")
        let made2 = fresh()
        var state2 = made2.0
        var watcher2 = idleWatcher("handoff-listed")
        let listed = tick(&state2, &watcher2, request: made2.1, accounts: [onA, other])
        check("…exactly as it does when the snapshot does list it (only that row differs)",
              listed.plan?.target.id == "C")
        let made3 = fresh()
        var state3 = made3.0
        var watcher3 = idleWatcher("handoff-stale")
        var plan3: RelaunchPlan?
        var record3: PendingSwitchConsumption?
        var under3 = auto
        applyManualMoves(plan: &plan3, state: &state3, record: &record3, policy: &under3,
                         account: onA, providerID: "claude", primaryModel: nil, quarantine: [:],
                         watcher: &watcher3, childAge: 9999, keyboardIdle: { _ in true },
                         dir: tickDir, request: { _ in made3.1 }, accounts: { [onA, other] },
                         homeOnDisk: { _, _ in false },
                         loaded: { (Snapshot(version: 2, generatedAt: base, accounts: [onA, other]),
                                    "snapshot is 90m old") },
                         now: base, quarantineIn: switchQuarantineDir, reserves: .none,
                         steering: true, fuseAllows: true)
        check("a snapshot that really has a problem is still 'no fresh snapshot', and nothing moves",
              plan3 == nil && state3.waiting?.badge == "handoff: no fresh snapshot")
    }

    // MARK: - the named switch and --auto are untouched

    do {
        try! writeSwitchRequest(accountID: "B", sessionKey: session, dir: tickDir)
        var state = ManualMoveState(sessionKey: session, servedEpoch: 100)
        var watcher = idleWatcher("handoff-named")
        let request = readSwitchRequest(sessionKey: session, dir: tickDir)
        let named = tick(&state, &watcher, request: request, accounts: [onA, best, other])
        named.record?.commit(&state)
        check("a named switch still pins the account it named",
              named.plan?.target.id == "B" && named.plan?.countsFuse == false
                  && state.sessionPin == "B")
        try! writeSwitchRequest(accountID: switchAutoRequest, sessionKey: session,
                                now: Date(timeIntervalSince1970: Double((request?.epoch ?? 0) + 2) / 1000), dir: tickDir)
        let release = readSwitchRequest(sessionKey: session, dir: tickDir)
        var w2 = idleWatcher("handoff-auto")
        let unpinned = tick(&state, &w2, request: release, account: best, accounts: [onA, best])
        check("--auto still releases the pin and moves nothing",
              unpinned.plan == nil && state.sessionPin == nil)
    }

    // MARK: - an older supervisor: the CLI picks and sends the named request

    check("a supervisor older than the release, or one that publishes no version, needs the named route",
          accountHandoffNeedsNamed(supervisorVersion: nil)
              && accountHandoffNeedsNamed(supervisorVersion: "0.85.139")
              && accountHandoffNeedsNamed(supervisorVersion: "0.85.145")
              && accountHandoffNeedsNamed(supervisorVersion: "0.8.200"))
    check("…and one at or past it keeps the reserved id (compared as numbers, not as text)",
          !accountHandoffNeedsNamed(supervisorVersion: "0.85.146")
              && !accountHandoffNeedsNamed(supervisorVersion: "0.85.1000")
              && !accountHandoffNeedsNamed(supervisorVersion: "0.86.0"))
    let route = (try? String(contentsOfFile: "TallyCLI/SwitchCommand.swift", encoding: .utf8)) ?? ""
    check("the command asks the target window's published version before it writes a handoff request",
          route.contains("if intent == .handoff, accountHandoffNeedsNamed(supervisorVersion: supervisorVersion(sessionKey))")
              && route.contains("{ readSessionState(pid: $0)?.supervisorVersion }"))

    check("…and picks for the model that window runs, not the fleet default alone",
          route.contains("primaryModel: handoffNamedPrimaryModel(")
              && route.contains("reading: readSessionContext(pid: sessionKey)")
              && !route.contains("HandoffInputs(primaryModel: fleet.model"))

    let quarantineDir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-handoff-fallback-q-\(UUID().uuidString)")
    let emptyDir = quarantineDir.appendingPathComponent("none")
    quarantineAccount("Q", model: nil, until: base.addingTimeInterval(600), dir: quarantineDir)
    func fallback(_ accounts: [Snapshot.Account], current: Snapshot.Account? = onA,
                  reserves: AccountReserves = .none, steering: Bool = true, mode: String = "auto",
                  quarantineIn: URL = emptyDir, primaryModel: String? = nil,
                  picked: inout [String]) -> SwitchAttempt {
        var seen: [String] = []
        let attempt = attemptHandoffNamed(
            current: current, loaded: switchFleetReading(accounts),
            inputs: HandoffInputs(primaryModel: primaryModel, reserves: reserves, steering: steering,
                                  fleetMode: mode, quarantineIn: quarantineIn),
            notes: [], named: { target in
                seen.append(target.id)
                return SwitchAttempt(result: .queued, message: "named", notes: [])
            }, now: base)
        picked = seen
        return attempt
    }
    /// The supervisor's own answer on the same data, which the fallback has to agree with.
    func supervisorPick(_ accounts: [Snapshot.Account], reserves: AccountReserves = .none,
                        quarantine: [String: (model: String?, until: Date)] = [:]) -> String? {
        let made = fresh()
        var state = made.0
        var watcher = idleWatcher("handoff-agree")
        return tick(&state, &watcher, request: made.1, accounts: accounts, quarantine: quarantine,
                    reserves: reserves, now: base).plan?.target.id
    }
    var picked: [String] = []
    let open = fallback([onA, reserved, other], picked: &picked)
    check("with no reserve the older window is sent where the supervisor would send it",
          picked == ["R"] && picked.first == supervisorPick([onA, reserved, other]))
    let sayings = open.message
    check("…as a queued named move that says why, and how to hand the pin back",
          open.result == .queued && open.exitCode == 0
              && sayings.contains("older Tally supervisor") && sayings.contains("named move to R")
              && sayings.contains("pins this session") && sayings.contains("tally account --auto"))
    let reservedPick = fallback([onA, reserved, other], reserves: held, picked: &picked)
    check("an account under its owner's reserve is not the named target either, and it is the "
              + "supervisor's pick too",
          picked == ["C"] && picked.first == supervisorPick([onA, reserved, other], reserves: held)
              && reservedPick.result == .queued)
    _ = fallback([onA, walled, other], quarantineIn: quarantineDir, picked: &picked)
    check("a quarantined account is not the named target, and it is the supervisor's pick too",
          picked == ["C"]
              && picked.first == supervisorPick(
                  [onA, walled, other], quarantine: ["Q": (model: String?.none, until: base.addingTimeInterval(600))]))
    _ = fallback([onA, walled, other], picked: &picked)
    check("…and would have been picked without it (the premise of the check above)", picked == ["Q"])

    let dry = fallback([onA, acct("B", session: 0, weekly: 0)], picked: &picked)
    check("with nothing to go to it exits 0, queues nothing, and says to ask again when quota is back",
          picked.isEmpty && dry.exitCode == 0 && dry.result == .refused
              && dry.message.contains("cannot wait") && dry.message.contains("tally account --handoff"))
    let observing = fallback([onA, best], steering: false, picked: &picked)
    check("a fleet set to observe only is refused with a failing exit, nothing queued",
          picked.isEmpty && observing.exitCode != 0 && observing.result == .refused)
    let held2 = fallback([onA, best], mode: "manual", picked: &picked)
    check("…as is a session a project or app pin holds",
          picked.isEmpty && held2.exitCode != 0)
    let unknown = fallback([onA, best], current: nil, picked: &picked)
    check("a session whose account cannot be told is refused rather than guessed at",
          picked.isEmpty && unknown.exitCode != 0 && unknown.result == .refused)
    let second = attemptHandoffNamed(
        current: onA, loaded: switchFleetReading([onA, best]),
        inputs: HandoffInputs(quarantineIn: emptyDir), notes: [],
        named: { _ in .refusal("another head holds this conversation", notes: []) }, now: base)
    check("a refusal from the named path (a second head) reaches the person unchanged",
          second.result == .refused && second.message == "another head holds this conversation")

    // MARK: - the older window's pick serves the model THIS session runs, not the fleet default

    func fableAcct(_ id: String, fable: Double) -> Snapshot.Account {
        var a = acct(id)
        a.modelRemaining = fable
        a.modelWindowName = "fable"
        a.modelResetsAt = base.addingTimeInterval(90 * 3600)
        return a
    }
    var sonnetFleet = LaunchPolicy()
    sonnetFleet.model = "sonnet"
    func reading(pin: String? = nil, running: String? = nil) -> SupervisedSession {
        SupervisedSession(accountID: "A", contextTokens: 1, updatedAt: base, sessionModel: pin,
                          runningModel: running)
    }
    check("the session's pin leads the fleet default, as it does in the supervisor",
          handoffNamedPrimaryModel(reading: reading(pin: "fable"), fleet: sonnetFleet,
                                   providerID: "claude") == "fable")
    check("…the model its child runs is next",
          handoffNamedPrimaryModel(reading: reading(running: "fable"), fleet: sonnetFleet,
                                   providerID: "claude") == "fable")
    check("…and with neither published the fleet default is what is left",
          handoffNamedPrimaryModel(reading: reading(), fleet: sonnetFleet, providerID: "claude") == "sonnet"
              && handoffNamedPrimaryModel(reading: nil, fleet: sonnetFleet, providerID: "claude") == "sonnet")
    check("a flag in the model's place is not a model",
          handoffNamedPrimaryModel(reading: reading(running: "--fallback-model"), fleet: sonnetFleet,
                                   providerID: "claude") == "sonnet")
    let noFable = fableAcct("B", fable: 0)
    let fableFleet = [onA, noFable]
    let sessionModel = handoffNamedPrimaryModel(reading: reading(pin: "fable"), fleet: sonnetFleet,
                                                providerID: "claude")
    _ = fallback(fableFleet, primaryModel: sessionModel, picked: &picked)
    check("a session on fable is not queued onto an account whose fable window is empty",
          picked.isEmpty)
    _ = fallback(fableFleet, primaryModel: "sonnet", picked: &picked)
    check("…which the fleet default alone would have done (the premise of the check above)",
          picked == ["B"])
    check("…and the supervisor, given the same model, makes the same choice",
          { () -> Bool in
              let made = fresh()
              var state = made.0
              var watcher = idleWatcher("handoff-model-agree")
              return tick(&state, &watcher, request: made.1, accounts: fableFleet,
                          primaryModel: "fable", now: base).plan == nil
          }())
}
