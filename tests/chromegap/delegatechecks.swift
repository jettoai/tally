import Foundation

// MARK: - B-5835: a delegated run that found no browser is reported once per stretch.
//
// The fixtures are real `stream.jsonl` files with every answer, page and id removed
// (delegate-remote-only is synthetic: the two-browser run with both browsers made remote). The
// replay uses the start stamps and durations of the 21 delegated runs of 2026-11-30, the day 17
// runs in a row found no browser after a reboot and nothing said so. Nothing here posts a
// notification of either kind, and the signal file and defaults are throwaway ones.

private let account = "claude:.claude"

private func utc(_ stamp: String) -> Date {
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.timeZone = TimeZone(identifier: "UTC")
    format.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
    return format.date(from: stamp)!
}

private func local(_ date: Date) -> String {
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
    format.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
    return format.string(from: date)
}

private func scanned(_ text: String, into earlier: ChromeRunStream = ChromeRunStream(),
                     at now: Date? = nil) -> ChromeRunStream {
    var stream = earlier
    var buffer = Data(text.utf8)
    for line in chromeRunTakeLines(&buffer) { chromeRunScan(line: line, into: &stream, now: now) }
    return stream
}

private func fixture(_ name: String) -> ChromeRunStream {
    scanned(try! String(contentsOfFile: "tests/chromegap/fixtures/delegate-\(name).jsonl", encoding: .utf8))
}

/// A stream of list calls, one per answer, in order, after `earlier`, all read at `now`.
private func listCalls(_ answers: [String], tool: String = "list_connected_browsers",
                       into earlier: ChromeRunStream = ChromeRunStream(), at now: Date? = nil) -> ChromeRunStream {
    func line(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self) + "\n"
    }
    return scanned(answers.enumerated().map { index, answer in
        line(["type": "assistant", "message": ["content": [
            ["type": "tool_use", "id": "t\(index)", "name": "mcp__claude-in-chrome__\(tool)"]]]])
            + line(["type": "user", "message": ["content": [
                ["type": "tool_result", "tool_use_id": "t\(index)",
                 "content": [["type": "text", "text": answer]]]]]])
    }.joined(), into: earlier, at: now)
}

/// A throwaway signal file and defaults suite: what one Mac's CLI and app share.
private final class Desk {
    let file: URL
    let suite = "tally-chromegap-\(UUID().uuidString)"
    var memory: ChromeSettingNotifyMemory
    init(_ name: String) {
        file = root.appendingPathComponent("\(name)/chrome-setting-gap.json")
        memory = ChromeSettingNotifyMemory(defaults: UserDefaults(suiteName: suite)!)
    }
    deinit { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    var signal: ChromeSettingGapSignal? { readChromeSettingGapSignal(file: file) }
    @discardableResult
    func record(_ reach: ChromeRunReach, _ now: Date, account name: String = account) -> Bool {
        var knocked = false
        recordChromeSettingReach(reach, account: name, now: now, file: file) { knocked = true }
        return knocked
    }
    /// One pass of the app's notifier.
    func pass(_ now: Date, setting: String = account) -> Bool {
        memory.choose(setting, now: now)
        return memory.claim(setting: setting, signal: signal)
    }
}

/// 2026-11-30: start stamp-pid, duration in ms, and the fixture that stands for what the run saw
/// (nil: the one run that called no tool at all).
private let day: [(run: String, ms: Int, saw: String?)] = [
    ("20261130T003035Z-85449", 113949, "ok-8722"), ("20261130T005709Z-42883", 8501, nil),
    ("20261130T005748Z-49197", 132606, "ok-8722"), ("20261130T021732Z-87785", 8564, "gap-87785"),
    ("20261130T032932Z-30022", 11199, "gap-87785"), ("20261130T033215Z-45246", 8612, "gap-87785"),
    ("20261130T034913Z-4996", 8308, "gap-87785"), ("20261130T035109Z-79964", 7849, "gap-87785"),
    ("20261130T035136Z-95980", 9005, "gap-87785"), ("20261130T044303Z-61062", 12379, "gap-87785"),
    ("20261130T050519Z-20044", 7867, "gap-87785"), ("20261130T051932Z-60755", 8191, "gap-87785"),
    ("20261130T064723Z-97293", 10024, "gap-87785"), ("20261130T064816Z-33468", 10984, "gap-87785"),
    ("20261130T074608Z-85293", 7363, "gap-87785"), ("20261130T082341Z-43429", 8312, "gap-87785"),
    ("20261130T093829Z-89182", 10869, "gap-87785"), ("20261130T100123Z-20701", 8863, "gap-87785"),
    ("20261130T100222Z-51485", 9293, "gap-87785"), ("20261130T101607Z-66917", 7414, "gap-87785"),
    ("20261130T102127Z-8722", 35063, "ok-8722"),
]

/// Replays the day through the real scan, signal and notifier memory. The app passes on every
/// knock (when `knocks` arrive) and on a 60-second refresh. Returns when each alert was posted.
private func replay(_ desk: Desk, knocks: Bool) -> (alerts: [(at: Date, run: String)], written: Int) {
    var alerts: [(at: Date, run: String)] = []
    var written = 0
    var lastRun = ""
    func appPass(_ now: Date) {
        if desk.pass(now) { alerts.append((now, lastRun)) }
    }
    let ends = day.map { (end: utc(String($0.run.prefix(16))).addingTimeInterval(Double($0.ms) / 1000), run: $0) }
    var tick = ends[0].end.addingTimeInterval(-30)
    for (end, run) in ends {
        while tick < end { appPass(tick); tick += 60 }
        let reach = run.saw.map { fixture($0).reach } ?? scanned("").reach
        if reach != .unknown { lastRun = run.run }
        if desk.record(reach, end) {
            written += 1
            if knocks { appPass(end) }
        }
    }
    for _ in 0..<3 { appPass(tick); tick += 60 }
    return (alerts, written)
}

func runDelegateChecks() {
    let gapStatus = "not connected: no browser on this Mac answered list_connected_browsers"
    do {
        let expected: [(String, ChromeRunReach)] = [("gap-87785", .noBrowser), ("ok-8722", .reachable),
                                                    ("two-browsers", .reachable), ("remote-only", .remoteOnly)]
        for (name, reach) in expected {
            check("D1 \(name) reads as \(reach)", fixture(name).reach == reach)
        }
        func outcome(_ name: String) -> ChromeRunOutcome {
            let stream = fixture(name)
            return chromeRunOutcome(stdout: stream.result ?? Data(), exitCode: 0, timedOut: false, reach: stream.reach)
        }
        let gap = outcome("gap-87785")
        check("D2 a run with no browser is not connected, exit 1, though the run itself succeeded",
              !gap.ok && gap.status == gapStatus && gap.exitCode == 1 && gap.text == "(redacted answer)")
        check("D2 only remote browsers is not connected, exit 1",
              outcome("remote-only").status == "not connected: only browsers on other machines answered list_connected_browsers"
                  && outcome("remote-only").exitCode == 1)
        check("D2 a reachable run stays ok, exit 0",
              ["ok-8722", "two-browsers"].allSatisfy { outcome($0).status == "ok" && outcome($0).exitCode == 0 })
        let denied = chromeRunOutcome(stdout: Data(#"{"result":"x","is_error":false,"permission_denials":[{"tool_name":"n"}]}"#.utf8),
                                      exitCode: 0, timedOut: false, reach: .noBrowser)
        check("D2 a refused call still wins over the gap, exit 3",
              denied.status.hasPrefix("denied") && denied.exitCode == 3)
        check("D2 a timeout still wins over the gap",
              chromeRunOutcome(stdout: Data(), exitCode: 15, timedOut: true, reach: .noBrowser).status
                  == "timed out after 600s")
        let maxed = Data(#"{"result":"x","is_error":true,"subtype":"error_max_turns"}"#.utf8)
        check("D2 the gap wins over other errors",
              chromeRunOutcome(stdout: maxed, exitCode: 1, timedOut: false, reach: .noBrowser).status == gapStatus
                  && chromeRunOutcome(stdout: Data(), exitCode: 1, timedOut: false, reach: .noBrowser).status == gapStatus)
    }

    do {
        let local = #"[{"deviceId":"x","isLocal":true}]"#
        let remote = #"[{"deviceId":"x","isLocal":false}]"#
        check("D3 no list call is unknown", scanned(#"{"type":"result","num_turns":1}"# + "\n").reach == .unknown)
        check("D3 an error, an object, an empty text and a list without isLocal are unknown",
              ["Error: the extension did not answer", #"{"is_error":true}"#, "", #"[{"deviceId":"x"}]"#]
                  .allSatisfy { listCalls([$0]).reach == .unknown })
        check("D3 another tool answering [] says nothing",
              listCalls(["[]"], tool: "find").reach == .unknown)
        check("D3 one reachable answer settles the run, before or after a gap",
              listCalls(["[]", local]).reach == .reachable && listCalls([local, "[]"]).reach == .reachable)
        check("D3 otherwise the last gap answer counts, and an unreadable one does not erase it",
              listCalls([remote, "[]"]).reach == .noBrowser && listCalls(["[]", remote]).reach == .remoteOnly
                  && listCalls(["[]", "Error: x"]).reach == .noBrowser)
    }

    do {
        let desk = Desk("d4")
        check("D4 a success with no signal writes nothing and does not knock",
              !desk.record(.reachable, t0) && desk.signal == nil)
        check("D4 an unknown reading writes nothing", !desk.record(.unknown, t0) && desk.signal == nil)
        check("D4 a gap is written and knocks",
              desk.record(.remoteOnly, t0) && desk.signal == ChromeSettingGapSignal(account: account, at: t0))
        check("D4 a success on another account leaves it open",
              !desk.record(.reachable, t0 + 5, account: "claude:.claude2") && desk.signal?.okAt == nil)
        check("D4 the first success ends the stretch, the next writes nothing",
              desk.record(.reachable, t0 + 10) && !desk.record(.reachable, t0 + 20) && desk.signal?.okAt == t0 + 10)
        check("D4 the next gap keeps when it recovered",
              desk.record(.noBrowser, t0 + 30) && desk.signal?.okAt == t0 + 10 && desk.signal?.at == t0 + 30)
        check("D4 a gap on another account drops that recovery",
              desk.record(.noBrowser, t0 + 40, account: "claude:.claude2") && desk.signal?.okAt == nil)
    }

    // The day as it happened, on the upgraded app: the 2026-10-01 signal is still on disk and the
    // old keys say it was already reported.
    do {
        let desk = Desk("d5")
        let old = utc("20261001T114421Z")
        writeChromeSettingGapSignal(ChromeSettingGapSignal(account: account, at: old), file: desk.file)
        desk.memory.defaults.set(account, forKey: "ai.jetto.tally.chromeAccount.seen")
        desk.memory.defaults.set(true, forKey: "ai.jetto.tally.chromeAccount.notified")
        check("D5 the first pass after the upgrade does not report the old signal",
              !desk.pass(utc("20261130T000000Z")))
        let (alerts, written) = replay(desk, knocks: true)
        for alert in alerts {
            let words = chromeSettingGapAlert(name: "Claude", localize: { $0 })
            print("ALERT \(local(alert.at)) run=\(alert.run) title=\"\(words.title)\" body=\"\(words.body)\"")
        }
        // 19: the first success of the morning also ends the 2026-10-01 stretch left open on disk.
        check("D5 only the 17 gaps and the 2 successes that end a stretch write", written == 19)
        check("D5 the whole day posts exactly one alert", alerts.count == 1)
        let reboot = utc("20261130T021126Z")
        check("D5 it comes from the first run without a browser, 6 min 14 s after the reboot",
              alerts.first.map { $0.run == "20261130T021732Z-87785" && local($0.at) == "2026-11-30 10:17:40 +0800"
                  && Int($0.at.timeIntervalSince(reboot)) == 374 } == true)
        check("D5 the 18:21 success ends the stretch", desk.signal.map { ($0.okAt ?? .distantPast) > $0.at } == true)
        let again = utc("20261130T104000Z")
        desk.record(.noBrowser, again)
        check("D5 a gap after the recovery is reported again, once", desk.pass(again) && !desk.pass(again + 60))
        desk.memory = ChromeSettingNotifyMemory(defaults: UserDefaults(suiteName: desk.suite)!)
        check("D5 a restarted app does not repeat it", !desk.pass(again + 120))
    }

    do {
        let (alerts, _) = replay({ let d = Desk("d6"); _ = d.pass(utc("20261001T113557Z")); return d }(),
                                 knocks: false)
        // The first run without a browser ended 8.564 s after 02:17:32Z.
        let ended = utc("20261130T021732Z").addingTimeInterval(8.564)
        check("D6 with every knock lost the refresh still posts exactly one, within 60 s of the first gap",
              alerts.count == 1 && alerts[0].run == "20261130T021732Z-87785"
                  && (0...60).contains(alerts[0].at.timeIntervalSince(ended)))
    }

    do {
        let desk = Desk("d7")
        _ = desk.pass(t0)
        desk.record(.noBrowser, t0 + 10)
        check("D7 a gap while the app was closed is reported on its first pass", desk.pass(t0 + 3600))
        check("D7 another account chosen: the old account's gap is not reported",
              !desk.pass(t0 + 3700, setting: "claude:.claude2"))
        check("D7 choosing it back ignores the signal written before the choice", !desk.pass(t0 + 3800))
        desk.record(.noBrowser, t0 + 3900)
        desk.record(.reachable, t0 + 3910)
        check("D7 a gap already over by the first pass is not reported", !desk.pass(t0 + 4000))
    }

    // A run reports what it saw when the browser answered, though it ends (and writes) later.
    let local = #"[{"deviceId":"x","isLocal":true}]"#
    /// What the end of a run does with its stream.
    func finish(_ run: ChromeRunStream, at end: Date, on desk: Desk) {
        let reading = chromeRunSignalReading(run, end: end)
        desk.record(reading.reach, reading.at)
    }
    do {
        let desk = Desk("d8a")
        _ = desk.pass(t0)
        desk.record(.noBrowser, t0 + 5)
        let first = desk.pass(t0 + 5)
        let run = listCalls([local], at: t0 + 10)
        desk.record(.noBrowser, t0 + 20)
        let early = desk.pass(t0 + 20)
        finish(run, at: t0 + 30, on: desk)
        check("D8a a run's earlier success does not end a gap found after it saw Chrome",
              first && !early && desk.signal?.okAt == t0 + 10 && desk.pass(t0 + 30))
    }
    do {
        let desk = Desk("d8b")
        _ = desk.pass(t0)
        desk.record(.noBrowser, t0 + 5)
        desk.record(.reachable, t0 + 25)
        finish(listCalls(["[]"], at: t0 + 10), at: t0 + 30, on: desk)
        check("D8b a run's earlier gap does not reopen a stretch recovered since",
              desk.signal?.at == t0 + 10 && !desk.pass(t0 + 30))
    }
    do {
        let current = ChromeSettingGapSignal(account: account, at: t0 + 20, okAt: t0 + 10)
        func update(_ reach: ChromeRunReach, _ now: Date) -> ChromeSettingGapSignal? {
            chromeSettingSignalUpdate(current: current, account: account, reach: reach, now: now)
        }
        check("D8c a gap no newer than the one on file is not written",
              update(.noBrowser, t0 + 15) == nil && update(.noBrowser, t0 + 20) == nil)
        check("D8c a success no newer than the recovery on file is not written",
              update(.reachable, t0 + 5) == nil && update(.reachable, t0 + 10) == nil)
        check("D8c a later success moves the recovery forward, though older than the gap",
              update(.reachable, t0 + 12)?.okAt == t0 + 12)
    }
    do {
        let settled = listCalls(["[]"], into: listCalls([local], at: t0 + 10), at: t0 + 20)
        check("D8e a reachable answer keeps the time it was seen",
              settled.reach == .reachable && settled.reachAt == t0 + 10)
        let gap = listCalls(["[]"], at: t0 + 10)
        check("D8e the last readable gap answer sets the time",
              listCalls(["[]"], into: gap, at: t0 + 20).reachAt == t0 + 20
                  && listCalls(["Error: x"], into: gap, at: t0 + 20).reachAt == t0 + 10)
        let nothing = chromeRunSignalReading(ChromeRunStream(), end: t0)
        check("D8e a run that saw nothing reads unknown at its end",
              nothing.reach == .unknown && nothing.at == t0)
    }
}
