import Foundation

// B-5341: the pinned strips' hover highlight sits the same distance from the strip's edge on all four
// sides, the ink does not move, the strip does not change size, and the close button answers a press
// in a 20 point square from the window's corner. Compiled with Tally/Core/PinnedStripGeometry.swift.
// `legacy` is the numbers at a0ca55ac; every predicate that must tell the old layout from the new one
// is run against both, so a pass here also shows the predicate can fail.
private typealias G = PinnedStripGeometry
private var failures = 0

private func check(_ name: String, _ ok: Bool) {
    print("\(ok ? "PASS" : "FAIL"): \(name)")
    if !ok { failures += 1 }
}

private func legacy(_ form: G.Form, vertical: Bool) -> G.Layout {
    switch form {
    case .labeled:
        return G.Layout(outerGap: G.Sides(top: 1.5, leading: 4, bottom: 1.5, trailing: 3),
                        cellPadding: G.Sides(top: 4, leading: 4, bottom: 4, trailing: 4),
                        highlightOutset: 0, sameProviderSeparator: vertical ? 2 : 4,
                        otherProviderSeparator: vertical ? 11 : 13, highlightRadius: 7,
                        contentInk: G.Sides(top: 2.5, leading: 0, bottom: 2.5, trailing: 1))
    case .rings:
        return G.Layout(outerGap: vertical ? G.Sides(top: 5, leading: 8, bottom: 5, trailing: 8)
                                           : G.Sides(top: 8, leading: 5, bottom: 8, trailing: 5),
                        cellPadding: vertical ? G.Sides(top: 3, leading: 0, bottom: 3, trailing: 0)
                                              : G.Sides(top: 0, leading: 3, bottom: 0, trailing: 3),
                        highlightOutset: 2, sameProviderSeparator: 0, otherProviderSeparator: 9,
                        highlightRadius: 7, contentInk: G.Sides(top: 0, leading: 0, bottom: 0, trailing: 0))
    }
}

// Labeled content: 62 wide, `labeledHeight` tall (text decides; it cancels out of every comparison).
private let labeledHeight: CGFloat = 45

private struct Strip {
    let name: String
    let form: G.Form
    let vertical: Bool
    func content() -> CGSize {
        form == .labeled ? CGSize(width: G.labeledContentWidth, height: labeledHeight)
                         : CGSize(width: G.ringDiameter, height: G.ringDiameter)
    }
}

private let strips = [Strip(name: "labeled horizontal", form: .labeled, vertical: false),
                      Strip(name: "labeled vertical", form: .labeled, vertical: true),
                      Strip(name: "rings horizontal", form: .rings, vertical: false),
                      Strip(name: "rings vertical", form: .rings, vertical: true)]

private func alongPair(_ s: G.Sides, _ vertical: Bool) -> (CGFloat, CGFloat) {
    vertical ? (s.top, s.bottom) : (s.leading, s.trailing)
}
private func crossPair(_ s: G.Sides, _ vertical: Bool) -> (CGFloat, CGFloat) {
    vertical ? (s.leading, s.trailing) : (s.top, s.bottom)
}

private func cellAlong(_ l: G.Layout, _ strip: Strip) -> CGFloat {
    let pad = alongPair(l.cellPadding, strip.vertical)
    return pad.0 + (strip.vertical ? strip.content().height : strip.content().width) + pad.1
}

/// Separators between n cells: the pattern repeats [other, same, other, ...] so both widths are used.
private func separators(_ l: G.Layout, count n: Int) -> [CGFloat] {
    (0..<max(0, n - 1)).map { $0 % 2 == 0 ? l.otherProviderSeparator : l.sameProviderSeparator }
}

private func stripLength(_ l: G.Layout, _ strip: Strip, cells n: Int) -> CGFloat {
    let gap = alongPair(l.outerGap, strip.vertical)
    return gap.0 + CGFloat(n) * cellAlong(l, strip) + separators(l, count: n).reduce(0, +) + gap.1
}

private func inkStart(_ l: G.Layout, _ strip: Strip, cell k: Int) -> CGFloat {
    let gap = alongPair(l.outerGap, strip.vertical).0
    let ink = alongPair(l.contentInk, strip.vertical).0, pad = alongPair(l.cellPadding, strip.vertical).0
    return gap + CGFloat(k) * cellAlong(l, strip) + separators(l, count: k + 1).reduce(0, +) + pad + ink
}

private func thickness(_ l: G.Layout, _ strip: Strip) -> CGFloat {
    let gap = crossPair(l.outerGap, strip.vertical), pad = crossPair(l.cellPadding, strip.vertical)
    let content = strip.vertical ? strip.content().width : strip.content().height
    return gap.0 + pad.0 + content + pad.1 + gap.1
}

private func windowSize(_ l: G.Layout, _ strip: Strip) -> CGSize {
    let length = stripLength(l, strip, cells: 1), t = thickness(l, strip)
    return strip.vertical ? CGSize(width: t, height: length) : CGSize(width: length, height: t)
}

private func outerRadius(_ strip: Strip) -> CGFloat { G.outerRadius(strip.form) }
private func expectedDistance(_ strip: Strip) -> CGFloat { strip.form == .labeled ? 4 : 5 }

private func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.01 }

// Predicates a layout must satisfy. Each takes a layout and says whether it does.
private func highlightUniform(_ l: G.Layout, _ s: Strip) -> Bool { G.highlightToEdge(l).isUniform() }
private func highlightDistance(_ l: G.Layout, _ s: Strip) -> Bool {
    let h = G.highlightToEdge(l), d = expectedDistance(s)
    return [h.top, h.leading, h.bottom, h.trailing].allSatisfy { near($0, d) }
}
private func highlightConcentric(_ l: G.Layout, _ s: Strip) -> Bool {
    near(l.highlightRadius, outerRadius(s) - G.highlightToEdge(l).top)
}
/// The hairline between two providers' cells is as far from the ink on its one side as on the other.
private func hairlineCentered(_ l: G.Layout, _ s: Strip) -> Bool {
    let ink = alongPair(l.contentInk, s.vertical), pad = alongPair(l.cellPadding, s.vertical)
    return near(ink.1 + pad.1 + l.otherProviderSeparator / 2, l.otherProviderSeparator / 2 + pad.0 + ink.0)
}

func geometryChecks() -> Int {
    for s in strips {
        let old = legacy(s.form, vertical: s.vertical), new = G.layout(s.form, vertical: s.vertical)

        // Shipping meets the contract; the old layout must not (the predicate tells them apart).
        let contract: [(String, (G.Layout, Strip) -> Bool, Bool)] = [
            ("G1 highlight is equidistant from the edge", highlightUniform, true),
            ("G2 highlight distance is \(expectedDistance(s))", highlightDistance, true),
            ("G7 highlight radius is concentric with the strip", highlightConcentric, true),
            ("G8 hairline sits midway between the two inks", hairlineCentered, s.form == .labeled && !s.vertical),
        ]
        for (name, predicate, mustTellApart) in contract {
            check("\(name), \(s.name), shipping", predicate(new, s))
            if mustTellApart { check("\(name), \(s.name), legacy is told apart", !predicate(old, s)) }
        }
        if s.form == .labeled && s.vertical || s.form == .rings {
            check("G8 hairline centred, \(s.name), legacy and shipping", hairlineCentered(old, s) && hairlineCentered(new, s))
        }

        // Nothing but the highlight moves.
        let ink = G.inkToEdge(new)
        check("G3 ink is 8 from every edge, \(s.name)",
              [ink.top, ink.leading, ink.bottom, ink.trailing].allSatisfy { near($0, G.edge) })
        for n in 1...4 {
            check("G4 strip length for \(n) cells unchanged, \(s.name)",
                  near(stripLength(new, s, cells: n), stripLength(old, s, cells: n)))
            check("G5 ink start of cell \(n - 1) unchanged, \(s.name)",
                  near(inkStart(new, s, cell: n - 1), inkStart(old, s, cell: n - 1)))
        }
        check("G6 strip thickness unchanged, \(s.name)", near(thickness(new, s), thickness(old, s)))

        // The close button.
        let radius = outerRadius(s)
        let hit = G.closeHitRect, disc = G.closeVisualRect(radius: radius)
        let window = windowSize(new, s)
        check("C1 close hit area is at least 20 x 20, \(s.name)", hit.width >= 20 && hit.height >= 20)
        let oldHit = disc   // the old hit area was the disc itself
        check("C1 close hit area, \(s.name), legacy is told apart", !(oldHit.width >= 20 && oldHit.height >= 20))
        check("C2 close hit area is inside the window, \(s.name)",
              hit.minX >= 0 && hit.minY >= 0 && hit.maxX <= window.width && hit.maxY <= window.height)
        check("C3 disc is inside the hit area, \(s.name)", hit.contains(disc))
        check("C4 disc is 8 across with its centre on the corner arc at 45 degrees, \(s.name)",
              near(disc.width, 8) && near(disc.height, 8)
                && near(disc.midX, radius * (1 - 1 / 2.0.squareRoot())) && near(disc.midY, disc.midX))
        check("C5 disc is inside the window, \(s.name)", disc.minX >= 0 && disc.minY >= 0)
    }
    return failures
}
