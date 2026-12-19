import Foundation

/// THE ONE SET OF METER COLOURS (B-4059, design B). Every bar and ring that says how much of a
/// window is left reads its state colour from here: the Detailed panel's rows and pool ring, the
/// menu bar rings, the pinned panel's rings and the fleet bar. Pure numbers and free of AppKit,
/// like `PanelPalette`, so a test asserts exactly what is drawn.
///
/// Two sets rather than one colour per state: the dark set is lightened and the light set
/// darkened, so each colour clears 3:1 on its own background (pure black, pure white). One colour
/// for both would have to sit at a middle lightness that reads muddy on black.
///
/// The thresholds are `MetricSeverity.fromUsedPercent`'s: 50% or more left is green, under 50%
/// amber, under 20% red, and spent (100% used) a dim grey, so a used-up window reads as switched
/// off while it waits for its reset rather than as another alarm. Every surface draws all four.
struct MeterPalette: Equatable {
    /// Arc and bar fill per state.
    var normal: UInt32
    var warning: UInt32
    var critical: UInt32
    var exhausted: UInt32
    /// The figure of a critical window (a ring's numeral, a row's figure); a healthy or a spent one
    /// keeps the surface's own text colour.
    var alarmInk: UInt32
    /// The groove under every bar and ring.
    var grooveHex: UInt32
    var grooveAlpha: Double
    /// A spent window's groove: the exhausted grey at this opacity, near solid, so an empty ring or
    /// bar still reads as a full dim track. The shape (a full grey groove) is what tells it from
    /// "near empty".
    var exhaustedGrooveAlpha: Double
    /// The fill of a bar whose window is waiting on a redeemed reset to settle: neither a state nor
    /// an alarm, so no state colour.
    var neutral: UInt32

    // Design C (2026-12-14): solid grooves, a slightly cooler green and a redder red.
    static let dark = MeterPalette(normal: 0x34D399, warning: 0xFFA826, critical: 0xFF5A52,
                                   exhausted: 0x7D7D83, alarmInk: 0xFF7A72,
                                   grooveHex: 0x2A2A2E, grooveAlpha: 1, exhaustedGrooveAlpha: 0.95,
                                   neutral: 0xA8A8AD)
    static let light = MeterPalette(normal: 0x1E9A5A, warning: 0xC26A00, critical: 0xD9342B,
                                    exhausted: 0x77777D, alarmInk: 0xC0271F,
                                    grooveHex: 0xECECEF, grooveAlpha: 1, exhaustedGrooveAlpha: 0.95,
                                    neutral: 0x84848A)

    static func of(dark: Bool) -> MeterPalette { dark ? .dark : .light }

    /// The 22pt rings (menu bar, pinned panel) draw their track in the state colour itself, faint.
    /// A spent ring's track is near solid grey, so a ring with no arc left still reads as a dim ring.
    static let smallRingTrackAlpha = 0.28
    static let smallRingExhaustedTrackAlpha = 0.95
}
