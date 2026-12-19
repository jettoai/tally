import Foundation

// The shared send address (SendAddressPublish.swift, SessionSendBridge.swift) from the Swift side:
// the `--target` and `--json` grammar, the failure sample the whole package exists for (two windows in
// one checkout), what each refusal is called and exits with, and the sidecar a supervisor publishes.
// The decisions themselves are asserted in rust/crates/session-send/tests; what is asserted here is
// that this side asks the crate the right question and acts on its answer.
//
// Pure except for the temp directory the sidecar checks write to; the roster is written by hand.

func runSendAddressChecks() {
    let repo = "/Users/a/workspace/repo"
    func window(_ pid: Int, supervisor: Int, address: String?, provider: String = "claude",
                state: String = "idle", dir: String = repo) -> SessionProjectCandidate {
        SessionProjectCandidate(pid: pid, directory: dir, provider: provider, state: state,
                                address: address, supervisorPid: supervisor)
    }
    /// THE FAILURE SAMPLE: two Claude windows in one checkout, which the old path told apart by
    /// nothing a caller could name and a knock script recorded as "no window".
    let two = [window(1_001, supervisor: 1_000, address: "t7"),
               window(2_001, supervisor: 2_000, address: "t8", state: "working")]
    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("tally-sendaddress-\(getpid())-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    let empty = scratch.appendingPathComponent("supervisor-state")
    try? FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)

    func refusal(_ resolution: SessionTargetResolution) -> SendRefusal? {
        if case .refused(let r) = resolution { return r }
        return nil
    }

    // MARK: - The grammar

    check("--target takes an address and --json is a flag",
          sessionSendIntent(["--target", "t7", "--json", "hi"])
              == SessionSendIntent(text: "hi", target: "t7", json: true))
    check("--target is an alternative to --session and --project, never beside them",
          sessionSendIntent(["--target", "t7", "--session", "412"]) == nil
              && sessionSendIntent(["--target", "t7", "--project", repo]) == nil
              && sessionSendIntent(["--project", repo, "--target", "t7"]) == nil)
    check("a --target that is not an address is a usage error, not a lookup",
          sessionSendIntent(["--target", "7"]) == nil && sessionSendIntent(["--target", "T7"]) == nil
              && sessionSendIntent(["--target", "t0"]) == nil && sessionSendIntent(["--target"]) == nil
              && sessionSendIntent(["--target", "t7", "--target", "t8"]) == nil)
    check("--provider still needs a --project to narrow, with or without a target",
          sessionSendIntent(["--target", "t7", "--provider", "claude"]) == nil)
    check("`tally message` takes --target and --json the same way",
          messageAddressRequest(["claude", "--target", "t8", "--json", "hi"])?.intent
              == SessionSendIntent(text: "", target: "t8", json: true))
    check("`tally session model` refuses --target rather than dropping it",
          sessionModelAsk(["--target", "t7", "opus"]) == nil)

    // MARK: - Two windows in one checkout

    let ambiguous = resolveSessionTarget(SessionSendIntent(text: "", project: repo), sessions: two)
    check("a checkout with two windows is refused as ambiguous, with its own exit code",
          refusal(ambiguous)?.kind == .ambiguousTarget && refusal(ambiguous)?.exitCode == 8)
    check("…listing both addresses so the caller can pick one",
          refusal(ambiguous)?.candidates.map(\.address) == ["t7", "t8"]
              && refusal(ambiguous)?.message.contains("t7, pid 1001") == true
              && refusal(ambiguous)?.message.contains("--target <address>") == true)
    let reported = captureSendOutput {
        reportSendRefusal(refusal(ambiguous)!, json: true, transport: "type")
    }
    check("the command ends with that exit code, and --json prints the document instead of a sentence",
          reported.rc == 8 && reported.out.contains("\"kind\":\"ambiguous_target\"")
              && reported.warnings.isEmpty)
    check("…while the sentence goes to stderr when --json was not asked for",
          captureSendOutput { reportSendRefusal(refusal(ambiguous)!, json: false, transport: "type") }
              .warnings.count == 1)
    check("…and nothing is addressed, so nothing can be sent to either window",
          { if case .addressed = ambiguous { return false } else { return true } }())
    let none = resolveSessionTarget(SessionSendIntent(text: "", project: "/Users/a/workspace/other"),
                                    sessions: two)
    check("a checkout with no window is not_found, which is not the ambiguous answer",
          refusal(none)?.kind == .notFound && refusal(none)?.exitCode == 3
              && refusal(none)?.exitCode != refusal(ambiguous)?.exitCode)
    check("the old resolution still refuses ambiguity, in the same sentence",
          resolveSessionProject(SessionSendIntent(text: "", project: repo), sessions: two)
              == .refused(refusal(ambiguous)?.message ?? ""))

    // MARK: - One window by its address

    // A window with no pin-capable sidecar (nothing published in `empty`) is refused rather than reached
    // by its bare pid, which is what this loop used to assert; the refusal still names only that window.
    // That a published window resolves to a pinned intent is asserted in exactsendchecks.swift.
    for (address, supervisor) in [("t7", 1000), ("t8", 2000)] {
        let resolved = resolveSessionTarget(SessionSendIntent(text: "x", target: address), sessions: two,
                                            requiredProvider: "claude", dir: empty)
        check("--target \(address) with no way to pin it is refused as unsupported, naming only its own window",
              refusal(resolved)?.kind == .unsupportedTransport
                  && refusal(resolved)?.candidates.map(\.supervisorPid) == [supervisor])
    }
    check("an address nobody holds is not_found",
          refusal(resolveSessionTarget(SessionSendIntent(text: "", target: "t9"), sessions: two))?.kind
              == .notFound)
    let mixed = two + [window(3_001, supervisor: 3_000, address: "t9", provider: "codex")]
    check("an address of the other provider is refused by kind",
          refusal(resolveSessionTarget(SessionSendIntent(text: "", target: "t9"), sessions: mixed,
                                       requiredProvider: "claude"))?.kind == .providerMismatch)
    let sleeping = [window(0, supervisor: 4_000, address: "t3", state: "sleeping")]
    let asleep = refusal(resolveSessionTarget(SessionSendIntent(text: "", target: "t3"),
                                              sessions: sleeping, requiredProvider: "claude"))
    check("a sleeping window at an exact address gets the sleep sentence, nothing queued",
          asleep?.kind == .asleep && asleep?.message == sleepingWindowRefusal + " Nothing was queued."
              && asleep?.exitCode == 3)

    // MARK: - H2: a supervisor that cannot check a pin is never reached by its pid

    // A scratch root of its own: the address counter sits beside the state directory, and the publish
    // checks below count from t1 in `scratch`.
    let h2Root = FileManager.default.temporaryDirectory
        .appendingPathComponent("tally-sendaddress-h2-\(getpid())-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: h2Root) }
    let h2 = h2Root.appendingPathComponent("supervisor-state")
    let old = resolverFixture(dir: h2, supervisor: 7_100, child: 7_101, checkout: "/work/old", exact: false)
    let modern = resolverFixture(dir: h2, supervisor: 7_200, child: 7_201, checkout: "/work/new")
    let h2Roster = [old.row, modern.row]
    for (label, asked) in [("--target", SessionSendIntent(text: "x", target: old.row.address)),
                           ("--project", SessionSendIntent(text: "x", project: "/work/old"))] {
        let refused = refusal(resolveSessionTarget(asked, sessions: h2Roster, dir: h2))
        check("H2 \(label): a sidecar with no exact claim is unsupported_transport (exit 3) and names only that window",
              refused?.kind == .unsupportedTransport && refused?.exitCode == 3
                  && refused?.candidates.map(\.supervisorPid) == [7_100])
    }
    let h2Slots = (try? FileManager.default.contentsOfDirectory(atPath: sessionInputDir.path))?
        .filter { $0.hasPrefix("7100") } ?? []
    check("H2: …and neither the plain nor the exact request slot of that window exists", h2Slots.isEmpty)
    let h2Look = windowSupervisor(address: old.row.address ?? "", sessions: h2Roster, dir: h2)
    check("H2: the same window still resolves for a look (read, attach), by its own supervisor key",
          h2Look.refusal == nil && h2Look.window?.supervisorPid() == 7_100
              && h2Look.window?.supervisorStart() == "S7100")
    let one = resolverFixture(dir: h2, supervisor: 7_300, child: 7_301, checkout: "/work/a/repo")
    let other = resolverFixture(dir: h2, supervisor: 7_400, child: 7_401, checkout: "/work/b/repo")
    let sameName = refusal(resolveSessionTarget(SessionSendIntent(text: "x", project: "repo"),
                                                sessions: [one.row, other.row], dir: h2))
    check("H2: two checkouts of one name are refused (exit 8) and both are listed",
          sameName?.kind == .ambiguousTarget && sameName?.exitCode == 8 && sameName?.candidates.count == 2)
    if case .addressed(let spent, let reported) = resolveSessionTarget(
        SessionSendIntent(text: "x", project: "/work/b/repo"), sessions: [one.row, other.row], dir: h2) {
        check("H2: the explicit worktree path picks only that window",
              spent.session == "7400" && reported?.address == other.binding.address)
    } else {
        check("H2: the explicit worktree path picks only that window", false)
    }

    // MARK: - The result document

    let refused = captureSendOutput { printSendRefusal(refusal(ambiguous)!, transport: "type"); return 0 }
    let doc = (try? JSONSerialization.jsonObject(with: Data(refused.out.utf8))) as? [String: Any]
    let error = doc?["error"] as? [String: Any]
    check("--json on the ambiguous sample prints error.kind ambiguous_target with both addresses",
          error?["kind"] as? String == "ambiguous_target"
              && (error?["candidates"] as? [[String: Any]])?.compactMap { $0["address"] as? String }
              == ["t7", "t8"]
              && doc?["schemaVersion"] as? Int == 1)
    check("…and reports nothing sent, no receipt, completion not requested",
          (doc?["transport"] as? [String: Any])?["state"] as? String == "not_sent"
              && (doc?["receipt"] as? [String: Any])?["state"] as? String == "none"
              && (doc?["completion"] as? [String: Any])?["state"] as? String == "not_requested")

    func sent(provider: String, outcome: String?, seen: Bool) -> [String: Any]? {
        let trace = SessionLineTrace()
        let r = captureSendOutput {
            let sent = sendDocument(transport: "type", target: nil, trace: trace, provider: { provider },
                                    nativePromptSeen: { seen },
                                    run: {
                                        if let outcome {
                                            return reportLineEnding(.answered(SessionInputResult(epoch: 0, outcome: outcome, detail: nil)),
                                                                    sessionKey: "4242", trace: trace)
                                        }
                                        trace.end = .leftQueued
                                        return 0
                                    })
            print(sent.document)
            return sent.rc
        }
        return (try? JSONSerialization.jsonObject(with: Data(r.out.utf8))) as? [String: Any]
    }
    func receipt(_ d: [String: Any]?) -> String? { (d?["receipt"] as? [String: Any])?["state"] as? String }
    check("a Codex line whose own prompt was read back is received",
          receipt(sent(provider: "codex", outcome: "submitted", seen: true)) == "received")
    check("a Claude line typed and submitted is unconfirmed, whatever the transport said",
          receipt(sent(provider: "claude", outcome: "submitted", seen: true)) == "unconfirmed")
    check("a queued Codex line has no receipt yet, and its `written` is unknown (the caller left; S4)",
          receipt(sent(provider: "codex", outcome: nil, seen: false)) == "unconfirmed"
              && (sent(provider: "codex", outcome: nil, seen: false)?["transport"] as? [String: Any])?["written"] as? String == "unknown")
    check("--json holds the sentence back: stdout is the document alone",
          sent(provider: "claude", outcome: nil, seen: false) != nil)
    // The kind of a refusal is the one its exit named, not one read back from an exit code (S6).
    for (kind, name, code) in [(FfiSendError.targetUnavailable, "target_unavailable", Int32(3)), (.staleTarget, "stale_target", 4),
                               (.targetBusy, "target_busy", 3), (.dialogOpen, "dialog_open", 6),
                               (.unsupportedTransport, "unsupported_transport", 7), (.usage, "usage", 2), (.asleep, "asleep", 3)] {
        let trace = SessionLineTrace()
        let r = captureSendOutput {
            let sent = sendDocument(transport: "type", target: nil, trace: trace, provider: { "claude" },
                                    nativePromptSeen: { false }, run: { refuseLine(trace, kind, "refused", exitCode: code) })
            print(sent.document)
            return sent.rc
        }
        let d = (try? JSONSerialization.jsonObject(with: Data(r.out.utf8))) as? [String: Any]
        check("a send refused as \(name) is reported as that kind, nothing written, and keeps exit \(code)",
              (d?["error"] as? [String: Any])?["kind"] as? String == name && r.rc == code
                  && (d?["transport"] as? [String: Any])?["written"] as? String == "nothing")
    }
    // S5: the message is the sentence of THIS ending, not a joined heap of everything the run warned.
    let noisyTrace = SessionLineTrace()
    let noisy = captureSendOutput {
        let sent = sendDocument(transport: "type", target: nil, trace: noisyTrace, provider: { "claude" },
                                nativePromptSeen: { false },
                                run: { warn("your Tally is out of date"); return refuseLine(noisyTrace, .dialogOpen, "the dialog sentence", exitCode: 6) })
        print(sent.document)
        return sent.rc
    }
    check("S5 real document: \(noisy.out)", noisy.out.contains("\"kind\":\"dialog_open\"") && noisy.out.contains("\"written\":\"nothing\""))
    check("a warning from earlier in the run never reaches error.message (S5), and still reaches stderr",
          noisy.out.contains("\"message\":\"the dialog sentence\"") && !noisy.out.contains("out of date")
              && noisy.warnings.contains("your Tally is out of date"))
    let typedTrace = SessionLineTrace()
    let typed = captureSendOutput {
        let sent = sendDocument(transport: "type", target: nil, trace: typedTrace, provider: { "codex" },
                                nativePromptSeen: { false }, run: {
            typedTrace.end = .wroteThenFailed(state: "unconfirmed-input", written: .whole, kind: .targetUnavailable,
                                              message: "unconfirmed: the line was typed")
            return 3
        })
        print(sent.document)
        return sent.rc
    }
    let typedDoc = (try? JSONSerialization.jsonObject(with: Data(typed.out.utf8))) as? [String: Any]
    check("a line typed whose prompt never showed up is sent and unconfirmed, not a send that never left",
          typed.rc == 3 && (typedDoc?["error"] as? [String: Any])?["message"] as? String == "unconfirmed: the line was typed"
              && (typedDoc?["transport"] as? [String: Any])?["state"] as? String == "unconfirmed-input"
              && (typedDoc?["transport"] as? [String: Any])?["written"] as? String == "whole"
              && receipt(typedDoc) == "unconfirmed")
    // The plain `tally type --json` entry (runTypedSendAsJson), with the queueing replaced by an answer.
    func typedAnswer(_ outcome: String, flag: Bool?, written: String? = nil)
        -> (rc: Int32, transport: String?, receipt: String?, hasError: Bool, written: String?) {
        let intent = SessionSendIntent(text: "do it", target: nil, json: true)
        let r = captureSendOutput {
            runTypedSendAsJson(intent, target: nil, requiredProvider: nil, queue: { trace in
                var answered = SessionInputResult(epoch: 0, outcome: outcome, detail: "errno 5")
                answered.writeMayHaveOccurred = flag
                answered.written = written
                return reportLineEnding(.answered(answered), sessionKey: "4242", trace: trace) == 0 ? 0 : 3
            })
        }
        let d = (try? JSONSerialization.jsonObject(with: Data(r.out.utf8))) as? [String: Any]
        return (r.rc, (d?["transport"] as? [String: Any])?["state"] as? String, receipt(d), !(d?["error"] is NSNull),
                (d?["transport"] as? [String: Any])?["written"] as? String)
    }
    let partialTyped = typedAnswer("failed-tty", flag: true)
    check("--json: a failed-tty line the terminal may hold part of is sent and unconfirmed, not not_sent (exit 3 kept), written partial, reason kept",
          partialTyped.rc == 3 && partialTyped.transport == "failed-tty" && partialTyped.receipt == "unconfirmed"
              && partialTyped.hasError && partialTyped.written == "partial")
    let cleanTyped = typedAnswer("failed-tty", flag: nil, written: "nothing")
    check("--json CONTROL: a failed-tty line the supervisor says wrote nothing stays not_sent with its error",
          cleanTyped.rc == 3 && cleanTyped.transport == "not_sent" && cleanTyped.receipt == "none" && cleanTyped.hasError
              && cleanTyped.written == "nothing")
    let oldSupervisor = typedAnswer("failed-tty", flag: nil)
    check("--json: a failed-tty line from a supervisor that predates `written`, with no flag, is unknown and unconfirmed, never not_sent",
          oldSupervisor.transport == "unconfirmed" && oldSupervisor.written == "unknown" && oldSupervisor.receipt == "unconfirmed")
    // Rust's reading (`Written::from_supervisor`): an answer that predates `written` and says nothing was
    // typed while carrying the flag that proves a byte went out contradicts itself, so it is unknown.
    check("--json CONTROL: an unconfirmed line is still sent and unconfirmed, and a flag on a refusal that says nothing was typed makes it unknown",
          typedAnswer("unconfirmed-input", flag: nil, written: "whole").transport == "unconfirmed-input"
              && typedAnswer("unconfirmed-input", flag: nil).written == "unknown"
              && typedAnswer("stale-target", flag: true).transport == "unconfirmed"
              && typedAnswer("stale-target", flag: true).written == "unknown"
              && typedAnswer("stale-target", flag: nil).transport == "not_sent"
              && typedAnswer("stale-target", flag: nil).written == "nothing")
    let asleepTrace = NativeWriteTrace()
    let woke = captureSendOutput {
        let sent = sendDocument(transport: "type", target: nil, trace: asleepTrace, provider: { "claude" },
                                nativePromptSeen: { false },
                                run: { refuseLine(asleepTrace, .asleep, sleepingWindowRefusal + " Nothing was queued.") })
        print(sent.document)
        return sent.rc
    }
    check("the asleep kind recorded where the refusal was decided reaches the document, whatever the sentence",
          woke.out.contains("\"kind\":\"asleep\"") && woke.out.contains("Nothing was queued."))

    // MARK: - What a supervisor publishes

    let a = publishSendAddress(pid: "4242", provider: "claude", checkout: repo, phase: "idle",
                               childPid: 77, conversationID: "c1", dir: empty, start: { "S\($0)" })
    check("the first publish allocates an address from the shared counter",
          a?.address == "t1" && readSendAddress(pid: "4242", dir: empty, start: { "S\($0)" }) == a)
    let b = publishSendAddress(pid: "4242", provider: "claude", checkout: repo, phase: "sleeping",
                               childPid: nil, conversationID: nil, dir: empty, start: { "S\($0)" })
    check("sleeping keeps the address and revokes the binding",
          b?.address == "t1" && b?.bindingID != a?.bindingID)
    let c = publishSendAddress(pid: "5151", provider: "codex", checkout: repo, phase: "idle",
                               childPid: 88, conversationID: nil, dir: empty, start: { "S\($0)" })
    check("a Codex window draws from the same counter", c?.address == "t2")
    check("a replaced process (another start time) does not read the old window's address",
          readSendAddress(pid: "4242", dir: empty, start: { _ in "other" }) == nil)
    check("no readable start time means nothing is published and nothing is allocated",
          publishSendAddress(pid: "6262", provider: "claude", checkout: nil, phase: "idle",
                             childPid: nil, conversationID: nil, dir: empty, start: { _ in nil }) == nil)
    check("the sidecar is swept with the rest of a dead supervisor's files",
          supervisorStatePid(ofFile: "4242.send-address-v1.json") == 4242)
    check("a sleeping window advertises no way to send",
          sendCapabilities(asleep: true, supportedActions: ["send"], hasNativeRoute: true).isEmpty
              && sendCapabilities(asleep: false, supportedActions: ["send"], hasNativeRoute: true)
              == ["type", "native_message"]
              && sendCapabilities(asleep: false, supportedActions: [], hasNativeRoute: false).isEmpty)

    // MARK: - The writer publishes it, and the roster lists it

    // This process is the supervisor (the suite's binary is named `tally`, so the presence check
    // reads it as one) and no child, which is all the roster row needs to exist.
    let live = String(getpid())
    let roster = scratch.appendingPathComponent("roster-state")
    try? FileManager.default.createDirectory(at: roster, withIntermediateDirectories: true)
    markSupervisorLive(pid: live, dir: roster)
    let nowhere = "/tmp/tally-sendaddress-none-\(UUID().uuidString.prefix(8))"
    func row() -> StatusReport.Session? {
        sessionReadings(dir: roster, socketDir: nowhere, windowsDir: roster, identity: { _ in (nil, nil) })
            .sessions.first { $0.supervisorPid == Int(getpid()) }
    }
    check("a window that has published nothing is listed without an address",
          row() != nil && row()?.address == nil)
    var writer = SessionStateWriter(pid: live, dir: roster)
    // A child under it (this process's parent), so going to sleep takes something away.
    writer.sync(.idle, reason: nil,
                identity: SessionIdentity(accountID: "claude:test", directory: repo, childPid: Int(getppid())),
                pid: live, dir: roster, now: Date())
    let first = readSendAddress(pid: live, dir: roster)
    check("a state tick publishes the window's address", first != nil)
    check("…and the roster row lists that address and the way to send to it",
          row()?.address == first?.address && row()?.sendCapabilities == ["type"])
    writer.sync(.sleeping, reason: nil, identity: SessionIdentity(accountID: "claude:test", directory: repo),
                pid: live, dir: roster, now: Date().addingTimeInterval(5))
    check("going to sleep keeps the address and withdraws every way to send",
          row()?.address == first?.address && row()?.sendCapabilities == []
              && readSendAddress(pid: live, dir: roster)?.bindingID != first?.bindingID)
    let encoder = JSONEncoder()
    check("the address is a key of the JSON roster",
          (try? encoder.encode(row())).map { String(decoding: $0, as: UTF8.self).contains("\"address\":\"\(first?.address ?? "?")\"") } == true)

    try? FileManager.default.removeItem(at: scratch)
}
