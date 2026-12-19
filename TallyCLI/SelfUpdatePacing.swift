import Darwin
import Foundation

// A MACHINE-WIDE PACE ON IDLE SELF-UPDATES (B-5850). Every supervisor reads the installed version
// every two seconds and the app-relaunch watch releases them all on the same tick, so nothing kept
// one update from restarting every session at once: 34 within five seconds on 2026-11-30, taking the
// one-minute load from 33 to 162. A due session now claims a slot in a small shared ledger first; one
// that gets none keeps running as it was and asks again next tick.
//
// Only the idle upgrade is paced. An upgrade folded into a restart something else is already making
// (`selfUpdateFold`) asks nothing, because delaying it would charge that session a second restart.

/// How many idle self-updates may start in any `interval`, across every supervisor on the machine.
struct SelfUpdatePacingConfig: Equatable {
    /// ONE WINDOW AT A TIME (2026-12-07): a batch of four restarted four windows in the same second
    /// on a machine at load 35, and one of them lost Claude Code's two second status handshake with
    /// Herdr (HerdrStatusRecheck.swift). One per 9 s keeps the old throughput (4 per 35 s) without
    /// the same-second burst; the 9 is a claim and its exec being seconds apart.
    var batch = 1
    var interval: TimeInterval = 9

    /// `{"batch": 4, "intervalSeconds": 35}`. A missing or unreadable file, or a missing key, is the
    /// default; both values are clamped.
    static func load(url: URL = selfUpdatePacingConfigURL) -> SelfUpdatePacingConfig {
        struct File: Decodable { var batch: Int?; var intervalSeconds: Double? }
        let file = (try? Data(contentsOf: url))
            .flatMap { try? JSONDecoder().decode(File.self, from: $0) }
        let standard = SelfUpdatePacingConfig()
        return SelfUpdatePacingConfig(
            batch: min(16, max(1, file?.batch ?? standard.batch)),
            interval: min(600, max(5, file?.intervalSeconds ?? standard.interval)))
    }
}

/// A file of its own: the app rewrites `state.json` whole, so a key added there would not survive.
let selfUpdatePacingConfigURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".tally/self-update-pacing.json")

/// The longest unbroken wait for a slot before a session restarts anyway.
let selfUpdatePacingMaxWait: TimeInterval = 20 * 60
/// The span the per-process delays are spread over, so the two ways of restarting without a slot (an
/// unusable ledger, the wait above) do not land every session in the same second.
let selfUpdatePacingSpread: TimeInterval = 300

/// One line of the ledger: `<epoch milliseconds> <pid> <target version>`.
struct SlotClaim: Equatable {
    var at: Date
    var pid: String
    var target: String
}

/// The sliding window. A claim exactly `interval` old still counts, so no closed span of that length
/// holds more than a batch; one further ahead than that is a clock that jumped. A process holds one
/// slot at most: a restart planned and then stood down asks again two seconds later, and must not
/// fill the batch with itself.
func paceSelfUpdate(ledger: [SlotClaim], now: Date, pid: String, target: String,
                    config: SelfUpdatePacingConfig) -> (granted: Bool, ledger: [SlotClaim]) {
    var live = ledger.filter {
        abs(now.timeIntervalSince($0.at)) <= config.interval && $0.pid != pid
    }
    guard live.count < config.batch else { return (false, live) }
    live.append(SlotClaim(at: now, pid: pid, target: target))
    return (true, live)
}

/// A delay in `0 ..< spread` seconds that every process computes the same way for a given pid
/// (FNV-1a; `hashValue` is seeded per process).
func pacingJitter(pid: String, spread: TimeInterval = selfUpdatePacingSpread) -> TimeInterval {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in pid.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
    return TimeInterval(hash % UInt64(max(1, spread)))
}

/// What one attempt at the shared ledger came to; the counts are the claims standing in the window.
enum SlotOutcome: Equatable {
    case granted(Int)
    /// Another process holds the lock this instant.
    case busy
    case full(Int)
    /// The ledger cannot be locked, read or written.
    case unavailable
}

/// One non-blocking claim on `dir`'s ledger, so a tick is never held up. The lock is an `flock`, which
/// the kernel drops with the descriptor: a process that dies holding it blocks nobody, and a lock
/// file left behind is only an empty file. `now` is read once the lock is held, so a caller that
/// passes a live clock gets claims stamped in the order they were made.
func claimSelfUpdateSlot(dir: URL, now: @autoclosure () -> Date, pid: String, target: String,
                         config: SelfUpdatePacingConfig) -> SlotOutcome {
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let lock = open(dir.appendingPathComponent("self-update-slots.lock").path,
                    O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard lock >= 0 else { return .unavailable }
    defer { close(lock) }
    guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
        return errno == EWOULDBLOCK ? .busy : .unavailable
    }
    let file = dir.appendingPathComponent("self-update-slots")
    var raw = Data()
    do {
        raw = try Data(contentsOf: file)
    } catch CocoaError.fileReadNoSuchFile {
    } catch {
        return .unavailable
    }
    // Lines that do not parse are dropped, and gone with the next write.
    let ledger = String(decoding: raw, as: UTF8.self).split(separator: "\n")
        .compactMap { line -> SlotClaim? in
            let fields = line.split(separator: " ")
            guard fields.count == 3, let millis = Double(fields[0]) else { return nil }
            return SlotClaim(at: Date(timeIntervalSince1970: millis / 1000),
                             pid: String(fields[1]), target: String(fields[2]))
        }
    let paced = paceSelfUpdate(ledger: ledger, now: now(), pid: pid, target: target, config: config)
    guard paced.granted else { return .full(paced.ledger.count) }
    let text = paced.ledger.map {
        "\(Int64(($0.at.timeIntervalSince1970 * 1000).rounded(.up))) \($0.pid) \($0.target)\n"
    }.joined()
    do {
        try Data(text.utf8).write(to: file, options: .atomic)
    } catch {
        return .unavailable
    }
    return .granted(paced.ledger.count)
}

/// One supervisor's wait for its slot, held in memory: the exec a grant leads to is what clears it.
struct SelfUpdatePacer: Codable {
    private var target: String?
    private var firstWaitAt = Date.distantPast
    private var lastAskedAt = Date.distantPast
    private var lastEvent = ""

    /// Whether this due tick may restart, and the handoff.log line to write: one each time the answer
    /// changes kind (`waiting`, `granted`, `fallback`, `forced`), not one per tick.
    ///
    /// `allowForce` is false for a routine update, which has no deadline: waiting out the slots is the
    /// only way it ever restarts, so neither the 20 minute `forced` nor the unusable-ledger `fallback`
    /// (a restart without a slot) may release it.
    mutating func admit(target: String, pid: String, now: Date, dir: URL, configURL: URL,
                        allowForce: Bool = true) -> (admit: Bool, line: String?) {
        let config = SelfUpdatePacingConfig.load(url: configURL)
        // Only an unbroken wait counts: a session that was typed into or working in between, or one
        // now aiming at another build, starts again.
        if target != self.target || abs(now.timeIntervalSince(lastAskedAt)) > config.interval {
            (self.target, firstWaitAt, lastEvent) = (target, now, "")
        }
        lastAskedAt = now
        let waited = now.timeIntervalSince(firstWaitAt)
        var event = "waiting"
        var inWindow: Int?
        switch claimSelfUpdateSlot(dir: dir, now: now, pid: pid, target: target, config: config) {
        case .granted(let count): (event, inWindow) = ("granted", count)
        case .full(let count): inWindow = count
        // An unusable ledger: restart once this session's own delay has passed.
        case .unavailable: if allowForce, waited >= pacingJitter(pid: pid) { event = "fallback" }
        case .busy: break
        }
        if event == "waiting", allowForce, waited >= selfUpdatePacingMaxWait + pacingJitter(pid: pid) {
            event = "forced"
        }
        let line = event == lastEvent ? nil
            : "\(ISO8601DateFormatter().string(from: now)) pid=\(pid) self-update-slot=\(event) "
                + "target=\(target) inWindow=\(inWindow.map(String.init) ?? "none") "
                + "batch=\(config.batch) interval=\(Int(config.interval)) waitedS=\(Int(waited))\n"
        lastEvent = event
        return (event != "waiting", line)
    }
}
