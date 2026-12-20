import Foundation

// B-1706: a `tally session clear` (and `tally start`) open new windows with the project's declared
// default provider (TallyCLI/ProviderReopen.swift). The rule, the landing that carries it, and the
// tick's answer.

func runProviderReopenChecks() {
    let yes: (String) -> Bool = { _ in true }
    let no: (String) -> Bool = { _ in false }
    func reopen(_ current: String, _ declared: String?, installed: (String) -> Bool = { _ in true },
                launchable: (String) -> Bool = { _ in true }) -> String? {
        clearReopenProvider(current: current, declared: declared, installed: installed,
                            launchable: { target, _ in launchable(target) })
    }
    check("reopen: a Claude window in a Codex project reopens as Codex", reopen("claude", "codex") == "codex")
    check("reopen: a Claude window in a Claude project keeps its own /clear", reopen("claude", "claude") == nil)
    check("reopen: nothing declared, a Claude window keeps its own /clear", reopen("claude", nil) == nil)
    // 2026-12-19: Codex refuses a typed /clear, so with nothing declared the window reopens as a fresh Codex one.
    check("reopen: nothing declared, a Codex window reopens as a fresh Codex window", reopen("codex", nil) == "codex")
    check("reopen: nothing declared, that Codex reopen still needs an installed, launchable codex",
          reopen("codex", nil, installed: no) == nil && reopen("codex", nil, launchable: no) == nil)
    check("reopen: a Codex window reopens as a fresh Codex window", reopen("codex", "codex") == "codex")
    check("reopen: a Codex window in a Claude project reopens as Claude", reopen("codex", "claude") == "claude")
    check("reopen: a target that is not installed is not offered", reopen("claude", "codex", installed: no) == nil)
    check("reopen: a target with no account to launch on is not offered",
          reopen("claude", "codex", launchable: no) == nil && reopen("codex", "claude", launchable: no) == nil)

    // `--spend-reserve` rides a reopen to the same provider only (#424): the precheck is asked about
    // exactly the argv the exec will run.
    check("R3: a Codex window reopened as Codex keeps --spend-reserve",
          providerReopenArgv(target: "codex", current: "codex", spendReserve: true)
              == ["tally", "codex", "--spend-reserve", "--new"])
    check("R4: a reopen into the other provider leaves --spend-reserve behind",
          providerReopenArgv(target: "codex", current: "claude", spendReserve: true) == ["tally", "codex", "--new"]
              && providerReopenArgv(target: "claude", current: "codex", spendReserve: true)
                  == ["tally", "claude", "--new"])
    check("R4 control: no --spend-reserve, none carried",
          providerReopenArgv(target: "codex", current: "codex", spendReserve: false) == ["tally", "codex", "--new"])
    // Measured 2026-10-13: without `--new` the reopened `tally codex` resumed the directory's last
    // conversation (continue-by-default) instead of opening the empty window a clear asks for.
    check("the reopen execs a NEW window, whatever it carries",
          [("codex", "codex"), ("codex", "claude"), ("claude", "codex")].allSatisfy { pair in
              [true, false].allSatisfy {
                  providerReopenArgv(target: pair.0, current: pair.1, spendReserve: $0).last == "--new"
              }
          })
    func asked(_ current: String, _ declared: String, spend: Bool) -> [String] {
        var calls: [String] = []
        _ = clearReopenProvider(current: current, declared: declared, spendReserve: spend, installed: yes,
                                launchable: { calls.append("\($0):\($1)"); return true })
        return calls
    }
    check("R5: the precheck is asked with the reserve spent only for the same provider",
          asked("codex", "codex", spend: true) == ["codex:true"]
              && asked("claude", "codex", spend: true) == ["codex:false"]
              && asked("codex", "codex", spend: false) == ["codex:false"])

    var targetAsked = 0
    func oldSup(_ version: String?, _ target: String?) -> String? {
        sessionClearReopenUnsupported(supervisorVersion: version,
                                      reopenTarget: { targetAsked += 1; return target }())
    }
    let refused = oldSup("0.85.35", "codex") ?? ""
    check("old supervisor: a clear due to reopen is refused, naming the version, target and way out",
          refused.contains("runs 0.85.35") && refused.contains("as codex")
              && refused.contains("`tally reload --self`") && refused.contains("`tally session clear` again"))
    targetAsked = 0
    check("old supervisor: 0.85.36 and later are let through without reading the target",
          oldSup("0.85.36", "codex") == nil && oldSup("0.86.0", "codex") == nil && oldSup("0.85.100", "codex") == nil
              && targetAsked == 0)
    check("old supervisor: no reopen due (same provider) is let through", oldSup("0.85.35", nil) == nil)
    check("old supervisor: an unreadable version is refused, as --composer-only is",
          (oldSup(nil, "codex") != nil) == (sessionInputComposerOnlyUnsupported(supervisorVersion: nil) != nil)
              && oldSup(nil, "codex")?.contains("does not report its version") == true)

    check("start: nothing declared starts claude", startProviderID(declared: nil, installed: yes) == "claude")
    check("start: claude declared starts claude", startProviderID(declared: "claude", installed: no) == "claude")
    check("start: codex declared and installed starts codex", startProviderID(declared: "codex", installed: yes) == "codex")
    check("start: codex declared but missing starts claude", startProviderID(declared: "codex", installed: no) == "claude")

    // MARK: - The landing

    let t0 = Date(timeIntervalSince1970: 1_786_571_200)
    func request(_ offset: TimeInterval = 0, text: String = windowClearCommand,
                 intent: String? = sessionClearIntent) -> SessionInputRequest {
        SessionInputRequest(epoch: Int(t0.addingTimeInterval(offset).timeIntervalSince1970 * 1000),
                            text: text, waitSeconds: 6, intent: intent)
    }
    let account = Snapshot.Account(id: "B", provider: "claude", label: "Claude 2", launchHome: "/tmp/B",
                                   sessionRemaining: 80, weeklyRemaining: 80, modelRemaining: 80,
                                   sessionResetsAt: nil, weeklyResetsAt: nil, modelResetsAt: nil,
                                   modelWindowName: nil, resetCreditsAvailable: nil, isStale: false,
                                   error: nil)
    var typed: [String] = []
    var boundaryAsked = 0, reopenAsked = 0
    func land(_ request: SessionInputRequest, state: SupervisedState = .idle, target: String?,
              draft: SessionInputDraftGuard = .none) -> SessionInputLanding {
        typed = []; boundaryAsked = 0; reopenAsked = 0
        return landSessionInput(request, sessionKey: "9501", state: state, draft: draft,
                                agents: { _ in 2 },
                                boundary: { boundaryAsked += 1; return account },
                                reopen: { reopenAsked += 1; return target },
                                inject: { text, _ in typed.append(text); return .done })
    }
    check("landing: a reopen target closes the window without typing and without the account question",
          land(request(), target: "codex") == .reopened("codex", agents: 2) && typed.isEmpty
              && boundaryAsked == 0)
    // B-1706: a guarded clear that is due to reopen used to type /clear, leaving the window on the
    // provider the project no longer uses while the caller was told it was cleared.
    let suspected = sessionInputDraftGuard(dialog: false, suspected: true)
    check("landing: a blocked session due to reopen is held, typing nothing and moving nothing",
          land(request(), state: .blocked, target: "codex") == .reopenHeld("codex", blocked: true)
              && typed.isEmpty && boundaryAsked == 0)
    check("landing: a suspected draft due to reopen is held, typing nothing and moving nothing",
          land(request(), target: "codex", draft: suspected) == .reopenHeld("codex", blocked: false)
              && typed.isEmpty && boundaryAsked == 0)
    check("landing: a suspected draft with no reopen due still types /clear, without the account question",
          land(request(), target: nil, draft: suspected) == .typed(.done, agents: 2)
              && typed == [windowClearCommand] && boundaryAsked == 0)
    check("landing: a held reopen ended no agents", land(request(), target: "codex", draft: suspected).agents == nil)
    check("landing: a plain send of /clear never asks the reopen",
          land(request(intent: nil), target: "codex") == .typed(.done, agents: 2) && reopenAsked == 0)
    check("landing: no reopen target falls through to the account move, as before",
          land(request(), target: nil) == .moved(account, agents: 2) && reopenAsked == 1)

    // MARK: - Through the tick

    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-providerreopen-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    var input = SessionInputState(sessionKey: "9502", servedEpoch: 0, dir: dir)
    try? writeSessionInputRequest(request(), sessionKey: "9502", dir: dir)
    var tickTyped: [String] = []
    let action = applySessionInput(&input, session: .idle, quiet: .quiet, turnEnded: { false },
                                   keyboardIdle: true, relaunchPlanned: false, draftSuspected: false,
                                   waitingOnPerson: false, dir: dir,
                                   log: dir.appendingPathComponent("input.log"),
                                   now: t0.addingTimeInterval(1), agents: { _ in nil },
                                   reopen: { "codex" }) { text, _ in tickTyped.append(text); return .done }
    let receipt = readSessionInputResult(sessionKey: "9502", dir: dir)
    check("tick: a reopen types nothing, leaves the repick alone and hands the provider up",
          tickTyped.isEmpty && action.typed == nil && action.repick == .untouched
              && action.moveTo == nil && action.reopenAs == "codex")
    check("tick: the receipt says reopened-provider and reads as delivered",
          receipt?.outcome == "reopened-provider" && receipt?.delivered == true
              && receipt?.detail == "reopened as codex instead of typing")

    var heldInput = SessionInputState(sessionKey: "9503", servedEpoch: 0, dir: dir)
    try? writeSessionInputRequest(request(), sessionKey: "9503", dir: dir)
    var heldTyped: [String] = []
    let held = applySessionInput(&heldInput, session: .idle, quiet: .quiet, turnEnded: { false },
                                 keyboardIdle: true, relaunchPlanned: false, draftSuspected: true,
                                 waitingOnPerson: false, dir: dir,
                                 log: dir.appendingPathComponent("input.log"),
                                 now: t0.addingTimeInterval(1), agents: { _ in nil },
                                 reopen: { "codex" }) { text, _ in heldTyped.append(text); return .done }
    let heldReceipt = readSessionInputResult(sessionKey: "9503", dir: dir)
    check("tick: a held reopen types nothing and hands nothing up",
          heldTyped.isEmpty && held.typed == nil && held.moveTo == nil && held.reopenAs == nil)
    check("tick: a held reopen is refused, not delivered, and says why and what to run",
          heldReceipt?.outcome == "refused-reopen-held" && heldReceipt?.delivered == false
              && heldReceipt.map { sessionInputExitCode($0) } == 3
              && heldReceipt?.detail?.contains("reopen as codex") == true
              && heldReceipt?.detail?.contains("15 minutes") == true
              && heldReceipt?.detail?.contains("`tally codex --new`") == true)
    check("tick: the blocked wording names the dialog instead",
          sessionClearReopenHeldDetail(provider: "codex", blocked: true).contains("dialog"))

    // MARK: - The wiring no value can be asked about (read off the source, as the suites beside this do)

    let command = (try? String(contentsOfFile: "TallyCLI/SessionInputCommand.swift", encoding: .utf8)) ?? ""
    // Measured 2026-10-13: before this, `tally session clear` in a Codex window was refused by the
    // CLI ("monitoring only ... clear ... controls") and never reached the supervisor that reopens.
    check("wiring: a clear to a Codex session rides the send's capability check, not the control refusal",
          command.contains("if let refusal = sendLineAdmission(pid: sessionKey, dir: supervisorStateDir.path, text: intent.text,")
              && command.contains("isClear: requestIntent == sessionClearIntent,\n                                           clears: sessionCodexClearsProbe {"))
    let reopenSource = (try? String(contentsOfFile: "TallyCLI/ProviderReopen.swift", encoding: .utf8)) ?? ""
    check("wiring: the reopen execs the argv `providerReopenArgv` builds",
          reopenSource.contains("var argv: [UnsafeMutablePointer<CChar>?] = providerReopenArgv(\n"
              + "            target: providerID, current: current, spendReserve: spendReserve,\n"
              + "            carried: reopenCarriedArgs(target: providerID))"))
    check("wiring: the live precheck passes the reserve answer through to the launcher's decision",
          reopenSource.contains("launchable: { providerLaunchable($0, cwd: cwd, spendReserve: $1) }")
              && reopenSource.contains("stdoutIsTTY: isatty(STDOUT_FILENO) == 1, spendReserve: spendReserve,\n")
              && reopenSource.contains("carried: reopenCarriedArgs(target: id))"))
    let supervisorSource = supervisorAllFiles()
    let codexSource = (try? String(contentsOfFile: "TallyCLI/CodexSupervisor.swift", encoding: .utf8)) ?? ""
    // Measured 2026-10-13: a supervisor blocked in waitpid stopped reading the PTY and the Codex
    // child hung in exit; the reopen has to signal and keep pumping.
    check("wiring: the Codex reopen signals the child and keeps pumping rather than blocking on it",
          codexSource.contains("kill(child, SIGTERM)\n                    reopenAs = next")
              && !codexSource.contains("endChildTree(&reaper"))
    // Both supervisors ask about, and exec, the reopen with the launch's own --spend-reserve.
    check("wiring: the Codex monitor carries the launch's --spend-reserve into its reopen",
          codexSource.contains("runCodexSupervised(provider, account: account, args: args, spendReserve: decision.spendReserve, hookReview: hookReview)")
              && codexSource.contains(#"current: "codex", cwd: identity.directory ?? cwd, spendReserve: spendReserve)"#)
              && codexSource.contains(#"execProviderReopen(reopenAs, current: "codex", spendReserve: spendReserve)"#))
    check("wiring: the Claude supervisor carries its --spend-reserve into its reopen",
          supervisorSource.contains("clearReopenTarget(current: provider.id, cwd: cwd, spendReserve: spendReserve)")
              && supervisorSource.contains("execProviderReopen(reopenAs, current: provider.id, spendReserve: spendReserve)"))

    // MARK: - A same-provider reopen keeps the model and the update-menu switch, nothing else (2026-12-19)

    // The shape measured on supervisor 11017's own record (`-m gpt-6.3-astra`), plus every flag that must NOT come back.
    let recorded = ["resume", "019e-thread", "-m", "gpt-6.3-astra", "--effort", "high", "--continue",
                    "-c", "check_for_update_on_startup=false", "-w", "wt"]
    check("carry: a Codex reopen keeps -m and the update-menu switch, and no conversation or worktree flag",
          reopenPassthrough(provider: "codex", args: recorded)
              == ["-m", "gpt-6.3-astra", "-c", "check_for_update_on_startup=false"])
    check("carry: the joined model spelling is kept as one word",
          reopenPassthrough(provider: "codex", args: ["--model=gpt-x", "resume", "t"]) == ["--model=gpt-x"])
    check("carry: a record with no model and no switch carries nothing",
          reopenPassthrough(provider: "codex", args: ["resume", "t", "--continue"]).isEmpty)
    check("carry: Claude carries nothing (it never reopens as itself)",
          reopenPassthrough(provider: "claude", args: ["--model", "x", "--effort", "high"]).isEmpty)
    check("carry: the carried words sit before --new, after --spend-reserve",
          providerReopenArgv(target: "codex", current: "codex", spendReserve: true,
                             carried: ["-m", "gpt-x", "-c", "check_for_update_on_startup=false"])
              == ["tally", "codex", "--spend-reserve", "-m", "gpt-x", "-c", "check_for_update_on_startup=false", "--new"])
    check("carry: an unrelated -c never reaches the record, so it cannot be carried",
          safeLaunchArgs(provider: "codex", ["-c", "model_reasoning_effort=high", "-c", "check_for_update_on_startup=false",
                                             "-c", "check_for_update_on_startup=maybe", "-m", "gpt-x"])
              == ["-c", "check_for_update_on_startup=false", "-m", "gpt-x"])
    // The bytes a real launch record holds (written by the same code the supervisor uses) read back as the carried words.
    let carryDir = FileManager.default.temporaryDirectory.appendingPathComponent("tally-carry-\(getpid())")
    defer { try? FileManager.default.removeItem(at: carryDir) }
    SessionLaunchRecord.current(provider: "codex", args: ["-m", "gpt-6.3-astra", "-c", "check_for_update_on_startup=false",
                                                          "-c", "mcp_servers.x.env.K=secret", "resume", "t-1"], cwd: "/tmp")
        .write(pid: "4242", dir: carryDir)
    let carryBytes = try? Data(contentsOf: sessionLaunchFile(pid: "4242", dir: carryDir))
    check("carry: a launch record on disk reads back as the model and the switch, for Codex",
          carryBytes != nil && reopenCarriedArgs(target: "codex", recordData: carryBytes)
              == ["-m", "gpt-6.3-astra", "-c", "check_for_update_on_startup=false"])
    // The Codex supervisor deletes its `.launch` between the landing's precheck and the exec
    // (`clearCodexSupervisorState`): the exec must still carry what the precheck read.
    var kept: Data? = nil
    let missing = carryDir.appendingPathComponent("absent.launch")
    let firstMiss = keptRecordBytes(&kept, at: missing)
    try? carryBytes?.write(to: missing)
    let afterWrite = keptRecordBytes(&kept, at: missing)
    try? FileManager.default.removeItem(at: missing)
    check("carry: the record read before the sweep is still the one the exec carries",
          firstMiss == nil && afterWrite != nil && afterWrite == carryBytes
              && keptRecordBytes(&kept, at: missing) == carryBytes
              && reopenSource.contains("recordData: keptRecordBytes(&ownLaunchRecordBytes,"))
    check("carry: a record of the other provider, a missing one and a damaged one carry nothing",
          reopenCarriedArgs(target: "claude", recordData: carryBytes).isEmpty
              && reopenCarriedArgs(target: "codex", recordData: nil).isEmpty
              && reopenCarriedArgs(target: "codex", recordData: Data("{not json".utf8)).isEmpty)
}
