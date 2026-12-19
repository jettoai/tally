import Foundation

// The edge strip's ring total against the panel's: one rule, two surfaces. The strip asks Rust
// (`edgeRing`) over facts from `EdgeStripFacts`; the panel asks `FleetMath.weighted`. A login that
// expired but still has a fresh reading counts in both; a held-over reading and an account without a
// weekly window count in neither. Expected values are worked by hand.
func runEdgeStripTests() {
    func seat(_ id: String, left: Double?, provider: String = "claude", plan: String? = nil, key: String? = nil,
              stale: Bool = false) -> AccountUsage {
        var a = AccountUsage(id: id, providerID: provider, accountLabel: id, planName: plan, planKey: key,
                             metrics: left.map { [metric(.weeklyAll, used: 100 - $0)] } ?? [metric(.session, used: 10)],
                             refreshedAt: now)
        a.isStale = stale
        return a
    }
    func both(_ accounts: [AccountUsage], expired: Set<String>, provider: String = "claude") -> (strip: Int?, panel: Int?) {
        let ring = EdgeStripFacts.ring(accounts, isExpired: { expired.contains($0) }, runsDry: false, showUsed: false)
        let panel = FleetMath.weighted(accounts: accounts)[provider]
        return (ring.left.map(Int.init), panel.map { Int($0.remainingPercent) })
    }

    // c3: login expired, reading fresh. c4: held over, login also gone. c5: held over. c6: no weekly window.
    let set = [seat("c1", left: 49), seat("c2", left: 17), seat("c3", left: 100),
               seat("c4", left: 100, stale: true), seat("c5", left: 75, stale: true), seat("c6", left: nil)]
    let r = both(set, expired: ["c3", "c4"])
    expect(r.strip == 55 && r.panel == 55, "edge strip 1 expired-but-fresh counts, held-over and weekly-less do not: (49+17+100)/3 = 55 on both surfaces")

    // The same set without the expiry flags: nothing moves, the flag never changes a total.
    let plain = both(set, expired: [])
    expect(plain.strip == 55 && plain.panel == 55, "edge strip 2 the login flag does not change the total")

    // Every reading held over: no figure on either surface.
    let none = both([seat("s1", left: 50, stale: true), seat("s2", left: 60, stale: true)], expired: ["s1"])
    expect(none.strip == nil && none.panel == nil, "edge strip 3 all held over gives no figure on both")

    // Mixed plans: Pro (x20) at 78 and Team (x1) at 100 = 1660/21 = 79.05 -> 79.
    let mixed = [seat("x1", left: 78, provider: "codex", plan: "Pro", key: "pro"),
                 seat("x2", left: 100, provider: "codex", plan: "Team", key: "team")]
    let m = both(mixed, expired: ["x2"], provider: "codex")
    expect(m.strip == 79 && m.panel == 79, "edge strip 4 mixed plans weigh by multiple on both: 1660/21 = 79")

    // A plan with no published multiple: neither surface guesses.
    let unknown = mixed + [seat("x3", left: 40, provider: "codex", plan: "Mystery", key: "mystery")]
    let u = both(unknown, expired: [], provider: "codex")
    expect(u.strip == nil && u.panel == nil, "edge strip 5 an unweighable plan gives no figure on both")

    // The login still turns the icon even though the sum keeps the account.
    let ring = EdgeStripFacts.ring(set, isExpired: { $0 == "c3" }, runsDry: false, showUsed: false)
    expect(ring.attention && ring.reasons.contains(.loginExpired), "edge strip 6 an expired login turns the icon")
}

// The controller is not compiled into this harness, so the ring-list reset is pinned on its source:
// when the providerID sequence of the rings changes (the pinned or open card's index would now name
// another provider, or none), refresh() clears the hover state BEFORE it writes the new rings, and
// hide() clears through the same function. Removing the call in refresh() turns edge strip 7 red.
func runEdgeStripControllerSourceTests() {
    guard let src = try? String(contentsOfFile: "Tally/MenuBar/EdgeStripController.swift", encoding: .utf8) else {
        return expect(false, "edge strip 7 EdgeStripController.swift is readable from the repo root")
    }
    func body(_ name: String) -> String {
        guard let start = src.range(of: "func \(name)("),
              let end = src.range(of: "\n    }\n", range: start.upperBound..<src.endIndex) else { return "" }
        return String(src[start.lowerBound..<end.upperBound])
    }
    let refresh = body("refresh"), hide = body("hide"), reset = body("resetHover")

    // Pinned Claude, then the last Claude account goes: [claude, codex] -> [codex] must not leave
    // state.pinned = 0 naming Codex. Same for any list that grows: the index would name another ring.
    let compare = refresh.range(of: "map(\\.providerID)")
    let call = refresh.range(of: "resetHover()")
    let write = refresh.range(of: "state.rings = ")
    expect(compare != nil && call != nil && write != nil && compare!.lowerBound < call!.lowerBound
           && call!.lowerBound < write!.lowerBound,
           "edge strip 7 refresh() compares the providerID sequence and resets the hover before it writes the new rings")
    expect(hide.contains("resetHover()"), "edge strip 8 hide() clears through the same resetHover()")
    let cleared = ["timer?.invalidate()", "timer = nil", "hover = FfiEdgeHoverState(shown: nil, pinned: nil, pending: nil)",
                   "state.shown = nil", "state.pinned = nil", "region = .outside", "stopFollowing()"]
    expect(!reset.isEmpty && cleared.allSatisfy { reset.contains($0) },
           "edge strip 9 resetHover() drops the timer, hover, shown, pinned and region and stops the global monitor")
    expect(body("makePanel").contains(".stationary") && body("makePanel").contains(".canJoinAllSpaces")
           && body("makePanel").contains(".fullScreenAuxiliary"),
           "edge strip 10 the strip stays stationary in Mission Control and joins full-screen Spaces")
    expect(refresh.contains("if !panel.isVisible { panel.orderFrontRegardless() }")
           && refresh.components(separatedBy: "orderFrontRegardless").count == 2,
           "edge strip 11 readings do not raise an already visible window")
    let panel = (try? String(contentsOfFile: "Tally/MenuBar/EdgeStripPanel.swift", encoding: .utf8)) ?? ""
    expect(body("apply").contains("panel.setFrame(frame, display: true, animate: false)")
           && panel.contains("constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }"),
           "edge strip 12 only the strip places its window and it never animates the frame across displays")
}
