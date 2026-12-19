import Foundation

// The granted-resets stock (B-5647): the transition table and the ageing rule over every prior shape,
// and the old reader against the new normal form. Both enums are finite, so the table is walked
// whole rather than sampled.

func runGrantStockChecks() {
    let now = Date(timeIntervalSince1970: 1_795_000_000)
    let day: TimeInterval = 86_400
    let staleAfter = limitResetStaleAfter
    let later = now + 2 * day

    enum Shape: String, CaseIterable { case unknownNever, unknownSince, held, total3, kind1, zero }
    enum Expiry: String, CaseIterable { case none, ahead, lapsedSinceRead, passedBeforeRead }
    let ages: [(String, TimeInterval)] = [("1d", day), ("exactly 7d", staleAfter), ("8d", 8 * day)]
    func prior(_ shape: Shape, _ expiryShape: Expiry, age: TimeInterval) -> GrantStock {
        let at = now - age
        let expiry: Date?
        switch expiryShape {
        case .none: expiry = nil
        case .ahead: expiry = now + day
        case .lapsedSinceRead: expiry = now - 60
        case .passedBeforeRead: expiry = at - 60
        }
        switch shape {
        case .unknownNever: return .unknown(since: nil)
        case .unknownSince: return .unknown(since: at)
        case .held: return .held(expiry: expiry, at: at)
        case .total3: return .counted(.total(3), expiry: expiry, at: at)
        case .kind1: return .counted(.kind(.full, 1), expiry: expiry, at: at)
        case .zero: return .counted(.total(0), expiry: expiry, at: at)
        }
    }
    let evidences: [(String, GrantEvidence)] = [
        ("count 5", .count(.total(5), expiry: later, spent: false)),
        ("count 2 weekly, spent", .count(.kind(.weekly, 2), expiry: nil, spent: true)),
        ("held, undated", .held(expiry: nil)),
        ("held, dated", .held(expiry: later)),
        ("spent, uncounted", .spentUncounted),
        ("nothing", .nothing),
    ]

    // MARK: - T2: the ageing rule, stated apart from the code: alive within a week (the week itself
    // included) unless an expiry passed since the read; an "unknown since" ages the same way.

    var broken: [String: [String]] = [:]
    var cells = 0
    for shape in Shape.allCases {
        for expiryShape in Expiry.allCases {
            for (ageName, age) in ages {
                let stock = prior(shape, expiryShape, age: age)
                let name = "\(shape.rawValue), expiry \(expiryShape.rawValue), age \(ageName)"
                let alive = age <= staleAfter && (shape == .unknownSince || expiryShape != .lapsedSinceRead)
                let effective = grantStockEffective(stock, now: now)
                let wantEffective: GrantStock = shape != .unknownNever && alive ? stock : .unknown(since: nil)
                if effective != wantEffective { broken["ageing", default: []].append(name) }

                // MARK: T2: the transition table (main design §2.1), over the prior as it stands now.
                for (evidenceName, evidence) in evidences {
                    cells += 1
                    let want: GrantStock
                    switch (evidence, wantEffective) {
                    case (.count(let count, let expiry, _), _): want = .counted(count, expiry: expiry, at: now)
                    case (.spentUncounted, _): want = .unknown(since: now)
                    case (.nothing, _): want = wantEffective
                    case (.held(let newExpiry), .counted(let count, let expiry, let at, _)) where count.left > 0:
                        want = .counted(count, expiry: newExpiry ?? expiry, at: at, heldAt: now)
                    case (.held(let newExpiry), .held(let expiry, _)): want = .held(expiry: newExpiry ?? expiry, at: now)
                    case (.held(let newExpiry), _): want = .held(expiry: newExpiry, at: now)
                    }
                    if grantStockStep(stock, evidence, now: now) != want {
                        broken["table", default: []].append("\(name) x \(evidenceName)")
                    }
                }
            }
        }
    }
    expect(cells == Shape.allCases.count * Expiry.allCases.count * ages.count * evidences.count,
           "stock table: every cell ran (\(cells))")
    for rule in ["ageing", "table"] {
        let failed = broken[rule] ?? []
        for cell in failed.prefix(3) { print("STOCK \(rule): \(cell)") }
        expect(failed.isEmpty, "stock \(rule): \(failed.count) bad cell(s)")
    }

    // MARK: - T3: the normal form, written and read back, and read by the build before this one

    // HEAD 391482e8's reader, frozen: what an older app reads from a record this build writes.
    func legacyGrantsEffective(_ record: LimitResetRecord?, now: Date) -> LimitResetGrants? {
        guard let record, let observed = record.grantsObservedAt else { return nil }
        func current(_ clock: Date) -> Bool {
            if now.timeIntervalSince(clock) > limitResetStaleAfter { return false }
            guard let expiry = record.grantsFirstExpiry else { return true }
            return now < expiry || clock >= expiry
        }
        let countClock = record.grantsCountObservedAt.flatMap { current($0) ? $0 : nil }
        let left = countClock == nil ? nil : record.grantsLeft ?? record.grantKindLeft
        let held = record.grantsHeld == true && current(observed)
        guard left != nil || held else { return nil }
        return LimitResetGrants(left: left, leftIsKindOnly: record.grantsLeft == nil && left != nil,
                                kind: record.grantKind.flatMap(LimitResetGrantKind.init(rawValue:)),
                                held: held,
                                firstExpiry: record.grantsFirstExpiry.flatMap { $0 > now ? $0 : nil },
                                observedAt: (left == nil ? nil : countClock) ?? observed)
    }
    func drawn(_ grants: LimitResetGrants?) -> [ClaudeResetSummaryPart] {
        claudeResetSummary(state: .unknown, nextAvailableAt: nil, grants: grants, now: now)
    }
    var roundTrip: [String] = []
    var readers: [String] = []
    for shape in Shape.allCases {
        for expiryShape in Expiry.allCases {
            for (ageName, age) in ages {
                let stock = prior(shape, expiryShape, age: age)
                let name = "\(shape.rawValue), expiry \(expiryShape.rawValue), age \(ageName)"
                var record = LimitResetRecord(observedAt: now)
                project(stock, into: &record)
                if grantStock(lifting: record, now: now) != grantStockEffective(stock, now: now) { roundTrip.append(name) }
                if drawn(legacyGrantsEffective(record, now: now)) != drawn(limitResetGrantsEffective(record, now: now)) {
                    readers.append("new form: \(name)")
                }
            }
        }
    }
    // Every shape an older supervisor wrote (the grantchecks matrix's starting records), read by both.
    for (total, kindLeft) in [(Int?.none, Int?.none), (3, nil), (0, nil), (nil, 1)] {
        for hasCountClock in [true, false] {
            for heldToo in [true, false] {
                for expiryShape in Expiry.allCases {
                    for (ageName, age) in ages {
                        let clock = now - age
                        var record = LimitResetRecord(observedAt: clock)
                        (record.grantsLeft, record.grantKindLeft) = (total, kindLeft)
                        record.grantKind = kindLeft == nil ? nil : "full"
                        record.grantsHeld = heldToo || (total == nil && kindLeft == nil) ? true : nil
                        record.grantsObservedAt = clock
                        record.grantsCountObservedAt = hasCountClock ? clock : nil
                        switch expiryShape {
                        case .none: break
                        case .ahead: record.grantsFirstExpiry = now + day
                        case .lapsedSinceRead: record.grantsFirstExpiry = now - 60
                        case .passedBeforeRead: record.grantsFirstExpiry = clock - 60
                        }
                        if drawn(legacyGrantsEffective(record, now: now)) != drawn(limitResetGrantsEffective(record, now: now)) {
                            readers.append("old form: \(total.map(String.init) ?? "-")/\(kindLeft.map(String.init) ?? "-"), "
                                           + "clock \(hasCountClock), held \(heldToo), \(expiryShape.rawValue), \(ageName)")
                        }
                    }
                }
            }
        }
    }
    for cell in roundTrip.prefix(3) { print("STOCK round trip: \(cell)") }
    for cell in readers.prefix(3) { print("STOCK readers: \(cell)") }
    expect(roundTrip.isEmpty, "stock: every shape written and read back is itself, aged (\(roundTrip.count) bad)")
    expect(readers.isEmpty, "stock: the old and new readers draw every record alike (\(readers.count) bad)")

    // "Unknown since" is the clock alone, which the old reader draws as nothing, as the new one does.
    var onlyClock = LimitResetRecord(observedAt: now)
    project(.unknown(since: now - 3_600), into: &onlyClock)
    expect(onlyClock.grantsObservedAt == now - 3_600 && onlyClock.grantsLeft == nil && onlyClock.grantsHeld == nil
            && legacyGrantsEffective(onlyClock, now: now) == nil && limitResetGrantsEffective(onlyClock, now: now) == nil,
           "stock: 'unknown since' is written as the clock alone and drawn as nothing by either reader")

    runGrantStockTwoStepChecks()
}

/// Two facts in a row, read at three moments (B-5647, the line review of bc0259c2): every prior by
/// every first and second piece of evidence. One step per cell never saw a held line land on a count
/// and then only the count age out. The expectation comes from a model of the rules, not the code:
/// the newest fact still within the week wins, "held" does not eat a count that is still current, and
/// a clock that ages out takes only its own fact with it.
private func runGrantStockTwoStepChecks() {
    let t0 = Date(timeIntervalSince1970: 1_795_000_000)
    let hour: TimeInterval = 3_600, day: TimeInterval = 86_400
    enum Fact { case count(Int), held, unknown }
    func model(_ facts: [(Date, Fact)], at read: Date) -> (left: Int?, held: Bool)? {
        var state: (left: Int?, held: Bool)?
        for (clock, fact) in facts.sorted(by: { $0.0 < $1.0 }) where read.timeIntervalSince(clock) <= limitResetStaleAfter {
            switch fact {
            case .count(let left): state = (left, false)
            case .unknown: state = nil
            case .held: if (state?.left ?? 0) == 0 { state = (nil, true) }
            }
        }
        return state
    }
    func evidence(_ name: String, count: Int) -> (GrantEvidence, Fact?) {
        switch name {
        case "count": return (.count(.total(count), expiry: nil, spent: false), .count(count))
        case "zero": return (.count(.total(0), expiry: nil, spent: false), .count(0))
        case "held": return (.held(expiry: nil), .held)
        case "spent": return (.spentUncounted, .unknown)
        default: return (.nothing, nil)
        }
    }
    let names = ["count", "zero", "held", "spent", "nothing"]
    let priors: [(String, GrantEvidence?, Fact?)] = [
        ("unknown", nil, nil), ("3 left", .count(.total(3), expiry: nil, spent: false), .count(3)),
        ("0 left", .count(.total(0), expiry: nil, spent: false), .count(0)), ("held", .held(expiry: nil), .held),
    ]
    var cells = 0
    var broken: [String] = []
    for (priorName, priorEvidence, priorFact) in priors {
        let priorAt = t0 - hour
        let start = priorEvidence.flatMap { limitResetFold(nil, outcome: .grants($0), now: priorAt) }
        for first in names {
            for second in names {
                for gap in [day, 6 * day] {
                    let (e1, f1) = evidence(first, count: 2), (e2, f2) = evidence(second, count: 1)
                    let folded = limitResetFold(limitResetFold(start, outcome: .grants(e1), now: t0),
                                                outcome: .grants(e2), now: t0 + gap)
                    let facts = [(priorAt, priorFact), (t0, f1), (t0 + gap, f2)].compactMap { clock, fact in
                        fact.map { (clock, $0) }
                    }
                    let reads = [("both current", t0 + gap + hour), ("older aged", t0 + limitResetStaleAfter + hour),
                                 ("both aged", t0 + gap + limitResetStaleAfter + hour)]
                    for (readName, read) in reads {
                        cells += 1
                        let got = limitResetGrantsEffective(folded, now: read).map { ($0.left, $0.held) }
                        let want = model(facts, at: read)
                        if got?.0 != want?.left || got?.1 != want?.held {
                            broken.append("\(priorName) > \(first) > \(second) +\(Int(gap / day))d, \(readName): "
                                          + "got \(got.map { "\($0.0.map(String.init) ?? "-")/\($0.1)" } ?? "nil"), "
                                          + "want \(want.map { "\($0.left.map(String.init) ?? "-")/\($0.held)" } ?? "nil")")
                        }
                    }
                }
            }
        }
    }
    for cell in broken { print("TWOSTEP \(cell)") }
    expect(cells == 4 * 5 * 5 * 2 * 3, "two steps: every cell ran (\(cells))")
    expect(broken.isEmpty, "two steps: the newest current fact wins in every cell (\(broken.count) bad)")

    // The review's own replay: 2 left on day 0, a saved reset on day 6, read on days 6, 7 and 8.
    let count = limitResetSignal(inText: "5-hour limit reset · your weekly reset day stays Dec 1 at 5pm · 2 five-hour resets left")!
    let saved = limitResetSignal(inText: "You have a reset saved for when you reach a usage limit · run /limit-reset when you do")!
    let replay = limitResetFold(limitResetFold(nil, outcome: count, now: t0), outcome: saved, now: t0 + 6 * day)
    let days = [6.0, 7, 8].map { limitResetGrantsEffective(replay, now: t0 + $0 * day) }
    print("REPLAY bc0259c day 6/7/8 -> \(days.map { "\($0?.left.map(String.init) ?? "-")/\($0?.held ?? false)" })")
    expect(days[0]?.left == 2 && days[1]?.left == 2 && days[2]?.left == nil && days[2]?.held == true,
           "two steps: a saved reset on day 6 outlives the day-0 count on day 8")
}
