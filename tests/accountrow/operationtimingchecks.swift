import Foundation

/// The operation timing lines (Tally/Core/AccountOperationTiming.swift): one id rebuilds the path,
/// the stages are measured on one monotonic clock, a stage nobody could time says so, and no line
/// carries anything a caller knows about the account. Expected numbers are written out by hand.
func runOperationTimingChecks() async {
    var failed = 0
    func check(_ name: String, _ condition: Bool) {
        if condition { print("PASS \(name)") } else { failed += 1; print("FAIL \(name)") }
    }
    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [String] = []
        func add(_ line: String) { lock.lock(); all.append(line); lock.unlock() }
        var list: [String] { lock.lock(); defer { lock.unlock() }; return all }
    }
    func field(_ line: String, _ key: String) -> String? {
        line.split(separator: " ").first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) }
    }
    let shape = try! NSRegularExpression(pattern:
        #"^account_operation id=[0-9a-f]{8} provider=(claude|codex|other) op=(update|retry|relogin|remove)( part=read)? stage=[a-z_]+ ms=(\d+|none)( proc=\d+)?( reason=[a-z_]+)?( basis=store)?$"#)
    func isWhitelisted(_ line: String) -> Bool {
        shape.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
    }

    // Claude: queued, then two processes (isolated read, then the legacy fallback), then the row.
    let claude = Lines()
    let origin = ContinuousClock.now
    let trace = AccountOperationTrace(provider: .claude, kind: .update, id: "0a1b2c3d", origin: origin, emit: { claude.add($0) })
    func at(_ ms: Int) -> ContinuousClock.Instant { origin + .milliseconds(ms) }
    trace.mark(.click, at: at(0))
    trace.mark(.enqueue, at: at(3))
    trace.mark(.acquire, at: at(1200))
    let first = trace.nextProcess(), second = trace.nextProcess()
    trace.mark(.processStart, process: first, at: at(1210))
    trace.mark(.processExit, process: first, at: at(5200))
    trace.mark(.processStart, process: second, at: at(5210))
    trace.mark(.processExit, process: second, at: at(9000))
    trace.mark(.rowLanded, at: at(9020))
    let expected = [
        "account_operation id=0a1b2c3d provider=claude op=update stage=click ms=0",
        "account_operation id=0a1b2c3d provider=claude op=update stage=enqueue ms=3",
        "account_operation id=0a1b2c3d provider=claude op=update stage=acquire ms=1200",
        "account_operation id=0a1b2c3d provider=claude op=update stage=process_start ms=1210 proc=1",
        "account_operation id=0a1b2c3d provider=claude op=update stage=process_exit ms=5200 proc=1",
        "account_operation id=0a1b2c3d provider=claude op=update stage=process_start ms=5210 proc=2",
        "account_operation id=0a1b2c3d provider=claude op=update stage=process_exit ms=9000 proc=2",
        "account_operation id=0a1b2c3d provider=claude op=update stage=row_landed ms=9020 basis=store",
    ]
    check("one id rebuilds the queue wait, both spawns and the landing, each on the click's clock", claude.list == expected)
    check("every line is on the field whitelist", claude.list.allSatisfy(isWhitelisted))

    // Codex: the session asks the app-server to stop, the system reports it gone later.
    let codex = Lines()
    let codexTrace = AccountOperationTrace(provider: .codex, kind: .retry, id: "c0dec0de", origin: origin, emit: { codex.add($0) })
    let proc = codexTrace.nextProcess()
    codexTrace.mark(.processStart, process: proc, at: at(40))
    codexTrace.mark(.processClose, process: proc, at: at(900))
    codexTrace.mark(.rowLanded, at: at(910))
    codexTrace.mark(.processExit, process: proc, at: at(2600))
    let close = codex.list.first { $0.contains("stage=process_close") }.flatMap { field($0, "ms") }.flatMap(Int.init)
    let exited = codex.list.first { $0.contains("stage=process_exit") }.flatMap { field($0, "ms") }.flatMap(Int.init)
    check("Codex's real exit is told apart from the close that asked for it (900 then 2600), and lands after the row",
          close == 900 && exited == 2600 && codex.list.last?.contains("stage=process_exit") == true)

    // Terminal hand-off and a failed spawn: missing, never zero.
    let handoff = Lines()
    let handoffTrace = AccountOperationTrace(provider: .claude, kind: .relogin, id: "feedbeef", origin: origin, emit: { handoff.add($0) })
    handoffTrace.missing(.processStart, .terminalHandoff)
    handoffTrace.missing(.processStart, .spawnFailed, process: 1)
    check("a stage with no process of ours is ms=none with its reason, not a number",
          handoff.list == [
            "account_operation id=feedbeef provider=claude op=relogin stage=process_start ms=none reason=terminal_handoff",
            "account_operation id=feedbeef provider=claude op=relogin stage=process_start ms=none proc=1 reason=spawn_failed",
          ] && handoff.list.allSatisfy(isWhitelisted))

    // The read that follows a sign-in shares the id and the clock, and its process numbers go on.
    let sign = Lines()
    let signTrace = AccountOperationTrace(provider: .claude, kind: .relogin, id: "5151a5a5", origin: origin, emit: { sign.add($0) })
    _ = signTrace.nextProcess()
    let read = signTrace.scoped(.read)
    read.mark(.enqueue, process: read.nextProcess(), at: at(70000))
    check("a scoped read keeps the id, says part=read, and numbers its process after the sign-in's",
          sign.list == ["account_operation id=5151a5a5 provider=claude op=relogin part=read stage=enqueue ms=70000 proc=2"]
              && sign.list.allSatisfy(isWhitelisted))

    // The real runner on a real child: fake email, home and token are in what the child prints and in
    // the call, and none of it may reach a line. Exit comes from the reaped child, after its start.
    let email = "someone.private@example.com", home = "/Users/private-person/.claude7", token = "sk-ant-oat01-FAKETOKEN"
    let real = Lines()
    let realTrace = AccountOperationTrace(provider: .claude, kind: .update, emit: { real.add($0) })
    realTrace.mark(.click)
    let output = await AccountOperationTrace.$current.withValue(realTrace) {
        await CLIRunner.run("/bin/echo", arguments: [email, home, token],
                            environment: ["CLAUDE_CONFIG_DIR": home, "SECRET_TOKEN": token], timeout: 10)
    }
    let stages = real.list.compactMap { field($0, "stage") }
    check("CLIRunner marks start then exit on the same id for one process (child printed the fake values)",
          output?.stdout.contains(email) == true && stages == ["click", "process_start", "process_exit"]
              && real.list.compactMap { field($0, "proc") } == ["1", "1"])
    check("no line holds the email, the home or the token, and every line is on the whitelist",
          real.list.allSatisfy { isWhitelisted($0) && !$0.contains("someone") && !$0.contains("private")
              && !$0.contains("claude7") && !$0.contains("sk-ant") && !$0.contains("example.com") })
    let missingRun = Lines()
    let missingTrace = AccountOperationTrace(provider: .claude, kind: .update, emit: { missingRun.add($0) })
    _ = await AccountOperationTrace.$current.withValue(missingTrace) {
        await CLIRunner.run("/nonexistent/\(token)", arguments: [], timeout: 5)
    }
    check("a spawn that fails logs process_start as missing and no exit",
          missingRun.list.count == 1 && missingRun.list[0].contains("stage=process_start ms=none")
              && missingRun.list[0].contains("reason=spawn_failed") && !missingRun.list[0].contains("sk-ant"))


    // Wiring: each measuring point sits where the brief put it (a source lock, as the rest of this suite).
    func source(_ path: String) -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }
    let rows = source("Tally/Stores/UsageStore+AccountRows.swift"), ops = source("Tally/Stores/UsageStore+RowOperations.swift")
    let renew = source("Tally/Stores/RenewLoginStore.swift"), codexClient = source("Tally/Providers/Codex/CodexAppServerClient.swift")
    let runner = source("Tally/Core/RenewLoginRunner.swift"), renewed = source("Tally/Stores/UsageStore+RenewalRead.swift")
    check("a row read clicks, enqueues, fetches under the trace and logs row_landed once the store write and onChange are done",
          rows.contains(".begin(providerID: account.providerID, kind: operation)") && rows.contains("trace?.mark(.enqueue)")
              && rows.contains("AccountOperationTrace.$current.withValue(trace)")
              && rows.contains("publishRowChange()\n        landed = true")
              && rows.contains("defer { if landed { trace?.mark(.rowLanded) }"))
    check("the Claude place is marked inside the gate at the hand-over, the other providers when the executor takes the read",
          ops.contains("if event == .acquired { trace?.mark(.acquire) }") && ops.contains("trace?.mark(.acquire)  // nothing to wait for"))
    check("a sign-in clicks at the entry, marks its Terminal hand-off as missing, and its follow-up read takes the same id",
          renew.contains("AccountOperationTrace.begin(providerID: providerID, kind: .relogin)")
              && renew.contains("trace.missing(.processStart, .terminalHandoff)")
              && renew.contains("readRenewedAccount(accountID, trace: trace.scoped(.read))")
              && renew.contains("environment: environment, trace: trace)") && renewed.contains("readTraces[accountID] = trace")
              && runner.contains("trace?.mark(.acquire)") && runner.contains("trace?.mark(.processExit, process: span)"))
    check("Codex marks close when it asks the app-server to stop and exit from the system's termination report",
          codexClient.contains("process.terminationHandler = { _ in trace?.mark(.processExit, process: span) }")
              && codexClient.contains("trace?.mark(.processClose, process: span)")
              && codexClient.contains("RPCSession(binary: binary, codexHome: codexHome, trace: trace)"))

    print(failed == 0 ? "operation timing: all pass" : "operation timing: \(failed) FAILED")
    if failed > 0 { exit(1) }
}
