import Foundation

// The meter palette checks of panelcontrast, split out of main.swift for file size. They use the
// helpers main.swift defines (check, read, appearances, meter, onCard, hotCard, marks, words) and run
// from there, so the output order and the count are unchanged.

func runSpentGrooveChecks() {
    // A spent window's groove and its small-ring track are the exhausted grey laid at a near-solid
    // alpha over what is under them, so the dim track must still read as a shape (3:1) on every card and
    // desktop, and on the menu bar button's snapshot base (dark white 0.11, light white 0.93).
    func spentGrooveWorst(_ mode: PanelPalette.Appearance, hex: UInt32, alpha: Double) -> Double {
        var worst = Double.greatestFiniteMagnitude
        for wall in PanelPalette.wallpapers {
            for stop in 0..<mode.skin.stops.count {
                for halo in [nil, 0, 1, 2] as [Int?] {
                    for background in [onCard, hotCard] {
                        let card = background(mode, wall.hex, stop, halo)
                        let groove = PanelPalette.over(PanelPalette.rgb(hex), alpha, card)
                        worst = min(worst, PanelPalette.contrast(groove, card))
                    }
                }
            }
        }
        return worst
    }
    print("a spent window's grey groove and ring track read as a shape")
    for (name, mode) in appearances {
        let set = meter(mode)
        let groove = spentGrooveWorst(mode, hex: set.exhausted, alpha: set.exhaustedGrooveAlpha)
        check(groove >= marks, "\(name) spent groove on the card \(String(format: "%.2f", groove)) >= 3")
        let base = PanelPalette.rgb(name == "dark" ? 0x1C1C1C : 0xEDEDED)
        let track = PanelPalette.contrast(PanelPalette.over(PanelPalette.rgb(set.exhausted),
                                                            MeterPalette.smallRingExhaustedTrackAlpha, base), base)
        check(track >= marks, "\(name) spent ring track on the menu bar base \(String(format: "%.2f", track)) >= 3")
    }
    // The check has teeth: the first candidate greys (dark 0x5A5A60, light 0xB4B4BA) fail it.
    check(spentGrooveWorst(PanelPalette.dark, hex: 0x5A5A60, alpha: 0.95) < marks
              && spentGrooveWorst(PanelPalette.light, hex: 0xB4B4BA, alpha: 0.95) < marks,
          "a too-dim spent grey is caught")
    // A healthy bar's neutral fill is a graphic, so it needs 3:1 against its own groove (the dark groove
    // and the light one), on the card it sits in and in the solid style. It now fills only while a
    // redeemed reset settles.
    print("the settling-reset neutral bar fill reads against its groove")
    for (name, mode) in appearances {
        let set = meter(mode)
        let c = PanelPalette.contrast(PanelPalette.rgb(set.neutral), PanelPalette.rgb(set.grooveHex))
        check(c >= marks, "\(name) neutral bar fill \(String(format: "%.2f", c)) >= 3 on its groove")
    }
}

func runMeterPaletteChecks() {
    // ONE METER PALETTE (B-4059, design B): the numbers Albert picked, each clearing its own background,
    // and every surface that draws a bar or a ring reading them rather than a colour of its own.
    print("one meter palette")
    check(MeterPalette.dark.normal == 0x34D399 && MeterPalette.dark.warning == 0xFFA826
              && MeterPalette.dark.critical == 0xFF5A52 && MeterPalette.dark.exhausted == 0x7D7D83
              && MeterPalette.dark.alarmInk == 0xFF7A72 && MeterPalette.dark.grooveHex == 0x2A2A2E
              && MeterPalette.dark.grooveAlpha == 1 && MeterPalette.dark.exhaustedGrooveAlpha == 0.95
              && MeterPalette.dark.neutral == 0xA8A8AD,
          "dark set is design C")
    check(MeterPalette.light.normal == 0x1E9A5A && MeterPalette.light.warning == 0xC26A00
              && MeterPalette.light.critical == 0xD9342B && MeterPalette.light.exhausted == 0x77777D
              && MeterPalette.light.alarmInk == 0xC0271F && MeterPalette.light.grooveHex == 0xECECEF
              && MeterPalette.light.grooveAlpha == 1 && MeterPalette.light.exhaustedGrooveAlpha == 0.95
              && MeterPalette.light.neutral == 0x84848A,
          "light set is design C")
    check(MeterPalette.smallRingTrackAlpha == 0.28 && MeterPalette.smallRingExhaustedTrackAlpha == 0.95,
          "the 22pt rings' track opacities")
    for (name, set, base) in [("dark", MeterPalette.dark, UInt32(0x000000)), ("light", MeterPalette.light, UInt32(0xFFFFFF))] {
        for (state, hex) in [("plenty", set.normal), ("low", set.warning), ("near empty", set.critical), ("used up", set.exhausted)] {
            let c = PanelPalette.contrast(PanelPalette.rgb(hex), PanelPalette.rgb(base))
            check(c >= 3, "\(name) \(state) fill \(String(format: "%.2f", c)) >= 3 on its own background")
        }
        let ink = PanelPalette.contrast(PanelPalette.rgb(set.alarmInk), PanelPalette.rgb(base))
        check(ink >= 4.5, "\(name) alarm figure \(String(format: "%.2f", ink)) >= 4.5")
    }
    check(PanelPalette.dark.skin.track.hex == MeterPalette.dark.grooveHex
              && PanelPalette.dark.skin.track.alpha == MeterPalette.dark.grooveAlpha
              && PanelPalette.light.skin.track.hex == MeterPalette.light.grooveHex
              && PanelPalette.light.skin.track.alpha == MeterPalette.light.grooveAlpha,
          "the skin's groove is the meter palette's")
    // Every surface that draws a meter reads the one palette, and none keeps a colour of its own.
    let meterSites: [(String, [String])] = [
        // The list row fills every state in its colour (neutral only while a reset settles), grooves in
        // the state's groove, and reads a spent figure and countdown in the quiet text2.
        ("Tally/Views/AccountListRowView+Meters.swift",
         ["facts.isSettlingReset ? PanelStyle.barNeutral : metric.severity.color", "metric.severity.groove", "figureInk",
          "metric.severity.figureInk ?? (metric.severity == .exhausted ? PanelStyle.text2 : PanelStyle.text)",
          "? PanelStyle.text2 : nil"]),
        ("Tally/Views/PoolRingView.swift",
         ["severity.color", "severity.groove",
          "severity.figureInk ?? (severity == .exhausted ? PanelStyle.text2 : PanelStyle.text)"]),
        ("Tally/Views/MetricRowView.swift", ["metric.severity.color", "metric.severity.groove", "metric.severity.figureInk ?? Color.secondary"]),
        ("Tally/Views/SettingsAccountRowCompact.swift", ["metric.severity.color", "metric.severity.groove"]),
        ("Tally/Views/UsageLayoutParts.swift", ["severity.color", "severity.groove"]),
        ("Tally/Views/ProviderCardHeader.swift", ["PoolRingView(fraction: shown / 100, severity: severity,"]),
        ("Tally/MenuBar/MenuBarStrip.swift", ["severity.color(in: scheme)", "smallRingTrackOpacity"]),
        ("Tally/Views/PinnedCompactView.swift", ["severity.color", "smallRingTrackOpacity"]),
        ("Tally/Views/FleetStripView.swift", ["severity.color", "severity.groove"]),
    ]
    let ownColours = ["brandGradient", "LinearGradient(", "PanelStyle.track", "PanelStyle.red", "PanelStyle.amber",
                      "TallyColor.normal", "TallyColor.warning", "TallyColor.critical", ".opacity(0.28)"]
    for (file, needs) in meterSites {
        let source = read(file)
        check(!source.isEmpty && needs.allSatisfy { source.contains($0) }, "\(file) reads the meter palette")
        check(ownColours.allSatisfy { !source.contains($0) }, "\(file) keeps no meter colour of its own")
    }
    let rowSource = read("Tally/Views/AccountListRowView.swift")
    check(rowSource.contains(".fill(MetricSeverity.exhausted.color)") && !rowSource.contains("PanelStyle.red"),
          "the spent row's wall is the meter palette's spent grey")
    // No healthy-grey exception any more: the row's fill never branches on isAtOrPastCritical, the
    // ledger keeps no calm tint, and a spent number never wears the alarm red.
    let metersSource = read("Tally/Views/AccountListRowView+Meters.swift")
    check(!metersSource.contains("isAtOrPastCritical") && !metersSource.contains("alarmInk"),
          "the list row has no healthy-grey branch and no alarm red for a spent window")
    check(!read("Tally/Views/UsageLayoutParts.swift").contains("calmWhenHealthy")
              && !read("Tally/Views/UsageLedgerView.swift").contains("calmWhenHealthy")
              && !read("Tally/Views/UsageLedgerView.swift").contains("LayoutTint")
              && !read("Tally/Views/UsageTrayView.swift").contains("LayoutTint"),
          "the ledger and the tray keep no calm tint of their own")
    check(!read("Tally/Views/PoolRingView.swift").contains("TallyColor.alarmInk"),
          "the pool ring's caption is the quiet text for a spent window")
    let styleSource = read("Tally/Views/TallyVisualStyle.swift")
    check(["static let normal = Color(nsColor: MeterColor.dynamic { $0.normal })",
           "static let warning = Color(nsColor: MeterColor.dynamic { $0.warning })",
           "static let critical = Color(nsColor: MeterColor.dynamic { $0.critical })",
           "static let exhausted = Color(nsColor: MeterColor.dynamic { $0.exhausted })"].allSatisfy { styleSource.contains($0) },
          "the shared state colours are the meter palette's")
    check(styleSource.contains("var figureInk: Color? { self == .critical ? TallyColor.alarmInk : nil }"),
          "only a critical figure wears the alarm ink")
    check(!read("Tally/Views/PanelStyle.swift").contains("brandGradient"), "the panel has no brand gradient left")
}
