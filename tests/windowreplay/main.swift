import Foundation

// REAL-SAMPLE REPLAY of window state (herdr P0, packages A and D). Each fixture is one window captured
// from this machine's own supervisor files (de-identified: event kinds, order, offsets, anonymous ids,
// no conversation text), replayed through the real `syncSessionState`, which now asks the Rust judge
// (rust/crates/claude-state) what the window is doing.
//
// WHAT IS ASSERTED, per fixture:
//   1. FIDELITY OF THE RIG: the replay lays down the recorded quiet/notice facts (the tick reads the
//      same transcript silence the live supervisor wrote), so the rig is replaying that window.
//   2. VERDICT: the card, the wait events and `waitingOnPerson` equal `expected`, the design sheet's
//      answer for that class of window (docs: 窗狀態準確-設計 §1, §5). `expected` is never edited to
//      fit the output. Before package D these differed for 11 of the 12 windows (`misjudged` and
//      `current` in each fixture keep that history; nothing asserts them any more).
//   3. A second tick 2s later changes nothing and emits nothing.
// Fixture sources are listed in each file's `source`. Nothing here reads ~/.tally or ~/.claude*.

var failures = 0
func check(_ name: String, _ condition: Bool) {
    print("\(condition ? "PASS" : "FAIL"): \(name)")
    if !condition { failures += 1 }
}

let fixtureDir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1]
                     : "tests/windowreplay/fixtures")
let root = URL(fileURLWithPath: NSTemporaryDirectory())
    .appendingPathComponent("tally-windowreplay-\(UUID().uuidString)")
defer { try? FileManager.default.removeItem(at: root) }

let names = ((try? FileManager.default.contentsOfDirectory(atPath: fixtureDir.path)) ?? [])
    .filter { $0.hasSuffix(".json") }.sorted()
check("fixtures directory is not empty", !names.isEmpty)

/// The windows this suite must find, by class. A missing class FAILS: the captured set is the whole
/// point of the suite, and a count of zero must never read as "nothing was misjudged".
let requiredWindows = ["idle": 6, "background": 5, "control": 1]

var table: [String] = []
var countByClass: [String: Int] = [:]
for name in names {
    let fixture = try! JSONSerialization.jsonObject(with: Data(contentsOf: fixtureDir.appendingPathComponent(name)))
        as! [String: Any]
    let id = fixture["id"] as! String
    let klass = fixture["class"] as! String
    let recorded = (fixture["recorded"] as! [String: Any])["board"] as! [String: Any]
    let expected = fixture["expected"] as! [String: Any]
    let expectedCard = expected["card"] as! String
    let recordedBackground = (fixture["hookAgents"] as! [String: Any])["background"] as? Int ?? 0

    // A fixture whose subagent directory was written inside the last 600s would need that tree laid
    // down too; none of the captured windows has one, and this says so when one ever does.
    let subagents = (fixture["transcript"] as! [String: Any])["subagents"] as? [String: Any]
    check("\(id): no subagent write inside the 600s window (rig does not lay a subagent tree)",
          ((subagents?["newestWriteOffset"] as? Double) ?? -1e9) <= -600)

    let rig = ReplayRig(root: root, fixture: fixture)
    // The rig laid down the notice the live supervisor recorded: the same type, not merely "a notice".
    check("\(id): the rig laid down the recorded notice type (\(recorded["noticeType"] as? String ?? "none"))",
          readUserNotice(pid: rig.pid, dir: rig.state)?.type == recorded["noticeType"] as? String)
    let first = rig.tick()
    let second = rig.tick(offset: 2)
    check("\(id): replay reads the recorded quiet flag", (first.quiet == "quiet") == (recorded["quiet"] as? Bool ?? false))
    check("\(id): card = expected (\(expectedCard))", first.card == expectedCard)
    check("\(id): wait events = expected \(expected["events"] as! [String])", first.events == expected["events"] as! [String])
    check("\(id): waitingOnPerson = expected (\(expected["waitingOnPerson"] as! Bool))",
          first.waitingOnPerson == expected["waitingOnPerson"] as! Bool)
    switch klass {
    case "idle":
        check("\(id): an idle window reads as ready to take a line, calls for nobody and opens no wait",
              first.card == "閒置可接話" && !first.waitingOnPerson && first.wait == nil && first.events.isEmpty
                  && first.state == "idle")
    case "background":
        check("\(id): background work is alive, with the turn end's own number (\(recordedBackground)) as evidence",
              recordedBackground >= 1 && first.card == "跑中含背景" && first.backgroundCount == recordedBackground
                  && !first.waitingOnPerson && first.events.isEmpty)
    default:
        check("\(id): the control window reads as idle with nothing in the way",
              first.card == "閒置可接話" && first.backgroundCount == nil && !first.waitingOnPerson)
    }
    // A second tick 2s later changes NOTHING the tick publishes (card, word, quiet reading, wait, the
    // person-wait flag, the number) and emits no event.
    var settled = first
    settled.events = []
    check("\(id): a second tick 2s later changes nothing and emits nothing",
          second == settled)
    countByClass[klass, default: 0] += 1
    table.append("| \(id) | \(klass) | \(recorded["state"] as! String)/\(recorded["noticeType"] as? String ?? "-")"
        + " reg=\((fixture["registry"] as! [String: Any])["status"] as! String) bg=\(recordedBackground)"
        + " | \(first.card) (\(first.state)) bg=\(first.backgroundCount.map(String.init) ?? "-") events=\(first.events) waitingOnPerson=\(first.waitingOnPerson)"
        + " | \(expectedCard) events=\(expected["events"] as! [String]) waitingOnPerson=\(expected["waitingOnPerson"] as! Bool) |")
}

for (klass, count) in requiredWindows.sorted(by: { $0.key < $1.key }) {
    check("\(klass) class: exactly \(count) captured windows (found \(countByClass[klass] ?? 0))",
          countByClass[klass] == count)
}

idleSleepChecks(root: root)
subagentLineChecks(root: root)

print("\n| window | class | recorded on disk before the judge | replay output | design-sheet expected |")
print("|---|---|---|---|---|")
table.forEach { print($0) }
print("\n\(failures == 0 ? "ALL PASS" : "\(failures) FAILED")")
exit(failures == 0 ? 0 : 1)
