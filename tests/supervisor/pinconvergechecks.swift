import Foundation

// B-6067 round 2 (review of 8a51ee0b): a pinned axis is ONE instruction (value, source, time) and an
// older instruction is void for that axis; a carried pin beats whatever argv the other side of a
// self-update handed over. Every cross-version input below is a WIRE LITERAL (an exec argv array and
// a `--session-model` JSON string written out by hand), never produced by today's functions: the
// build on the other side of the exec is a different build (017548cb, the Sol repro of 8a51ee0b).

private func secs(_ offset: Double) -> Double { launch.addingTimeInterval(offset).timeIntervalSince1970 }

private func render(_ pin: SessionModelPin) -> String {
    func axis(_ value: String?, _ source: PinSource?, _ at: Double?) -> String {
        guard let value else { return "-" }
        return "\(value)/\(source?.rawValue ?? "?")/\(at.map { String(Int($0 - secs(0))) } ?? "?")"
    }
    return "m=\(axis(pin.model, pin.modelSource, pin.modelSetAt)) e=\(axis(pin.effort, pin.effortSource, pin.effortSetAt))"
}

func runPinConvergeChecks() {
    let dir = testScratchRoot.appendingPathComponent("tally-b6067-conv-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let target = switchAccount("A")
    let resume = ["--resume", "6d14659e-0000-0000-0000-000000000000"]
    var serial = 0

    /// One late-confirmed `/model` (command at `commandAt`, observed model claude-opus-4-8) against a
    /// pin; what the pin is afterwards and whether the adoption reported a change.
    func adopt(pin: SessionModelPin, commandAt: Double, effort: String?, primary: String,
               args: [String] = ["--model", "sonnet", "--effort", "high"]) -> (pin: String, moved: Bool) {
        serial += 1
        var state = SessionModelState(sessionKey: "6067c\(serial)", servedEpoch: 0, dir: dir)
        state.pin = pin
        var follow = FollowState(launchArgs: args)
        let watcher = watcherAfterScanning(heldModelCommand(at: commandAt, effort: effort)
            + heldAnswer(asked: commandAt + 15, served: commandAt + 20, id: "c\(serial)"))
        let moved = adoptNativeModelChoice(state: &state, follow: &follow, watcher: watcher,
                                           primaryModel: primary, launchArgs: args, log: testAuditLog)
        return (render(state.pin), moved)
    }

    // Cell A (Critical 1, the Sol repro): `tally model sonnet high` at t=40 recorded the pin without a
    // restart; the `/model` typed at t=30 (opus, xhigh) is confirmed at t=50. The older command must
    // leave the pin alone, and a project entry at t=35 must not be able to release a pin that the
    // older command rewrote with a borrowed time.
    do {
        let args = ["--model", "sonnet", "--effort", "high"]
        let pin = ModelRequest(epoch: Int(secs(40) * 1000), model: "sonnet", effort: "high").pin
        var state = SessionModelState(sessionKey: "6067A", servedEpoch: 0, dir: dir)
        state.pin = pin
        var follow = FollowState(launchArgs: args)
        let watcher = watcherAfterScanning(heldModelCommand(at: 30, effort: "xhigh")
            + heldAnswer(asked: 45, served: 50, id: "A"))
        let moved = adoptNativeModelChoice(state: &state, follow: &follow, watcher: watcher,
                                           primaryModel: "sonnet", launchArgs: args, log: testAuditLog)
        check("cell A1: an older /model leaves a newer pin whole (values and times), reports no change",
              !moved && state.pin.model == "sonnet" && state.pin.effort == "high"
                  && state.pin.modelSetAt == secs(40) && state.pin.effortSetAt == secs(40))
        let resumed = resumedLaunch(args: args, carriedPin: state.pin, follow: .both, launched: [],
                                    policy: LaunchPolicy(mode: "auto", model: "haiku", effort: "medium"),
                                    projectWrittenAt: secs(35), target: target)
        check("cell A2: the resumed child runs sonnet/high and keeps both axes of the pin",
              heldPair(resumed.args) == "sonnet/high" && resumed.pin?.model == "sonnet"
                  && resumed.pin?.effort == "high")
    }

    // Truth table M1..M6 / E0..E6 (design 2.3), every cell. The pin's time is t=40.
    typealias Row = (name: String, pin: SessionModelPin, at: Double, effort: String?, primary: String,
                     after: String, moved: Bool)
    func pinned(model: String? = nil, effort: String? = nil, source: PinSource? = .explicit,
                at: Double? = 40) -> SessionModelPin {
        SessionModelPin(model: model, effort: effort, modelSource: model == nil ? nil : source,
                        effortSource: effort == nil ? nil : source,
                        modelSetAt: model == nil ? nil : at.map(secs), effortSetAt: effort == nil ? nil : at.map(secs))
    }
    let obs = "claude-opus-4-8"
    var rows: [Row] = []
    rows.append(("M1 no pin, observed is what runs", SessionModelPin(), 30, nil, "opus", "m=- e=-", false))
    rows.append(("M2 no pin, observed differs", SessionModelPin(), 30, nil, "sonnet",
                 "m=\(obs)/explicit/30 e=-", true))
    let sameModelTimes: [(String, Double, PinSource, Double?, String)] = [
        ("newer", 50, .explicit, 40, "opus/explicit/50"), ("equal", 40, .explicit, 40, "opus/explicit/40"),
        ("SetAt unknown", 30, .explicit, nil, "opus/explicit/30"),
        ("system source", 30, .adopted, 40, "opus/explicit/30")]
    for (label, at, source, setAt, after) in sameModelTimes {
        rows.append(("M3 same value, \(label): restamp, the pin's own spelling",
                     pinned(model: "opus", source: source, at: setAt), at, nil, "sonnet", "m=\(after) e=-", false))
        rows.append(("M5 other value, \(label): replaced",
                     pinned(model: "sonnet", source: source, at: setAt), at, nil, "sonnet",
                     "m=\(obs)/explicit/\(Int(at)) e=-", true))
    }
    rows.append(("M4 same value, older: the axis does not move", pinned(model: "opus"), 30, nil, "sonnet",
                 "m=opus/explicit/40 e=-", false))
    rows.append(("M6 other value, older: the axis does not move (Critical 1)", pinned(model: "sonnet"), 30, nil,
                 "sonnet", "m=sonnet/explicit/40 e=-", false))
    rows.append(("E0 picker printed no depth, pinned effort", pinned(effort: "xhigh"), 50, nil, "opus",
                 "m=- e=xhigh/explicit/40", false))
    rows.append(("E0 picker printed no depth, no pin", SessionModelPin(), 50, nil, "opus", "m=- e=-", false))
    rows.append(("E1 no pin, depth equals the one running", SessionModelPin(), 30, "high", "opus", "m=- e=-", false))
    rows.append(("E2 no pin, depth differs", SessionModelPin(), 30, "xhigh", "opus", "m=- e=xhigh/explicit/30", true))
    let sameEffortTimes: [(String, Double, PinSource, Double?)] = [
        ("newer", 50, .explicit, 40), ("equal", 40, .explicit, 40), ("SetAt unknown", 30, .explicit, nil),
        ("system source", 30, .inherited, 40)]
    for (label, at, source, setAt) in sameEffortTimes {
        rows.append(("E3 same depth, \(label): restamp", pinned(effort: "xhigh", source: source, at: setAt), at,
                     "xhigh", "opus", "m=- e=xhigh/explicit/\(Int(at))", false))
        rows.append(("E5 other depth, \(label): replaced", pinned(effort: "medium", source: source, at: setAt), at,
                     "xhigh", "opus", "m=- e=xhigh/explicit/\(Int(at))", true))
    }
    rows.append(("E4 same depth, older: the axis does not move", pinned(effort: "xhigh"), 30, "xhigh", "opus",
                 "m=- e=xhigh/explicit/40", false))
    rows.append(("E6 other depth, older: the axis does not move (Critical 1)", pinned(effort: "medium"), 30,
                 "xhigh", "opus", "m=- e=medium/explicit/40", false))
    rows.append(("cross: model pin at 40, an older opus/xhigh moves only the depth", pinned(model: "sonnet"), 30,
                 "xhigh", "sonnet", "m=sonnet/explicit/40 e=xhigh/explicit/30", true))
    for row in rows {
        let got = adopt(pin: row.pin, commandAt: row.at, effort: row.effort, primary: row.primary)
        check("truth table \(row.name)", got.pin == row.after && got.moved == row.moved)
        if got.pin != row.after || got.moved != row.moved { print("  got \(got.pin) moved=\(got.moved), want \(row.after) moved=\(row.moved)") }
    }
    let wantRows = 27  // M1, M2, 4 x (M3, M5), M4, M6, E0 x2, E1, E2, 4 x (E3, E5), E4, E6, cross
    check("truth table: expected \(wantRows) cells, ran \(rows.count)", rows.count == wantRows)

    // Cell B (Critical 2): the build on the other side of a self-update handed over argv that
    // disagrees with the pin it carried. Wire literals; 017548cb's exec for a session whose
    // `tally model`/`/model` pin is NOT in its argv (Sol: exec=sonnet/medium pin=opus, expected opus/medium).
    func exec(_ childArgs: [String], pin: String, policy: LaunchPolicy) -> (pin: SessionModelPin?, args: [String]) {
        let parsed = parseResuperviseArgs(["--id", "a", "--label", "A", "--home", "/h", "--follow",
                                           "--session-model", pin, "--"] + childArgs)
        let first = resumedLaunch(args: parsed.childArgs, carriedPin: parsed.sessionModel, follow: .both,
                                  launched: [], policy: policy, projectWrittenAt: nil, target: target)
        return (first.pin, first.args)
    }
    let t30 = Int(secs(30))
    let bModelArgv = resume + ["--model", "sonnet", "--effort", "medium"]
    let bEffortArgv = resume + ["--model", "haiku", "--effort", "high"]
    let bModel = exec(bModelArgv,
                      pin: #"{"model":"opus","modelSetAt":\#(t30),"modelSource":"explicit"}"#,
                      policy: LaunchPolicy(mode: "auto", model: "sonnet", effort: "medium"))
    check("cell B-model: the first child runs opus/medium, the pin kept",
          heldPair(bModel.args) == "opus/medium" && bModel.pin?.model == "opus" && bModel.pin?.effort == nil)
    let bEffort = exec(bEffortArgv,
                       pin: #"{"effort":"xhigh","effortSetAt":\#(t30),"effortSource":"explicit"}"#,
                       policy: LaunchPolicy(mode: "auto", model: "haiku", effort: "high"))
    check("cell B-effort: the first child runs haiku/xhigh, the pin kept",
          heldPair(bEffort.args) == "haiku/xhigh" && bEffort.pin?.effort == "xhigh" && bEffort.pin?.model == nil)
    check("cell B: the pin value is absent from the exec argv (the fixture is the old build's output)",
          flagValue(bModelArgv, "--model") != "opus" && flagValue(bEffortArgv, "--effort") != "xhigh")

    // Matrix T2: `resumedLaunch` over pin form x pin metadata x pin-axis argv x other-axis argv x
    // project entry time, then the system-sourced pins. Invariant: a kept axis runs the pin's value, a
    // released axis and a following axis run the policy's.
    let policy = LaunchPolicy(mode: "auto", model: "sonnet", effort: "medium")
    var cells = 0
    func axisArgv(_ variant: Int, pin: String, other: String) -> String? {
        [pin, other, nil][variant]
    }
    func t2(form: Int, source: PinSource?, setAt: Double?, pinArgv: Int, otherArgv: Int, written: Double?) {
        cells += 1
        let pinModel = form != 1, pinEffort = form != 0
        let pin = SessionModelPin(model: pinModel ? "opus" : nil, effort: pinEffort ? "xhigh" : nil,
                                  modelSource: pinModel ? source : nil, effortSource: pinEffort ? source : nil,
                                  modelSetAt: pinModel ? setAt : nil, effortSetAt: pinEffort ? setAt : nil)
        // Pinned axes get the pin value, a different value, or nothing; a following axis gets the new
        // default, the old one, or nothing.
        let modelValue = pinModel ? axisArgv(pinArgv, pin: "opus", other: "haiku")
                                  : axisArgv(otherArgv, pin: "sonnet", other: "haiku")
        let effortValue = pinEffort ? axisArgv(pinArgv, pin: "xhigh", other: "low")
                                    : axisArgv(otherArgv, pin: "medium", other: "high")
        let args = resume + (modelValue.map { ["--model", $0] } ?? []) + (effortValue.map { ["--effort", $0] } ?? [])
        let released = (source != nil && source != .explicit) || (setAt != nil && written != nil && written! > setAt!)
        let result = resumedLaunch(args: args, carriedPin: pin, follow: .both, launched: [], policy: policy,
                                   projectWrittenAt: written, target: target)
        let wantModel = pinModel && !released ? "opus" : "sonnet"
        let wantEffort = pinEffort && !released ? "xhigh" : "medium"
        let keptPin = pinModel && !released || pinEffort && !released
        let ok = heldPair(result.args) == "\(wantModel)/\(wantEffort)"
            && (result.pin?.model == (pinModel && !released ? "opus" : nil))
            && (result.pin?.effort == (pinEffort && !released ? "xhigh" : nil))
            && (result.pin != nil) == keptPin
        check("T2 form=\(form) source=\(source?.rawValue ?? "?") setAt=\(setAt.map { String(Int($0 - secs(0))) } ?? "?") pinArgv=\(pinArgv) otherArgv=\(otherArgv) written=\(written.map { String(Int($0 - secs(0))) } ?? "nil"): \(wantModel)/\(wantEffort)", ok)
    }
    for form in 0 ..< 3 {
        let metas: [(PinSource?, Double?)] = [(.explicit, secs(30)), (.explicit, nil), (nil, nil)]
        for (source, setAt) in metas {
            for pinArgv in 0 ..< 3 {
                for otherArgv in 0 ..< 3 {
                    for written in [nil, secs(10), secs(50)] as [Double?] {
                        t2(form: form, source: source, setAt: setAt, pinArgv: pinArgv, otherArgv: otherArgv,
                           written: written)
                    }
                }
            }
        }
    }
    let explicitCells = cells
    for form in 0 ..< 3 {
        for pinArgv in 0 ..< 3 {
            for otherArgv in 0 ..< 3 {
                t2(form: form, source: .adopted, setAt: secs(30), pinArgv: pinArgv, otherArgv: otherArgv, written: nil)
            }
        }
    }
    check("T2: expected 243 explicit-or-unknown cells and 27 system-sourced cells, ran \(explicitCells) and \(cells - explicitCells)",
          explicitCells == 243 && cells - explicitCells == 27)
}
