import Foundation

/// THE ONE READING THE ONE-PROCESS CPU WATCH TAKES (B-4496): the machine's process table with each
/// process's cumulative CPU time. Foundation only, so tests/processcpu runs it for real.
///
/// WHY `/bin/ps` AND NOT LIBPROC, which every other reader here prefers. `proc_pid_rusage` answers
/// -1 for another user's process: on 2026-11-13, 226 of 1388 pids on this Mac, fseventsd among them,
/// and fseventsd was the process that held a core for an hour. `/bin/ps` is setuid root and sees all
/// of them. One run costs about 0.07 s of wall clock and 0.04 s of CPU, once a minute.
enum ProcessCPUWatchReaders {
    enum Failure: String, Error {
        /// `ps` could not be started.
        case spawn
        /// `ps` did not finish in time, or an earlier read is still completing.
        case timeout
        /// `ps` returned no usable table, including partial output on error.
        case empty
    }

    private static let gate = DispatchSemaphore(value: 1)

    // Every mutable field is accessed under lock by the reader and its timeout handler.
    private final class Answer: @unchecked Sendable {
        let lock = NSLock()
        var value: Result<String, Failure>?
        var process: Process?
        var expired = false
    }

    /// A stuck setuid ps may reject signals. Keep its drain on a worker and hold the
    /// gate until it really exits, so timeout never blocks this caller or starts another.
    static func table(timeout: TimeInterval = 5) -> Result<String, Failure> {
        readTable(timeout: timeout, executable: "/bin/ps", arguments: ["-A", "-o", "pid=,etime=,cputime=,comm="])
    }

    static func readTable(timeout: TimeInterval, executable: String, arguments: [String]) -> Result<String, Failure> {
        guard gate.wait(timeout: .now()) == .success else { return .failure(.timeout) }
        let done = DispatchSemaphore(value: 0)
        let answer = Answer()
        DispatchQueue.global(qos: .utility).async {
            defer {
                gate.signal()
                done.signal()
            }
            let ps = Process()
            ps.executableURL = URL(fileURLWithPath: executable)
            ps.arguments = arguments
            var environment = ProcessInfo.processInfo.environment
            environment["LC_ALL"] = "C"
            ps.environment = environment
            let pipe = Pipe()
            ps.standardOutput = pipe
            ps.standardError = FileHandle.nullDevice
            guard (try? ps.run()) != nil else {
                answer.lock.lock(); answer.value = .failure(.spawn); answer.lock.unlock()
                return
            }
            answer.lock.lock()
            answer.process = ps
            if answer.expired && ps.isRunning { ps.terminate() }
            answer.lock.unlock()
            // Drain before wait because the process table can exceed a pipe buffer.
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            ps.waitUntilExit()
            let value: Result<String, Failure>
            if ps.terminationReason == .uncaughtSignal { value = .failure(.timeout) }
            else if ps.terminationStatus == 0, let text = String(data: data, encoding: .utf8), !text.isEmpty { value = .success(text) }
            else { value = .failure(.empty) }
            answer.lock.lock(); answer.process = nil; answer.value = value; answer.lock.unlock()
        }
        guard done.wait(timeout: .now() + timeout) == .success else {
            // Termination is best-effort: setuid ps may reject the signal. Never wait
            // for it on the caller, and keep the gate until the worker really exits.
            answer.lock.lock(); answer.expired = true; answer.lock.unlock()
            DispatchQueue.global(qos: .utility).async {
                answer.lock.lock(); defer { answer.lock.unlock() }
                if let ps = answer.process, ps.isRunning { ps.terminate() }
            }
            return .failure(.timeout)
        }
        answer.lock.lock(); defer { answer.lock.unlock() }
        return answer.value ?? .failure(.spawn)
    }
}
