import Foundation

func readerChecks() {
    // A timeout skips one production sample and the next scheduled tick tries again.
    // Exercise that same recovery once without hiding any other failure.
    func nextSampleAfterTimeout(pause: () -> Void = { Thread.sleep(forTimeInterval: std.sampleInterval) }, _ read: () -> Result<String, ProcessCPUWatchReaders.Failure>) -> Result<String, ProcessCPUWatchReaders.Failure> {
        let first = read()
        if case .failure(.timeout) = first {
            print("NOTE  T1 first process-table sample timed out, checking next sample")
            pause()
            return read()
        }
        return first
    }
    var calls = 0
    let recovered = nextSampleAfterTimeout(pause: {}) {
        calls += 1
        return calls == 1 ? .failure(.timeout) : .success("next sample")
    }
    if case .success("next sample") = recovered { expect(calls == 2, "T1 retries a timed-out sample once") }
    else { expect(false, "T1 retries a timed-out sample once") }
    calls = 0
    let timedOut = nextSampleAfterTimeout(pause: {}) { calls += 1; return .failure(.timeout) }
    if case .failure(.timeout) = timedOut { expect(calls == 2, "T1 repeated timeout remains a failure") }
    else { expect(false, "T1 repeated timeout remains a failure") }
    calls = 0
    let failed = nextSampleAfterTimeout(pause: {}) { calls += 1; return .failure(.spawn) }
    if case .failure(.spawn) = failed { expect(calls == 1, "T1 other failures are not retried") }
    else { expect(false, "T1 other failures are not retried") }

    // A child that keeps the pipe open after partial output must not hold the caller
    // or allow the next tick to spawn another one while the first is still alive.
    let slowStart = Date()
    let slow = ProcessCPUWatchReaders.readTable(timeout: 0.1, executable: "/bin/sh",
        arguments: ["-c", "trap '' TERM; printf partial; sleep 1"])
    if case .failure(.timeout) = slow { expect(Date().timeIntervalSince(slowStart) < 0.8, "T1 slow child returns within the deadline") }
    else { expect(false, "T1 slow child returns within the deadline") }
    let overlap = ProcessCPUWatchReaders.readTable(timeout: 0.1, executable: "/bin/sh", arguments: ["-c", "printf unexpected"])
    if case .failure(.timeout) = overlap { expect(true, "T1 does not overlap a still-running reader") }
    else { expect(false, "T1 does not overlap a still-running reader") }
    Thread.sleep(forTimeInterval: 1.2)
    let afterSlow = ProcessCPUWatchReaders.readTable(timeout: 2, executable: "/bin/sh", arguments: ["-c", "printf recovered"])
    if case .success("recovered") = afterSlow { expect(true, "T1 resumes when the previous reader exits") }
    else { expect(false, "T1 resumes when the previous reader exits") }
    let missingReader = ProcessCPUWatchReaders.readTable(timeout: 2, executable: "/no-such-tally-test-reader", arguments: [])
    if case .failure(.spawn) = missingReader { expect(true, "T1 spawn failure releases the reader gate") }
    else { expect(false, "T1 spawn failure releases the reader gate") }
    let emptyReader = ProcessCPUWatchReaders.readTable(timeout: 2, executable: "/bin/sh", arguments: ["-c", "true"])
    if case .failure(.empty) = emptyReader { expect(true, "T1 empty output is a failure after spawn failure") }
    else { expect(false, "T1 empty output is a failure after spawn failure") }
    let partialReader = ProcessCPUWatchReaders.readTable(timeout: 2, executable: "/bin/sh", arguments: ["-c", "printf partial; exit 1"])
    if case .failure(.empty) = partialReader { expect(true, "T1 discards a partial table on nonzero exit") }
    else { expect(false, "T1 discards a partial table on nonzero exit") }

    // The real tool on this machine, through the real reader.
    switch nextSampleAfterTimeout({ ProcessCPUWatchReaders.table() }) {
    case .failure(let reason):
        expect(false, "T1 the reader ran /bin/ps (failed: \(reason.rawValue))")
    case .success(let text):
        let real = W.parse(text, now: t0)
        let lines = text.split(whereSeparator: \.isNewline).count
        expect(real.count > 50 && real.count * 100 >= lines * 98, "T1 real ps: \(real.count) of \(lines) rows parsed")
        expect(real.contains { $0.pid == 1 && $0.path == "/sbin/launchd" }, "T1 real ps: launchd (root) is read with its CPU time")
        expect(real.contains { $0.pid == 1 && $0.cpuSeconds > 0 }, "T1 real ps: a root process's cputime is non-zero")
    }
}
