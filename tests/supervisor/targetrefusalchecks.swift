import Foundation

// B-5936 package 2: what a selector that names no window is told, and what an addressed dry run
// reports. The words and the decisions are the Rust crate's (rust/crates/session-send/src/refusal.rs,
// listing.rs, with their own tests); what is asserted here is that the CLI asks the crate the right
// question, prints the crate's answer, and holds no wording of its own.

func runTargetRefusalChecks() {
    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("tally-targetrefusal-\(getpid())-\(UUID().uuidString)")
    let dir = scratch.appendingPathComponent("supervisor-state")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scratch) }

    // MARK: - An invalid --target says why (failure sample 2)
    /// The grammar's own answer for a `--target` value, the way `reportSendUsage` asks it.
    func targetProblem(_ args: [String], verb: FfiGrammarVerb = .provider) -> SendRefusal? {
        sendGrammarFault(verb: verb, args: args).targetProblem.map { SendRefusal($0) }
    }

    for bad in ["", "t", "t0", "zz"] {
        let problem = targetProblem(["claude", "--target", bad, "hi"])
        check("--target \(bad.isEmpty ? "''" : bad) is refused with the reason, rc 2, kind usage",
              problem?.kind == .usage && problem?.exitCode == 2
                  && problem?.message.hasPrefix("Invalid --target value \(bad). Use a short address such as t7") == true
                  && problem?.message.hasSuffix("Run tally session list to see the available selectors.") == true)
    }
    check("a valid address or name is not a problem, and text after -- is not a flag",
          ["t7", "tx", "t9x", "crm/claude", "crm/claude#tc"].allSatisfy {
              targetProblem(["claude", "--target", $0, "hi"]) == nil
          } && targetProblem(["hi", "--", "--target", "zz"], verb: .session) == nil
              && targetProblem(["--file", "--target", "hi"], verb: .message) == nil)
    let plain = captureSendOutput { reportSendUsage(["claude", "--target", "zz", "hi"], usage: "USAGE", transport: "type", verb: .provider) }
    check("an invalid --target prints the reason on stderr and exits 2, not the usage text",
          plain.rc == 2 && plain.warnings.first?.hasPrefix("Invalid --target value zz.") == true)
    let json = captureSendOutput {
        reportSendUsage(["claude", "--target", "zz", "--json", "hi"], usage: "USAGE", transport: "native_message", verb: .message)
    }
    let document = (try? JSONSerialization.jsonObject(with: Data(json.out.utf8))) as? [String: Any]
    check("…and under --json one document whose error.kind is usage",
          json.rc == 2 && (document?["error"] as? [String: Any])?["kind"] as? String == "usage"
              && ((document?["error"] as? [String: Any])?["message"] as? String)?.contains("Invalid --target value zz") == true)
    let other = captureSendOutput { reportSendUsage(["claude", "--bogus"], usage: "USAGE", transport: "type", verb: .provider) }
    check("a line wrong in any other way still gets the usage text",
          other.rc == 2 && other.warnings == ["USAGE"])

    // MARK: - A name or an address that lands on the other provider points at the verb that reaches it (sample 1)

    let codex = resolverFixture(dir: dir, supervisor: 5_100, child: 5_101, provider: "codex", checkout: "/work/crm")
    let claude = resolverFixture(dir: dir, supervisor: 5_200, child: 5_201, provider: "claude", checkout: "/work/crm")
    let roster = [codex.row, claude.row]
    func refused(_ target: String, provider: String?, surface: FfiSendSurface) -> SendRefusal? {
        let resolution = resolveSessionTarget(SessionSendIntent(text: "", target: target), sessions: roster,
                                              requiredProvider: provider, dir: dir, surface: surface)
        if case .refused(let r) = resolution { return r }
        return nil
    }
    let named = refused("crm/codex", provider: "claude", surface: .message)
    check("`tally message claude --target crm/codex` is refused rc 3 provider_mismatch and points at tally message codex",
          named?.kind == .providerMismatch && named?.exitCode == 3
              && named?.message == "crm/codex identifies a Codex window. tally message claude sends to Claude windows. "
                  + "Nothing was sent. To reach this window, run tally session list and use its REACH selector with "
                  + "tally message codex \"<text>\".")
    let byAddress = refused(codex.binding.address, provider: "claude", surface: .message)
    check("…and the same for the short address, worded for the verb that was typed",
          byAddress?.kind == .providerMismatch
              && byAddress?.message.hasPrefix("\(codex.binding.address) identifies a Codex window.") == true
              && refused(codex.binding.address, provider: "claude", surface: .type)?.message.contains("Nothing was queued.") == true)
    // The next step the message names works: the selector REACH prints reaches that window.
    let followed = resolveSessionTarget(SessionSendIntent(text: "", target: "crm/codex"), sessions: roster,
                                        requiredProvider: "codex", dir: dir, surface: .type)
    if case .addressed(let spent, _) = followed {
        check("…and `tally type codex` with the same selector is not refused", spent.window != nil)
    } else {
        check("…and `tally type codex` with the same selector is not refused", false)
    }
    let missing = refused("t9x", provider: nil, surface: .type)
    check("a well-formed address nobody holds is rc 3 not_found with the next step",
          missing?.kind == .notFound && missing?.exitCode == 3
              && missing?.message == "No supervised window has the address t9x. Nothing was queued. "
                  + "Run tally session list to find its current name and address.")

    // MARK: - A name two windows share is ambiguous even when one of them sleeps (P2-100218)

    let awake = resolverFixture(dir: dir, supervisor: 6_100, child: 6_101, checkout: "/work/kooai")
    let asleep = resolverFixture(dir: dir, supervisor: 6_200, child: 6_201, checkout: "/work/kooai", state: "sleeping")
    let twins = [asleep.row, awake.row]
    func twinRefusal(_ target: String) -> SendRefusal? {
        if case .refused(let r) = resolveSessionTarget(SessionSendIntent(text: "", target: target), sessions: twins,
                                                       requiredProvider: "claude", dir: dir) { return r }
        return nil
    }
    let bare = twinRefusal("kooai/claude")
    check("the bare name of an awake window and a sleeping twin is refused ambiguous, rc 8, with both rows",
          bare?.kind == .ambiguousTarget && bare?.exitCode == 8 && bare?.candidates.count == 2
              && bare?.message.contains("sleeping") == true && bare?.message.contains("idle") == true)
    check("…and the name with the awake window's address reaches it, the sleeping one is asleep",
          twinRefusal("kooai/claude#\(awake.binding.address)") == nil
              && twinRefusal("kooai/claude#\(asleep.binding.address)")?.kind == .asleep)

    // MARK: - An addressed dry run names its window as `tally session list --json` does (sample 4)

    let twin = resolverFixture(dir: dir, supervisor: 7_100, child: 7_101, checkout: "/work/dry")
    let other2 = resolverFixture(dir: dir, supervisor: 7_200, child: 7_201, checkout: "/work/dry")
    let dryRoster = [twin.row, other2.row]
    guard case .addressed(let spent, _) = resolveSessionTarget(
        SessionSendIntent(text: "", target: other2.binding.address), sessions: dryRoster, dir: dir),
        let window = spent.window?.handle else {
        check("the dry-run fixture resolves", false)
        return
    }
    func listed(self supervisor: UInt32?) -> SendTarget {
        window.listedTarget(candidates: dryRoster.map(\.ffi), selfSupervisor: supervisor)
    }
    check("a short address input comes back as the canonical label with #<address> and the roster's address",
          listed(self: nil).listed?.label == "dry/claude#\(other2.binding.address)"
              && listed(self: nil).address == other2.binding.address)
    check("a window that is not the caller's is not you, a nested agent (no supervisor from the tree) is not you",
          listed(self: nil).listed?.isSelf == false && listed(self: 7_100).listed?.isSelf == false)
    check("the caller's own window is you",
          listed(self: 7_200).listed?.isSelf == true)
    let listJson = (try? JSONSerialization.jsonObject(with: Data(sessionListRender(
        rows: dryRoster.map { FfiListRow(candidate: $0.ffi, worktree: nil, sendCapabilities: ["type"], refusal: nil) },
        selfSupervisorPid: 7_200, stateDir: dir.path, format: .json, census: nil).utf8))) as? [String: Any]
    let listedRow = (listJson?["windows"] as? [[String: Any]])?.first { ($0["supervisorPid"] as? Int) == 7_200 }
    check("…with the values `tally session list --json` gives that window",
          listedRow?["label"] as? String == listed(self: 7_200).listed?.label
              && listedRow?["address"] as? String == listed(self: 7_200).address
              && listedRow?["isSelf"] as? Bool == listed(self: 7_200).listed?.isSelf)

    // The flat document of `tally message --dry-run` carries the three fields at the top level, and
    // nothing connects: a bound socket nobody accepts on stays untouched.
    let socketPath = "/tmp/tally-dry-\(getpid()).sock"
    unlink(socketPath)
    let server = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    socketPath.withCString { source in
        withUnsafeMutableBytes(of: &address.sun_path) {
            $0.copyBytes(from: UnsafeRawBufferPointer(start: source, count: socketPath.utf8.count + 1))
        }
    }
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    check("the dry-run listener is up", bound == 0 && listen(server, 4) == 0)
    defer { close(server); unlink(socketPath) }
    let dry = captureSendOutput {
        deliverClaudeNativeMessage(socket: socketPath, session: "S1", body: .text("hi"), dryRun: true,
                                   listed: listed(self: 7_200))
    }
    let flat = (try? JSONSerialization.jsonObject(with: Data(dry.out.utf8))) as? [String: Any]
    check("an addressed dry run reports label, address and isSelf at the top level and writes nothing",
          dry.rc == 0 && flat?["label"] as? String == "dry/claude#\(other2.binding.address)"
              && flat?["address"] as? String == other2.binding.address && flat?["isSelf"] as? Bool == true
              && flat?["state"] as? String == "dry-run")
    let outside = captureSendOutput {
        deliverClaudeNativeMessage(socket: socketPath, session: "S1", body: .text("hi"), dryRun: true,
                                   listed: listed(self: nil))
    }
    check("…and a window the caller does not run in reports isSelf false, address kept",
          ((try? JSONSerialization.jsonObject(with: Data(outside.out.utf8))) as? [String: Any])?["isSelf"] as? Bool == false)
    var probe = pollfd(fd: server, events: Int16(POLLIN), revents: 0)
    check("…and nothing connected to the window's socket", poll(&probe, 1, 100) == 0)
    let bareDry = captureSendOutput {
        deliverClaudeNativeMessage(socket: socketPath, session: "S1", body: .text("hi"), dryRun: true)
    }
    let bareFlat = (try? JSONSerialization.jsonObject(with: Data(bareDry.out.utf8))) as? [String: Any]
    check("a dry run with no resolved window keeps the document it always had",
          bareFlat?["label"] == nil && bareFlat?["isSelf"] == nil && bareFlat?["state"] as? String == "dry-run")

    // MARK: - The kind of a refusal is the one it was decided with, never read back from its sentence

    let notedTrace = SessionLineTrace()
    let noted = captureSendOutput { refuseLine(notedTrace, .asleep, "any words at all") }
    check("a kind recorded where the refusal is decided reaches the run's report whatever the sentence says",
          noted.rc == 3 && refusedKind(notedTrace.end) == .asleep)
    let silentTrace = SessionLineTrace()
    _ = captureSendOutput { warn("nothing was queued for this one"); return 3 }
    check("…and a refusal that recorded nothing reports no kind (the document then says unknown)", silentTrace.end == nil)

    // The wiring the checks above cannot drive (the verb reads the live roster): the dry run is fed from the
    // resolved window and the roster it was chosen from, and every resolve of the verb says it is a message.
    let verb = (try? String(contentsOfFile: "TallyCLI/MessageVerb.swift", encoding: .utf8)) ?? ""
    check("the message verb resolves for the message surface, three ways, and lists the window it resolved",
          verb.components(separatedBy: "surface: .message").count == 3
              && verb.contains("if request.dryRun, let window = intent.window?.handle")
              && verb.contains("window.listedTarget(candidates: candidates().map(\\.ffi)")
              && verb.contains("selfSupervisor: sessionSelf(me, caller: getpid()")
              && verb.contains("target = listed")
              // the Claude native send and the Codex route (deliverCodexToChosenWindow) both take the window it resolved
              && verb.components(separatedBy: "listed: listed").count == 7)
    let queue = (try? String(contentsOfFile: "TallyCLI/SessionInputCommand.swift", encoding: .utf8)) ?? ""
    let refusedAt = queue.range(of: "sendHonourabilityRefusal(honourability: honourability.ffi)")?.lowerBound
    let queuedAt = queue.range(of: "queuePinnedRequest(")?.lowerBound
    check("a supervisor too old to read a request is refused by the crate's verdict, before anything is queued",
          refusedAt != nil && queuedAt != nil && refusedAt.flatMap { r in queuedAt.map { r < $0 } } == true)

    // A sleeping window refused while its address is looked up notes its kind, so the --json document says asleep.
    // The window the resolver chose, whose supervisor then publishes `sleeping`.
    writeSessionState(SessionStateRecord(state: "sleeping", since: Date(), updatedAt: Date(), accountID: "claude:.claude",
                                         directory: "/work/dry", project: "dry", childPid: 7_201),
                      pid: "7200", dir: dir)
    check("…the sleeping-window refusal is its own answer (asleep), not a generic refusal",
          addressedSessionKey(spent, marker: .trusted(nil), stateDir: dir) == .asleep(sleepingWindowRefusal))

    // MARK: - The CLI holds no selector refusal wording of its own

    let held = ["TallyCLI/SessionSendBridge.swift", "TallyCLI/SessionProjectAddress.swift",
                "TallyCLI/SessionSendVerb.swift", "TallyCLI/SessionAddressLookup.swift"]
        .map { (try? String(contentsOfFile: $0, encoding: .utf8)) ?? "<unreadable>" }
        .joined(separator: "\n")
        .split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        .joined(separator: "\n")
    check("no selector refusal or provider mismatch sentence is built in Swift",
          !held.contains("nothing was queued") && !held.contains("nothing was sent")
              && !held.contains("identifies a") && !held.contains("no supervised")
              && !held.contains("so the name cannot tell") && !held.contains("is a \\(") && !held.contains("changed since it was listed"))

    // MARK: - The CLI holds no native message refusal wording of its own (N01 to N15)

    let nativeHeld = ["TallyCLI/MessageVerb.swift", "TallyCLI/ClaudeNativeMessage.swift", "TallyCLI/NativeMessage.swift"]
        .map { (try? String(contentsOfFile: $0, encoding: .utf8)) ?? "<unreadable>" }
        .joined(separator: "\n")
        .split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        .joined(separator: "\n")
    check("no native message refusal sentence is built in Swift: the three files are readable and hold none of the fragments",
          !nativeHeld.contains("<unreadable>") && nativeHeld.contains("sendNativeSocketEntry")
              && ["Nothing was sent", "Native socket", "not a socket", "must be nonempty", "UTF-8 file",
                  "cannot contain NUL", "target home", "native Codex executable", "could not start", "encoding failed",
                  "stale: the", "conversation changed", "listening on that socket", "no verified", "Delivery is unknown"]
                  .allSatisfy { !nativeHeld.contains($0) })
}
