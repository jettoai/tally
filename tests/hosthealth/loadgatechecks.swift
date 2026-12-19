import Foundation

// SUSTAINED LOAD AND THE USER'S OWN COMMAND (Tally/Core/HostLoadGate.swift,
// HostAlertCommand.swift, B-5850). The command is only ever a script this file writes into a
// temporary directory, which records what it was handed.

func runLoadGateChecks() {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    /// Feed `(seconds, load)` samples on 16 cores; the seconds at which a raise came out.
    func raises(_ gate: inout HostLoadGate, _ samples: [(Int, Double)]) -> [Int] {
        samples.compactMap { second, load in
            gate.advance(load1: load, cores: 16, at: start.addingTimeInterval(Double(second))) == nil
                ? nil : second
        }
    }
    func fresh(_ samples: [(Int, Double)]) -> [Int] {
        var gate = HostLoadGate()
        return raises(&gate, samples)
    }
    func over(_ seconds: [Int]) -> [(Int, Double)] { seconds.map { ($0, 70) } }

    expect(fresh(over([0, 60, 120, 180, 240])) == [240], "load gate: 240 s over the line raises")
    expect(fresh(over([0, 60, 120, 180, 239])) == [], "load gate: 239 s does not")
    expect(fresh([0, 60, 120, 180, 240, 300].map { ($0, 64) }) == [],
           "load gate: a load on the line is not over it")
    expect(fresh([(0, 70), (60, 70), (120, 64), (180, 70), (240, 70), (300, 70), (360, 70),
                  (420, 70)]) == [420], "load gate: one sample back at the line starts the run again")
    expect(fresh(over([0, 60, 211, 271, 331, 391, 451])) == [451],
           "load gate: a gap over 150 s starts the run again")
    expect(fresh(over([0, 90, 240])) == [240], "load gate: a gap of exactly 150 s does not")

    var gate = HostLoadGate()
    let first = raises(&gate, over(Array(stride(from: 0, through: 9000, by: 60))))
    expect(first == [240], "load gate: no second raise while the load never comes back down")
    // Back down, then over again inside the cooldown: silent until the hour is up.
    var cooling = HostLoadGate()
    _ = raises(&cooling, over([0, 60, 120, 180, 240]) + [(300, 10)])
    expect(raises(&cooling, over(Array(stride(from: 360, through: 3780, by: 60)))) == [],
           "load gate: nothing inside the cooldown")
    expect(raises(&cooling, over([3840, 3900])) == [3840],
           "load gate: a run still on when the cooldown ends raises then")

    var raised: HostLoadRaise?
    var told = HostLoadGate()
    for second in [0, 60, 120, 180, 250] {
        raised = told.advance(load1: 70.25, cores: 16, at: start.addingTimeInterval(Double(second)))
    }
    expect(raised == HostLoadRaise(load1: 70.25, cores: 16, line: 64, overSeconds: 250),
           "load gate: the raise carries the reading, the line and how long")

    // The two settings.
    let suite = "tally-load-gate-tests-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    var set = HostLoadGate()
    set.read(defaults)
    expect(set.multiplier == 4 && set.cooldown == 3600, "load gate: unset keys are 4 and an hour")
    defaults.set("8", forKey: "HostLoadGateMultiplier")
    defaults.set("240", forKey: "HostLoadGateCooldownMinutes")
    set.read(defaults)
    expect(set.multiplier == 8 && set.cooldown == 14_400,
           "load gate: both are read, as `defaults write` stores them")
    expect(raises(&set, [0, 60, 120, 180, 240].map { ($0, 100) }) == [],
           "load gate: the multiple moves the line")
    defaults.set(0, forKey: "HostLoadGateMultiplier")
    defaults.set(0, forKey: "HostLoadGateCooldownMinutes")
    set.read(defaults)
    expect(set.multiplier == 4 && set.cooldown == 0,
           "load gate: a multiple of zero is the default, a cooldown of zero is none")

    // An app restart builds a new gate; the last raise comes back from the defaults.
    let keptSuite = "tally-load-gate-kept-" + UUID().uuidString
    let kept = UserDefaults(suiteName: keptSuite)!
    defer { kept.removePersistentDomain(forName: keptSuite) }
    kept.set(start.addingTimeInterval(240), forKey: "HostLoadGateLastRaisedAt")
    var rebuilt = HostLoadGate()
    rebuilt.read(kept)
    expect(raises(&rebuilt, over(Array(stride(from: 300, through: 3780, by: 60)))) == [],
           "load gate: a rebuilt gate stays quiet inside the stored raise's cooldown")
    expect(raises(&rebuilt, over([3840])) == [3840],
           "load gate: …and raises once that cooldown has passed")
    // A build that stores nothing still has its own cooldown after reading the settings again.
    var unstored = HostLoadGate()
    _ = raises(&unstored, over([0, 60, 120, 180, 240]) + [(300, 10)])
    kept.removeObject(forKey: "HostLoadGateLastRaisedAt")
    unstored.read(kept)
    expect(raises(&unstored, over([360, 420, 480, 540, 600])) == [],
           "load gate: reading with no stored raise keeps the gate's own")
    let monitor = (try? String(contentsOfFile: "Tally/Core/HostHealthMonitor.swift",
                               encoding: .utf8)) ?? ""
    expect(monitor.contains(
               "if !BuildVariant.isUnshipped { alertDefaults.set(now, forKey: HostLoadGate.raisedAtKey) }")
               && monitor.components(separatedBy: "HostLoadGate.raisedAtKey").count == 2,
           "load gate: the monitor stores a real raise, in a shipped build only, and nowhere else")

    // The evening of 2026-11-30 as the load history had it, one sample a minute.
    let iso = ISO8601DateFormatter()
    let history = ((try? String(contentsOfFile: "tests/hosthealth/fixtures/load-2026-11-30.txt",
                                encoding: .utf8)) ?? "")
        .split(separator: "\n").compactMap { line -> (Date, Double)? in
            let fields = line.split(separator: " ")
            guard fields.count == 2, let at = iso.date(from: String(fields[0])),
                  let load = Double(fields[1]) else { return nil }
            return (at, load)
        }
    func replay(cooldown: TimeInterval) -> [Date] {
        var gate = HostLoadGate()
        gate.cooldown = cooldown
        return history.compactMap {
            gate.advance(load1: $0.1, cores: 16, at: $0.0) == nil ? nil : $0.0
        }
    }
    func local(_ clocks: [String]) -> [Date] {
        clocks.compactMap { iso.date(from: "2026-11-30T\($0)+08:00") }
    }
    expect(history.count == 84, "load gate: the recorded evening is read whole")
    expect(replay(cooldown: 3600) == local(["19:50:05", "20:50:54"]),
           "load gate: that evening raises twice with an hour's cooldown")
    expect(replay(cooldown: 0) == local(["19:50:05", "20:18:04", "20:33:14", "21:07:04"]),
           "load gate: …and four times with none")

    // The command.
    let files = FileManager.default
    let dir = files.temporaryDirectory.appendingPathComponent("tally-alert-\(UUID().uuidString)")
    try? files.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: dir) }
    func script(_ name: String, _ body: String) -> String {
        let url = dir.appendingPathComponent(name)
        try? Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }
    let seen = dir.appendingPathComponent("seen")
    let recorder = script("record", """
        { echo "argc=$#"; printf 'arg=%s\\n' "$1"
          for key in TITLE BODY; do eval "echo $key=\\$TALLY_ALERT_$key"; done
          echo "load=$TALLY_HOST_LOAD1 cores=$TALLY_HOST_CORES over=$TALLY_HOST_OVER_SECONDS"
        } > '\(seen.path)'
        """)
    let raise = HostLoadRaise(load1: 70.25, cores: 16, line: 64, overSeconds: 250)
    let title = "Tally: sustained high load on this Mac"
    let body = "1-minute load 70.2 on 16 cores, above 64 for 4 minutes."
    expect(raise.title == title && raise.body == body, "alert command: the words of a raise")
    expect(HostAlertCommand.run(recorder, raise: raise) == .sent, "alert command: exit 0 is sent")
    expect((try? String(contentsOf: seen, encoding: .utf8))
               == "argc=1\narg=\(title)\n\(body)\nTITLE=\(title)\nBODY=\(body)\n"
               + "load=70.2 cores=16 over=250\n",
           "alert command: one argument, title then body, and the five variables")
    expect(HostAlertCommand.run(script("fail", "exit 3"), raise: raise) == .failed(3),
           "alert command: another exit is a failure")
    let began = Date()
    expect(HostAlertCommand.run(script("hang", "exec sleep 30"), raise: raise, timeout: 1)
               == .timedOut && Date().timeIntervalSince(began) < 10,
           "alert command: one that does not exit is ended")
    expect(HostAlertCommand.run(nil, raise: raise) == .unset, "alert command: none set runs nothing")
    defaults.removeObject(forKey: "HostAlertCommand")
    expect(HostAlertCommand.path(defaults) == nil, "alert command: unset has no path")
    defaults.set(recorder, forKey: "HostAlertCommand")
    expect(HostAlertCommand.path(defaults) == recorder, "alert command: an executable path is used")
    let plain = dir.appendingPathComponent("plain")
    try? Data("x".utf8).write(to: plain)
    for refused in ["record", plain.path, dir.appendingPathComponent("absent").path] {
        defaults.set(refused, forKey: "HostAlertCommand")
        expect(HostAlertCommand.path(defaults) == nil,
               "alert command: \((refused as NSString).lastPathComponent) is not run")
    }
    expect(hostLoadGateLogLine(raise, outcome: .failed(3), now: start)
               == "2027-01-15T08:00:00Z host-load-gate=raise load1=70.2 cores=16 over_s=250 command=exit 3\n",
           "alert command: the log line")
    var marked = raise
    marked.test = true
    expect(marked.title.hasPrefix("[test] ")
               && hostLoadGateLogLine(marked, outcome: .sent, now: start)
                   .hasSuffix("over_s=250 test=1 command=sent\n"),
           "alert command: a test raise says so, in the message and in the log")
}
