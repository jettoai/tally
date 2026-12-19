import Foundation

/// The Detailed panel's text and surface numbers, kept free of AppKit so the contrast arithmetic
/// can be asserted without a window (tests/panelcontrast). `PanelStyle` builds its dynamic colours
/// from these, so the numbers asserted are the numbers drawn.
///
/// WHY THERE IS AN ARITHMETIC AT ALL: the glass panel shows the desktop through it, so a grey word
/// has no fixed background. The check is made on the WORST desktop each appearance can meet (a pale
/// one under the dark panel, a dark one under the light panel) after the panel's own tint and the
/// card's fill are laid over it, which is what the reader's eye actually gets.
enum PanelPalette {
    typealias RGB = (r: Double, g: Double, b: Double)

    struct Appearance {
        /// Main text, secondary text, and the tertiary level kept for words nobody needs to read.
        var text: UInt32
        var text2: UInt32
        var text3: UInt32
        /// The column titles' own level: quieter than `text2`, still a word somebody reads (4.5:1).
        var colHead: UInt32 = 0x8A8A90
        /// Secondary text on the bare glass (the header's countdown): there is no card under it, so it
        /// is measured on the panel over the worst flat desktop and sits a level above `text2`.
        var glassText2: UInt32 = 0xD4D4D8
        /// The panel's opaque colour; the glass lays it over the desktop at `glassAlpha`.
        var panelSolid: UInt32
        var glassAlpha: Double
        /// The card's fill over the panel: a colour and how much of it.
        var cardFill: UInt32
        var cardAlpha: Double
        /// The gradient glass, halos, pills and controls (B-4169); the draft's other numbers.
        var skin: Skin = .dark
    }

    /// A colour and how much of it is laid on what is below.
    struct Tone {
        var hex: UInt32
        var alpha: Double = 1
    }

    /// Two ends of a gradient (the machine group tile, 140 degrees).
    struct Gradient {
        var from: UInt32
        var to: UInt32
    }

    /// A pill: its fill laid over the card, its word, and the dot some of them carry.
    struct Pill {
        var fill: Tone
        var ink: UInt32
        var dot: UInt32? = nil
    }

    /// Every colour of the re-skinned panel, per appearance, taken from the Opus draft's CSS and JS
    /// (panel.css / panel.js). Views read these through `PanelStyle` and the contrast test reads the
    /// same numbers, so what is asserted is what is drawn. Kept free of AppKit for that reason.
    ///
    /// Inks that did not clear their contrast on the worst flat desktop with a halo at its peak were
    /// moved away from their background by the least that passes (dark: the plan, status and
    /// suggestion pill words, `lowInk`, `text2`, `text3`, the Claude mark;
    /// light: the violet pill's word and the unselected switch word). Opacities were not touched.
    struct Skin {
        /// The glass: a 165 degree gradient of three stops, each laid at `alpha` over the blurred desktop.
        var stops: [UInt32]
        var alpha: Double
        /// The colour haloes behind the cards: first provider, second provider, violet (bottom left).
        var halos: [Tone]
        /// The panel's outer rim: a ring (light only), a ring, and a highlight along the top edge.
        var rimOuter: Tone
        var rimInner: Tone
        var rimTop: Tone
        /// The card over the panel, its edge, its top highlight and its soft shadow (light only).
        var card: Tone
        var cardEdge: Tone
        var cardTop: Tone
        var cardShadow: Tone
        /// The footer bar over the panel and its edge.
        var footer: Tone
        var footerEdge: Tone
        /// The line over the column titles, the groove under a bar or a ring, the hot row's wash.
        var colHeadLine: Tone
        var track: Tone
        var hotRow: Tone
        /// Inks per brand.
        var inkClaude: UInt32
        var inkCodex: UInt32
        var inkSpark: UInt32
        var inkWarn: UInt32
        /// A figure under 20% left, and the second line of a card head when its pace is off.
        var lowInk: UInt32
        var paceWarn: UInt32
        var violetPill: Pill
        var planClaude: Pill
        var planCodex: Pill
        var amberPill: Pill
        var greenPill: Pill
        var redPill: Pill
        var idlePill: Pill
        /// The segmented switch: track, its edge, the selected thumb, the thumb's top light, words.
        var seg: Tone
        var segEdge: Tone
        var segOn: Tone
        var segOnTop: Tone
        var segText: UInt32
        var segOnText: UInt32
        var tabDot: UInt32
        /// The round buttons and their icon.
        var chip: Tone
        var chipEdge: Tone
        var chipInk: UInt32
        /// The tile behind a machine group's icon (140 degrees).
        var tile: Gradient
        /// Design C's raised look. A card's second, softer shadow (light only). The selected thumb
        /// and the round buttons are a vertical gradient from their tone to `...To`, a 0.5pt top
        /// line and a small drop shadow; where the two ends match the gradient is flat.
        var cardShadowSoft = Tone(hex: 0x000000, alpha: 0)
        var segOnTo: UInt32 = 0xFFFFFF
        var segOnShadow = Tone(hex: 0x000000, alpha: 0)
        var chipTo: UInt32 = 0xFFFFFF
        var chipTop = Tone(hex: 0xFFFFFF, alpha: 0)
        var chipShadow = Tone(hex: 0x000000, alpha: 0)
        /// The card's opaque fill when transparency is off (Reduce Transparency / the solid style).
        var cardSolid: UInt32 = 0x272729

        /// Design C (2026-12-14): a glass shell (the system material under a 70% / 66% tint), opaque cards
        /// with a 0.5pt edge, a quiet rim, raised buttons. The cards and the footer are opaque on purpose:
        /// every word on them has one background whatever the desktop is.
        static let dark = Skin(
            stops: [0x101012, 0x101012, 0x101012], alpha: 0.70,
            halos: [Tone(hex: 0x000000, alpha: 0), Tone(hex: 0x000000, alpha: 0), Tone(hex: 0x000000, alpha: 0)],
            rimOuter: Tone(hex: 0xFFFFFF, alpha: 0), rimInner: Tone(hex: 0xFFFFFF, alpha: 0.12),
            rimTop: Tone(hex: 0xFFFFFF, alpha: 0.12),
            card: Tone(hex: 0x1B1B1E), cardEdge: Tone(hex: 0xFFFFFF, alpha: 0.07),
            cardTop: Tone(hex: 0xFFFFFF, alpha: 0.06), cardShadow: Tone(hex: 0x000000, alpha: 0),
            footer: Tone(hex: 0x1B1B1E), footerEdge: Tone(hex: 0xFFFFFF, alpha: 0.07),
            colHeadLine: Tone(hex: 0x303034), track: Tone(hex: MeterPalette.dark.grooveHex, alpha: MeterPalette.dark.grooveAlpha),
            hotRow: Tone(hex: 0xFF6E60, alpha: 0.07),
            inkClaude: 0xF18F66, inkCodex: 0x3FD6AE, inkSpark: 0xD4D4D8, inkWarn: 0xFFB45C,
            lowInk: 0xFF7A72, paceWarn: 0xFFB547,
            violetPill: Pill(fill: Tone(hex: 0xFFFFFF, alpha: 0.10), ink: 0xF4F4F6),
            planClaude: Pill(fill: Tone(hex: 0xFF7A4D, alpha: 0.16), ink: 0xFFA585),
            planCodex: Pill(fill: Tone(hex: 0x34D399, alpha: 0.14), ink: 0x6EE2B5),
            amberPill: Pill(fill: Tone(hex: 0xF7B446, alpha: 0.17), ink: 0xFFE5BC, dot: 0xFFC15C),
            greenPill: Pill(fill: Tone(hex: 0x34D399, alpha: 0.16), ink: 0x3DDC97, dot: 0x5BE095),
            redPill: Pill(fill: Tone(hex: 0xFF6E60, alpha: 0.16), ink: 0xFFD2CD, dot: 0xFF8A7E),
            idlePill: Pill(fill: Tone(hex: 0xFFFFFF, alpha: 0.08), ink: 0xE3E3E8, dot: 0xA8A8AE),
            seg: Tone(hex: 0x000000, alpha: 0.35), segEdge: Tone(hex: 0xFFFFFF, alpha: 0.07),
            segOn: Tone(hex: 0x45454A), segOnTop: Tone(hex: 0xFFFFFF, alpha: 0.18),
            segText: 0xD2D2D6, segOnText: 0xFFFFFF, tabDot: 0xFF7A6E,
            chip: Tone(hex: 0x34343A), chipEdge: Tone(hex: 0xFFFFFF, alpha: 0),
            chipInk: 0xE4E4E8,
            tile: Gradient(from: 0x8E7BFF, to: 0x5B45D6),
            segOnTo: 0x37373B, segOnShadow: Tone(hex: 0x000000, alpha: 0.55),
            chipTo: 0x29292E, chipTop: Tone(hex: 0xFFFFFF, alpha: 0.15), chipShadow: Tone(hex: 0x000000, alpha: 0.55))

        static let light = Skin(
            stops: [0xF4F4F6, 0xF4F4F6, 0xF4F4F6], alpha: 0.66,
            halos: [Tone(hex: 0x000000, alpha: 0), Tone(hex: 0x000000, alpha: 0), Tone(hex: 0x000000, alpha: 0)],
            rimOuter: Tone(hex: 0x000000, alpha: 0), rimInner: Tone(hex: 0x000000, alpha: 0.10),
            rimTop: Tone(hex: 0xFFFFFF, alpha: 0.85),
            card: Tone(hex: 0xFFFFFF), cardEdge: Tone(hex: 0x000000, alpha: 0.06),
            cardTop: Tone(hex: 0xFFFFFF, alpha: 0), cardShadow: Tone(hex: 0x000000, alpha: 0.05),
            footer: Tone(hex: 0xFFFFFF), footerEdge: Tone(hex: 0x000000, alpha: 0.06),
            colHeadLine: Tone(hex: 0xE2E2E6), track: Tone(hex: MeterPalette.light.grooveHex, alpha: MeterPalette.light.grooveAlpha),
            hotRow: Tone(hex: 0xDC3C28, alpha: 0.07),
            inkClaude: 0xA8441F, inkCodex: 0x096A52, inkSpark: 0x2C2C30, inkWarn: 0x985600,
            lowInk: 0xC0271F, paceWarn: 0xA35200,
            violetPill: Pill(fill: Tone(hex: 0x000000, alpha: 0.06), ink: 0x1C1C1E),
            planClaude: Pill(fill: Tone(hex: 0xE86030, alpha: 0.12), ink: 0xAA3C16),
            planCodex: Pill(fill: Tone(hex: 0x00966E, alpha: 0.11), ink: 0x0A6B50),
            amberPill: Pill(fill: Tone(hex: 0xDC8C14, alpha: 0.15), ink: 0x7E4600, dot: 0xB86E00),
            greenPill: Pill(fill: Tone(hex: 0x1E9650, alpha: 0.12), ink: 0x11643A, dot: 0x1E9150),
            redPill: Pill(fill: Tone(hex: 0xDC3C28, alpha: 0.12), ink: 0x9E1F14, dot: 0xC42B20),
            idlePill: Pill(fill: Tone(hex: 0x000000, alpha: 0.07), ink: 0x4F4F54, dot: 0x6E6E74),
            seg: Tone(hex: 0x000000, alpha: 0.06), segEdge: Tone(hex: 0x000000, alpha: 0),
            segOn: Tone(hex: 0xFFFFFF), segOnTop: Tone(hex: 0xFFFFFF, alpha: 0),
            segText: 0x28282C, segOnText: 0x1C1C1E, tabDot: 0x8A1A12,
            chip: Tone(hex: 0xFFFFFF), chipEdge: Tone(hex: 0x000000, alpha: 0.08),
            chipInk: 0x3E3E42,
            tile: Gradient(from: 0x7B63F2, to: 0x4B33C2),
            cardShadowSoft: Tone(hex: 0x000000, alpha: 0.08),
            segOnShadow: Tone(hex: 0x000000, alpha: 0.12),
            chipShadow: Tone(hex: 0x000000, alpha: 0.10), cardSolid: 0xEBEBED)
    }

    /// The text levels are neutral greys (B-4059; the B-4169 draft's violet lean is gone). The levels stay opaque on purpose (a translucent
    /// grey follows the desktop behind the glass), the secondary one is the draft's muted colour and
    /// the tertiary level (words nobody has to read) is derived to clear 3:1 (tests/panelcontrast).
    /// `panelSolid` and `glassAlpha` describe the FLAT tint that the pick panel and the view-options
    /// card still lay over their glass; the skin's gradient glass is `Skin.stops` / `Skin.alpha`.
    static let dark = Appearance(text: 0xF4F4F6, text2: 0xA2A2A8, text3: 0x8A8A90, colHead: 0x929298, glassText2: 0xD4D4D8,
                                 panelSolid: 0x1E1E22, glassAlpha: 0.92,
                                 cardFill: 0xFFFFFF, cardAlpha: 0.045, skin: .dark)
    static let light = Appearance(text: 0x1C1C1E, text2: 0x636368, text3: 0x74747A, colHead: 0x68686E, glassText2: 0x2C2C30,
                                  panelSolid: 0xF4F4F6, glassAlpha: 0.92,
                                  cardFill: 0xFFFFFF, cardAlpha: 0.60, skin: .light)

    /// Desktops the panel can sit on: dark, middle grey, pale, and the two extremes (the worst a flat
    /// colour can be; a blurred pattern only lands between them).
    static let wallpapers: [(name: String, hex: UInt32)] = [("dark", 0x202020), ("mid", 0x808080),
                                                            ("pale", 0xE8E8E8), ("white", 0xFFFFFF),
                                                            ("black", 0x000000)]

    /// The contrast each level has to reach on the worst desktop.
    static let minimumMain = 4.5
    static let minimumSecondary = 4.5
    static let minimumTertiary = 3.0

    static func rgb(_ hex: UInt32) -> RGB {
        (Double((hex >> 16) & 0xFF), Double((hex >> 8) & 0xFF), Double(hex & 0xFF))
    }

    static func over(_ top: RGB, _ alpha: Double, _ below: RGB) -> RGB {
        (top.r * alpha + below.r * (1 - alpha), top.g * alpha + below.g * (1 - alpha),
         top.b * alpha + below.b * (1 - alpha))
    }

    private static func linear(_ channel: Double) -> Double {
        let c = channel / 255
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    /// WCAG relative luminance.
    static func luminance(_ c: RGB) -> Double {
        0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b)
    }

    static func contrast(_ a: RGB, _ b: RGB) -> Double {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// What is behind a word on a card: the desktop, the panel's tint over it, the card's fill over that.
    static func cardBackground(_ mode: Appearance, wallpaper: UInt32) -> RGB {
        let panel = over(rgb(mode.panelSolid), mode.glassAlpha, rgb(wallpaper))
        return over(rgb(mode.cardFill), mode.cardAlpha, panel)
    }

    /// Main, secondary and tertiary contrast on the card, on one desktop.
    static func levels(_ mode: Appearance, wallpaper: UInt32) -> (main: Double, secondary: Double, tertiary: Double) {
        let bg = cardBackground(mode, wallpaper: wallpaper)
        return (contrast(rgb(mode.text), bg), contrast(rgb(mode.text2), bg), contrast(rgb(mode.text3), bg))
    }

    // MARK: Skin arithmetic

    static func rgb(_ tone: Tone) -> RGB { rgb(tone.hex) }

    /// The panel's glass at one of its three stops over a flat desktop, then optionally one halo at
    /// its peak (the worst place under a halo is its centre).
    static func skinPanel(_ mode: Appearance, wallpaper: UInt32, stop: Int, halo: Int? = nil) -> RGB {
        let glass = over(rgb(mode.skin.stops[stop]), mode.skin.alpha, rgb(wallpaper))
        guard let halo else { return glass }
        let tone = mode.skin.halos[halo]
        return over(rgb(tone.hex), tone.alpha, glass)
    }

    /// A card over that panel.
    static func skinCard(_ mode: Appearance, wallpaper: UInt32, stop: Int, halo: Int? = nil) -> RGB {
        over(rgb(mode.skin.card), mode.skin.card.alpha, skinPanel(mode, wallpaper: wallpaper, stop: stop, halo: halo))
    }

    /// The footer bar over that panel.
    static func skinFooter(_ mode: Appearance, wallpaper: UInt32, stop: Int, halo: Int? = nil) -> RGB {
        over(rgb(mode.skin.footer), mode.skin.footer.alpha, skinPanel(mode, wallpaper: wallpaper, stop: stop, halo: halo))
    }

    /// Lay a tone over a background.
    static func over(_ tone: Tone, _ below: RGB) -> RGB { over(rgb(tone.hex), tone.alpha, below) }
}
