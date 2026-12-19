import SwiftUI

/// The same spacing along each edge keeps the grabbed ring under the cursor on turns.
enum EdgeStripMetrics {
    static let width: CGFloat = 44
    static let top: CGFloat = 16
    static let ringDiameter: CGFloat = 28
    static let ringLine: CGFloat = 2.5
    static let pitch: CGFloat = 38
    /// Keep the outer icons clear of both shoulders without changing the pitch on turns.
    static let endPadding: CGFloat = 8
    static let replyLength: CGFloat = 42
    static let stripCorner: CGFloat = 15
    // The reply icon's centreline must reach the flat face between the corners.
    static let cardCorner = replyLength / 2
    static let slack: CGFloat = top
    /// Space for 100% and the gap beside the title, even when the reading changes.
    static let headingFigure: CGFloat = 42

    static func ringCenterY(_ i: Int) -> CGFloat { top + endPadding + 2 + (CGFloat(i) + 0.5) * pitch }
    static func bodyBottom(rings n: Int) -> CGFloat { top + endPadding + 4 + CGFloat(n) * pitch }
    static func stripEnd(rings n: Int) -> CGFloat { bodyBottom(rings: n) + replyLength + endPadding }
}

/// Dark and light inks of the design; each resolves with the window's appearance.
enum EdgePalette {
    private static func dynamic(_ dark: UInt32, _ light: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let v = isDark ? dark : light
            return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                           blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        })
    }

    static let ink = dynamic(0x050607, 0xFDFDFE)
    static let primary = dynamic(0xF5F5F7, 0x17181A)
    static let secondary = dynamic(0xBEC0C5, 0x4C4F55)
    static let groove = dynamic(0x303235, 0xE1E3E6)
    static let warn = dynamic(0xFFB447, 0x995100)
    static let bad = dynamic(0xFF625E, 0xC52D32)

    static func identity(_ providerID: String) -> Color {
        switch providerID {
        case "claude": dynamic(0xEFA5E9, 0xA7479F)
        case "codex": dynamic(0x55DCC2, 0x007D6B)
        default: dynamic(0xC1CAD5, 0x536375)
        }
    }
}
