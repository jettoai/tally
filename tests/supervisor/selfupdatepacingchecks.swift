import Foundation

// A MACHINE-WIDE PACE ON IDLE SELF-UPDATES (TallyCLI/SelfUpdatePacing.swift).
//
// THE INCIDENT (2026-11-30, B-5850). One update was installed and 34 sessions fell due within five
// seconds (12:06:44-49Z) and all restarted there, taking the one-minute load from 33 to 162. Six more
// followed over the next hour. The replay below hands those 40 due times to the pacer, each session
// asking every two seconds on a phase of its own, against a real ledger in a temporary directory.

func runSelfUpdatePacingChecks() {
    let files = FileManager.default
    let root = files.temporaryDirectory
        .appendingPathComponent("tally-pacing-\(UUID().uuidString)")
    defer { try? files.removeItem(at: root) }
    func freshDir() -> URL {
        let dir = root.appendingPathComponent(UUID().uuidString)
        try? files.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    let noConfig = root.appendingPathComponent("no-config.json")
    let iso = ISO8601DateFormatter()
    func utc(_ clock: String) -> Date { iso.date(from: "2026-11-30T\(clock)Z")! }

    var due: [Date] = []
    for (second, count) in [(45, 3), (46, 7), (47, 8), (48, 15), (49, 1)] {
        due += Array(repeating: utc("12:06:\(second)"), count: count)
    }
    let burst = due.count
    due += ["12:10:24", "12:11:10", "12:27:50", "13:06:51", "13:06:52", "13:06:54"].map(utc)

    struct Waiter {
        let index: Int
        var next: Date
        var pacer = SelfUpdatePacer()
    }
    /// Every session asks from its due time until it is admitted. `restarted[i]` is session i's.
    func replay(config: URL, seed: UInt64) -> (restarted: [Int: Date], lines: [String]) {
        var state = seed
        func phase() -> TimeInterval {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 40) / Double(1 << 24) * 2
        }
        var waiting = due.enumerated().map {
            Waiter(index: $0.offset, next: $0.element.addingTimeInterval(phase()))
        }
        let dir = freshDir()
        var restarted: [Int: Date] = [:]
        var lines: [String] = []
        while let i = waiting.indices.min(by: { waiting[$0].next < waiting[$1].next }) {
            let now = waiting[i].next
            if now > due[0].addingTimeInterval(4 * 3600) { break }
            let paced = waiting[i].pacer.admit(target: "0.85.133", pid: String(1000 + waiting[i].index),
                                               now: now, dir: dir, configURL: config)
            if let line = paced.line { lines.append(line) }
            if paced.admit {
                restarted[waiting[i].index] = now
                waiting.remove(at: i)
            } else {
                waiting[i].next = now.addingTimeInterval(2)
            }
        }
        return (restarted, lines)
    }
    /// The most restarts any closed span of `span` seconds holds.
    func peak(_ times: [Date], span: TimeInterval) -> Int {
        times.map { start in
            times.filter { $0 >= start && $0.timeIntervalSince(start) <= span }.count
        }.max() ?? 0
    }

    // P1. The incident's due times, over several sets of phases.
    let runs = (1 ... 8).map { replay(config: noConfig, seed: UInt64($0)) }
    check("pacing: the replay holds the incident's 40 due times, 34 of them in five seconds",
          due.count == 40 && burst == 34 && peak(due, span: 4) == 34)
    check("pacing: no closed 60 s span restarts more than 8",
          runs.allSatisfy { peak(Array($0.restarted.values), span: 60) <= 8 })
    check("pacing: all 40 are restarted", runs.allSatisfy { $0.restarted.count == 40 })
    // The two due at 12:10:24 and 12:11:10 find the burst still queued and share its wait.
    let queued = burst + 2
    // One per 9 s, each waiter polling every 2 s with its own phase: at most 9 + 2 + 2 per restart.
    let bound = due[0].addingTimeInterval(Double(queued) * 13 + 2)
    check("pacing: the 34, and the 2 due while they queue, are done within 13 s each",
          runs.allSatisfy { run in
              (0 ..< queued).allSatisfy { run.restarted[$0].map { $0 <= bound } ?? false }
          })
    check("pacing: a session due once the queue is empty restarts on its first ask",
          runs.allSatisfy { run in
              run.restarted[queued].map { $0.timeIntervalSince(due[queued]) < 2 } ?? false
          })
    // The last three are due within three seconds of each other (13:06:51 to :54): one per 9 s now
    // serialises them, and whichever asks first (their phases differ) goes at once.
    check("pacing: the trio due together is serialised, not released in the same second",
          runs.allSatisfy { run in
              let times = ((queued + 1) ..< due.count).compactMap { run.restarted[$0] }.sorted()
              return times.count == 3 && zip(times, times.dropFirst()).allSatisfy {
                  $1.timeIntervalSince($0) >= 9
              } && times[0].timeIntervalSince(due[queued + 1]) < 5
                  && times[2].timeIntervalSince(due[queued + 1]) < 3 * 13
          })
    check("pacing: none of them needed the fallback or the forced restart",
          runs.allSatisfy { run in
              !run.lines.contains { $0.contains("slot=fallback") || $0.contains("slot=forced") }
          })
    check("pacing: one line per change of answer, so at most two per session",
          runs.allSatisfy { $0.lines.count <= 80 })

    // The per-minute table, from the first run.
    func table(_ width: Int) {
        func bucket(_ date: Date) -> Int { Int(date.timeIntervalSince1970) / width * width }
        let before = Dictionary(grouping: due, by: bucket).mapValues(\.count)
        let after = Dictionary(grouping: runs[0].restarted.values, by: bucket).mapValues(\.count)
        print("TIMELINE \(width)s buckets, UTC: start, restarts unpaced, restarts paced")
        for key in Set(before.keys).union(after.keys).sorted() {
            let start = iso.string(from: Date(timeIntervalSince1970: TimeInterval(key)))
            print("TIMELINE \(start)  \(before[key] ?? 0)  \(after[key] ?? 0)")
        }
    }
    table(60)
    table(30)
    print("TIMELINE peak in any closed 60 s: unpaced \(peak(due, span: 60)), "
        + "paced \(runs.map { peak(Array($0.restarted.values), span: 60) }.max() ?? 0) over 8 runs")
    print("TIMELINE the 34 of the burst: last paced restart "
        + "\(Int((0 ..< burst).compactMap { runs[0].restarted[$0] }.max()!.timeIntervalSince(due[0]))) s "
        + "after the first due time")

    // P2. The pace is what the file says.
    let narrow = root.appendingPathComponent("narrow.json")
    try? files.createDirectory(at: root, withIntermediateDirectories: true)
    try? Data(#"{"batch": 2, "intervalSeconds": 60}"#.utf8).write(to: narrow)
    let slow = replay(config: narrow, seed: 1)
    check("pacing: batch 2 every 60 s restarts at most 2 in any 60 s",
          peak(Array(slow.restarted.values), span: 60) <= 2)
    // 34 at 2 a minute is 17 minutes, inside the 20 minute wait, so the pace alone finishes it.
    check("pacing: …and still restarts all 40", slow.restarted.count == 40)

    func load(_ json: String?) -> SelfUpdatePacingConfig {
        let url = freshDir().appendingPathComponent("pacing.json")
        if let json { try? Data(json.utf8).write(to: url) }
        return SelfUpdatePacingConfig.load(url: url)
    }
    // `standard` stays the 4-per-35 s fixture the ledger mechanics below are written against; the
    // shipped default is one window per 9 s.
    let standard = SelfUpdatePacingConfig(batch: 4, interval: 35)
    let shipped = SelfUpdatePacingConfig(batch: 1, interval: 9)
    check("pacing: no file is 1 every 9 s", load(nil) == shipped)
    check("pacing: a broken file is the default", load("{batch:") == shipped
              && load(#"{"batch": "many"}"#) == shipped)
    check("pacing: a missing key is the default",
          load(#"{"batch": 2}"#) == SelfUpdatePacingConfig(batch: 2, interval: 9))
    check("pacing: values are clamped low",
          load(#"{"batch": 0, "intervalSeconds": 1}"#) == SelfUpdatePacingConfig(batch: 1, interval: 5))
    check("pacing: values are clamped high",
          load(#"{"batch": 99, "intervalSeconds": 9999}"#)
              == SelfUpdatePacingConfig(batch: 16, interval: 600))

    // P3. Slots that are never used, or asked for twice.
    let t0 = utc("12:00:00")
    var ledger: [SlotClaim] = []
    func pace(_ pid: String, _ after: TimeInterval) -> Bool {
        let paced = paceSelfUpdate(ledger: ledger, now: t0.addingTimeInterval(after), pid: pid,
                                   target: "2.0", config: standard)
        if paced.granted { ledger = paced.ledger }
        return paced.granted
    }
    let firstFour = ["1", "2", "3", "4"].map { pace($0, 0) }
    check("pacing: a batch is granted and the next one is not",
          firstFour == [true, true, true, true] && !pace("5", 1))
    check("pacing: a claim exactly one interval old still counts", !pace("5", 35))
    check("pacing: a slot nobody used comes back after the interval", pace("5", 35.01))
    ledger = []
    let again = (0 ..< 10).map { pace("1", Double($0) * 2) }
    let others = ["2", "3", "4"].map { pace($0, 20) }
    check("pacing: a restart stood down and asked again holds one slot, not the batch",
          again.allSatisfy { $0 } && others == [true, true, true] && !pace("5", 21))

    // P4. The ledger on disk, damaged and contended.
    func claim(_ dir: URL, _ pid: String, _ now: Date = t0) -> SlotOutcome {
        claimSelfUpdateSlot(dir: dir, now: now, pid: pid, target: "2.0", config: standard)
    }
    let full = freshDir()
    let grants = ["1", "2", "3", "4"].map { claim(full, $0) }
    check("pacing: the file ledger grants a batch and then reports it full",
          grants == [.granted(1), .granted(2), .granted(3), .granted(4)]
              && claim(full, "5") == .full(4))
    let dirty = freshDir()
    let ahead = Int64(t0.addingTimeInterval(3600).timeIntervalSince1970 * 1000)
    var junk = Data("not a claim\n12 34\nsoon 7 2.0\n".utf8)
    junk.append(contentsOf: [0xFF, 0xFE, 0x0A])
    junk.append(Data((1 ... 4).map { "\(ahead) \($0) 2.0\n" }.joined().utf8))
    let dirtyFile = dirty.appendingPathComponent("self-update-slots")
    try? junk.write(to: dirtyFile)
    check("pacing: unreadable lines and claims from the future are dropped",
          claim(dirty, "9") == .granted(1)
              && (try? String(contentsOf: dirtyFile, encoding: .utf8))
                  == "\(Int64(t0.timeIntervalSince1970 * 1000)) 9 2.0\n")
    let leftover = freshDir()
    files.createFile(atPath: leftover.appendingPathComponent("self-update-slots.lock").path,
                     contents: Data("junk".utf8))
    check("pacing: a lock file left behind blocks nobody", claim(leftover, "1") == .granted(1))

    // P5. A lock held for good: waiting, then forced once the wait and this pid's delay are spent.
    let held = freshDir()
    let holder = open(held.appendingPathComponent("self-update-slots.lock").path,
                      O_CREAT | O_RDWR, 0o600)
    defer { close(holder) }
    check("pacing: the test holds the lock", flock(holder, LOCK_EX | LOCK_NB) == 0)
    check("pacing: a held lock is busy, not a wait", claim(held, "1") == .busy)
    /// Ask every two seconds over `span`; the first admission, with the lines written.
    func ask(_ pacer: inout SelfUpdatePacer, dir: URL, pid: String, target: String = "2.0",
             _ span: ClosedRange<Int>, lines: inout [String]) -> Int? {
        for second in stride(from: span.lowerBound, through: span.upperBound, by: 2) {
            let paced = pacer.admit(target: target, pid: pid,
                                    now: t0.addingTimeInterval(Double(second)), dir: dir,
                                    configURL: noConfig)
            if let line = paced.line { lines.append(line) }
            if paced.admit { return second }
        }
        return nil
    }
    // pacingJitter("67853") is 82, so the forced restart is due 1282 s into an unbroken wait.
    var stuck = SelfUpdatePacer()
    var stuckLines: [String] = []
    let forcedAt = ask(&stuck, dir: held, pid: "67853", 0 ... 3000, lines: &stuckLines)
    check("pacing: a session that never gets a slot restarts after 20 minutes and its own delay",
          forcedAt == 1282)
    check("pacing: …saying waiting once and forced once",
          stuckLines.count == 2 && stuckLines[0].contains("self-update-slot=waiting")
              && stuckLines[1].contains("self-update-slot=forced")
              && stuckLines[1].contains("waitedS=1282"))
    var broken = SelfUpdatePacer()
    var brokenLines: [String] = []
    _ = ask(&broken, dir: held, pid: "67853", 0 ... 1200, lines: &brokenLines)
    // Typed into or working again for longer than an interval: the wait starts over at 1240.
    let afterGap = ask(&broken, dir: held, pid: "67853", 1240 ... 4000, lines: &brokenLines)
    check("pacing: a wait broken for longer than an interval starts again", afterGap == 1240 + 1282)
    var retargeted = SelfUpdatePacer()
    var retargetedLines: [String] = []
    _ = ask(&retargeted, dir: held, pid: "67853", 0 ... 1200, lines: &retargetedLines)
    check("pacing: so does a wait for a newer build",
          ask(&retargeted, dir: held, pid: "67853", target: "2.1", 1202 ... 4000,
              lines: &retargetedLines) == 1202 + 1282)

    // P6. A ledger that cannot be written: each session waits its own delay and goes.
    check("pacing: the delay is the same in every process",
          pacingJitter(pid: "12345") == 4 && pacingJitter(pid: "1") == 268
              && pacingJitter(pid: "67853") == 82)
    let sealed = freshDir()
    try? files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: sealed.path)
    defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sealed.path) }
    check("pacing: a directory that cannot be written is unavailable",
          claim(sealed, "1") == .unavailable)
    var fallbackLines: [String] = []
    let delays = (1000 ..< 1040).map { pid -> (Int?, TimeInterval) in
        var pacer = SelfUpdatePacer()
        return (ask(&pacer, dir: sealed, pid: String(pid), 0 ... 600, lines: &fallbackLines),
                pacingJitter(pid: String(pid)))
    }
    check("pacing: all 40 go within the spread, each no earlier than its own delay",
          delays.allSatisfy { at, delay in
              at.map { Double($0) >= delay && Double($0) < delay + 2 && $0 <= 300 } ?? false
          })
    check("pacing: …spread out rather than together", Set(delays.compactMap(\.0)).count > 20)
    check("pacing: …each saying fallback",
          fallbackLines.filter { $0.contains("self-update-slot=fallback") }.count == 40)
    // The read-only directory with its lock already there: the lock opens, the write is what fails.
    let frozen = freshDir()
    files.createFile(atPath: frozen.appendingPathComponent("self-update-slots.lock").path,
                     contents: nil)
    try? files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: frozen.path)
    defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: frozen.path) }
    check("pacing: a claim that cannot be recorded is not granted",
          claim(frozen, "1") == .unavailable)

    // P7. The line, and the wiring.
    var fresh = SelfUpdatePacer()
    let first = fresh.admit(target: "2.0", pid: "42", now: t0, dir: freshDir(), configURL: noConfig)
    check("pacing: the grant is written down",
          first.admit && first.line == "2026-11-30T12:00:00Z pid=42 self-update-slot=granted "
              + "target=2.0 inWindow=1 batch=1 interval=9 waitedS=0\n")
    let loop = supervisorAllFiles()
    let planAt = loop.range(of: "reason: \"self-update\"")?.lowerBound ?? loop.startIndex
    check("pacing: the idle self-update claims a slot before planning",
          String(loop[..<planAt].suffix(200))
              .contains("selfUpdatePacer.admits(target: installedVersion, pid: supervisorPID"))
    // A pacer made inside the tick would forget its wait every two seconds.
    if let declared = loop.range(of: "let selfUpdatePacer = SelfUpdatePacer()"),
       let tick = loop.range(of: "func tick() -> TickOutcome") {
        check("pacing: the wait outlives the tick", declared.lowerBound < tick.lowerBound)
    } else {
        check("pacing: the pacer's declaration was found", false)
    }
}
