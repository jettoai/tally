import Foundation

/// THE USER'S OWN ALERT COMMAND, for sending sustained host load (HostLoadGate.swift) to whatever
/// notification channel they already use. It is the defaults key `HostAlertCommand` in the
/// `ai.jetto.tally` domain, an absolute path to an executable; unset, a raise is only logged.
///
/// Tally runs it directly (no shell) with one argument, "<title>\n<body>", and on top of the app's
/// own environment: TALLY_ALERT_TITLE, TALLY_ALERT_BODY, TALLY_HOST_LOAD1, TALLY_HOST_CORES and
/// TALLY_HOST_OVER_SECONDS. Exit 0 is sent; any other exit, or none within 60 s (it is then ended),
/// is a failure, written down and not retried.
enum HostAlertCommand {
    static let key = "HostAlertCommand"
    static let timeout: TimeInterval = 60

    enum Outcome: Equatable, Sendable {
        /// `unshipped`: a build nobody installed, which sends nothing for the machine's own readings.
        case unset, unshipped, sent, failed(Int32), timedOut

        var text: String {
            switch self {
            case .unset: "unset"
            case .unshipped: "unshipped"
            case .sent: "sent"
            case .failed(let code): "exit \(code)"
            case .timedOut: "timeout"
            }
        }
    }

    /// The configured command, when it is an absolute path to an executable file.
    static func path(_ defaults: UserDefaults) -> String? {
        guard let path = defaults.string(forKey: key), path.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return path
    }

    /// Runs `path` for one raise and waits for it (call it off the main thread). Its output is not
    /// read or kept: a sender's error can carry a webhook URL.
    static func run(_ path: String?, raise: HostLoadRaise,
                    timeout: TimeInterval = timeout) -> Outcome {
        guard let path else { return .unset }
        let added = ["TALLY_ALERT_TITLE": raise.title, "TALLY_ALERT_BODY": raise.body,
                     "TALLY_HOST_LOAD1": String(format: "%.1f", raise.load1),
                     "TALLY_HOST_CORES": String(raise.cores),
                     "TALLY_HOST_OVER_SECONDS": String(raise.overSeconds)]
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["\(raise.title)\n\(raise.body)"]
        process.environment = ProcessInfo.processInfo.environment.merging(added) { _, new in new }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return .failed(-1) }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            // ponytail: ends the command itself, not children it started; a process group kill if a
            // script leaves one behind.
            process.terminate()
            if done.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                done.wait()
            }
            return .timedOut
        }
        return process.terminationStatus == 0 ? .sent : .failed(process.terminationStatus)
    }
}

/// One line for `~/.tally/logs/host-health.log`, in the `key=value` shape of its neighbours.
func hostLoadGateLogLine(_ raise: HostLoadRaise, outcome: HostAlertCommand.Outcome,
                         now: Date = Date()) -> String {
    "\(ISO8601DateFormatter().string(from: now)) host-load-gate=raise "
        + "load1=\(String(format: "%.1f", raise.load1)) cores=\(raise.cores) "
        + "over_s=\(raise.overSeconds) " + (raise.test ? "test=1 " : "")
        + "command=\(outcome.text)\n"
}
