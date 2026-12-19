import CoreGraphics
import Foundation

// Asserts the usage panel's width arithmetic (Tally/Core/PanelGeometry.swift): the widths each
// column count produces, the card those widths are built to hold, and the one rule the whole file
// exists for - the panel never asks for more width than the display it opens on can give.

var failures = 0

func check(_ condition: Bool, _ label: String) {
    if condition {
        print("  ok   \(label)")
    } else {
        print("  FAIL \(label)")
        failures += 1
    }
}

func check(_ actual: CGFloat, _ expected: CGFloat, _ label: String, tolerance: CGFloat = 0.001) {
    check(abs(actual - expected) <= tolerance, "\(label) (got \(actual), want \(expected))")
}

/// The comfortable list row, copied from `AccountListRowView` - the view lives in the app target
/// and this harness compiles the geometry alone (same shape as tests/windowanchor); pinned below.
let listRowWidth: CGFloat = 564

/// `ScreenFitStack.maxWidth(on:)`, the reading the panel is bounded by: the display's usable width
/// less the margin the surface keeps off the edges, and never below one comfortable column.
func usableWidth(display: CGFloat) -> CGFloat { max(480, display - 64) }

print("panel widths, card density")
check(PanelGeometry.cardPanelWidth(columns: 1), 380, "one column is a reading width")
check(PanelGeometry.cardPanelWidth(columns: 2), 560, "two columns")
check(PanelGeometry.cardPanelWidth(columns: 3), 834, "three columns")
check(PanelGeometry.cardPanelWidth(columns: 4), 1108, "four columns")
check(PanelGeometry.cardPanelWidth(columns: 0), 380, "a nonsense count falls to one column")

print("panel widths, list density")
check(PanelGeometry.listPanelWidth(columns: 1, rowWidth: listRowWidth), 588, "one row column")
check(PanelGeometry.listPanelWidth(columns: 2, rowWidth: listRowWidth), 1162, "two row columns")
check(PanelGeometry.listPanelWidth(columns: 3, rowWidth: listRowWidth), 1736, "three row columns")
// THE DETAILED ROW'S MEASURES (B-4169, replacing B-3511's comfortable row): the cell's parts are the
// view's own constants, pinned to the app-target lines this harness does not compile. The panel is one
// 452pt column; `listPanelWidth` and the 564pt fixture above stay as the multi-column arithmetic.
let listRowSource = (try? String(contentsOfFile: "Tally/Views/AccountListRowView.swift", encoding: .utf8)) ?? ""
let rowConstants = ["resetWidth: CGFloat = 22", "resetWidthWide: CGFloat = 41", "resetWidthPacked: CGFloat = 26", "barWidth: CGFloat = 14", "valueWidth: CGFloat = 37",
                    "clusterGap: CGFloat = 4", "meterGap: CGFloat = PanelStyle.meterGap"]
check(rowConstants.allSatisfy { listRowSource.contains("static let " + $0) }, "the row's width constants are the view's own")
check(PanelGeometry.detailedPanelWidth, 452, "the Detailed panel is one 452pt column")

print("a card stays the same size as columns are added")
for columns in 2 ... 4 {
    let width = PanelGeometry.cardWidth(inGridOf: PanelGeometry.cardPanelWidth(columns: columns),
                                        columns: columns)
    check(abs(width - PanelGeometry.cardColumnWidth) <= 0.5,
          "\(columns) columns seat a \(PanelGeometry.cardColumnWidth)pt card (got \(width))")
}

print("seats per display")
// The reported bug's machine: a 2048pt display seats every count either density offers, so nothing
// about that panel may change (four columns of cards stayed 1108pt wide).
check(PanelGeometry.seats(columnWidth: PanelGeometry.cardColumnWidth,
                          in: usableWidth(display: 2048)) >= 4, "2048pt display seats four cards")
check(PanelGeometry.seats(columnWidth: listRowWidth, in: usableWidth(display: 2048)) >= 3,
      "2048pt display seats three list columns")
check(PanelGeometry.seated(4, columnWidth: PanelGeometry.cardColumnWidth,
                           in: usableWidth(display: 2048)) == 4,
      "a chosen four columns survives on 2048pt")
check(PanelGeometry.cardPanelWidth(
        columns: PanelGeometry.seated(4, columnWidth: PanelGeometry.cardColumnWidth,
                                      in: usableWidth(display: 2048))) == 1108,
      "and the panel is still 1108pt")

// A laptop display cannot seat three 564pt rows (1736pt of panel), so the chosen count gives.
check(PanelGeometry.seated(3, columnWidth: listRowWidth, in: usableWidth(display: 1280)) == 2,
      "1280pt display bounds a chosen three list columns to two")
check(PanelGeometry.seated(3, columnWidth: listRowWidth, in: usableWidth(display: 1680)) == 2, "1680pt display still bounds a chosen three to two")
check(PanelGeometry.seated(3, columnWidth: listRowWidth, in: usableWidth(display: 1920)) == 3, "1920pt display seats all three")
check(PanelGeometry.seated(2, columnWidth: listRowWidth, in: usableWidth(display: 1152)) == 1, "1152pt bounds two to one")
check(PanelGeometry.seated(1, columnWidth: listRowWidth, in: usableWidth(display: 1280)) == 1,
      "and leaves a chosen one alone")

print("a count is never zero, however narrow the display")
for display in [320, 480, 640, 800] as [CGFloat] {
    check(PanelGeometry.seats(columnWidth: listRowWidth, in: usableWidth(display: display)) >= 1,
          "\(Int(display))pt display still seats one list column")
    check(PanelGeometry.seated(4, columnWidth: PanelGeometry.cardColumnWidth,
                               in: usableWidth(display: display)) >= 1,
          "\(Int(display))pt display still seats one card column")
}

print("the sessions table lays out inside the panel's width")
// THE SESSIONS PAGE IS A TABLE NOW, so the card width, its gutter, its cap and the flag that moved the
// cap are gone with the cards; what is pinned instead are the figures the table's columns are laid out
// from. The columns divide the width the page is given and never ask the surface for more.
let tableSource = (try? String(contentsOfFile: "Tally/Views/SessionTableView.swift",
                               encoding: .utf8)) ?? ""
check(!tableSource.isEmpty, "the table's own source is readable from this suite")
check(tableSource.contains("static let sessionNameMinimum: CGFloat = 96"),
      "the project column never goes below 96pt")
check(tableSource.contains("let inner = scrollContentWidth - 2 * PanelGeometry.contentPadding - 2 * TallyMetrics.cardPaddingH"),
      "…and the columns are laid out from the width the surface gives the page, so a tab never asks for more")
check(!tableSource.contains("popoverWidth") && !tableSource.contains("sizingOptions")
        && !tableSource.contains("setContentSize") && !tableSource.contains("setFrame"),
      "…and the table has no say in the surface's size")
print("the sessions page keeps the panel at one width")
// THE PANEL IS ONE WIDTH ON EVERY PAGE (Albert, 2026-08-17): the first answer to it made the panel take the width the
// page in front asked for, so every tab switch resized the surface by 180pt and the header switch -
// centred in that width - moved the very tab that had just been clicked. The invariant is back and
// asserted below: this surface is one width, whichever page is up.
let storeSource = (try? String(contentsOfFile: "Tally/Stores/SettingsStore.swift",
                               encoding: .utf8)) ?? ""
let rootSource = (try? String(contentsOfFile: "Tally/Views/PopoverRootView.swift",
                              encoding: .utf8)) ?? ""

print("switching tabs never resizes the surface")
/// The body of a declaration, sliced out by brace depth so an assertion can be about what THAT
/// property reads rather than about words its file happens to use somewhere else - the page names
/// are all over this view, and the one place they must not appear is the width.
func declarationBody(_ source: String, _ declaration: String) -> String? {
    guard let start = source.range(of: declaration) else { return nil }
    var depth = 1
    var body = ""
    for character in source[start.upperBound...] {
        if character == "{" { depth += 1 }
        if character == "}" {
            depth -= 1
            if depth == 0 { return body }
        }
        body.append(character)
    }
    return nil
}
/// The identifiers a body mentions. Words rather than substrings, because the width measures a
/// comfor-TAB-le row and a rule written as `contains("tab")` would read that as the page being
/// asked about.
func identifiers(_ body: String) -> Set<String> {
    Set(body.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" }).map(String.init))
}
let widthBody = declarationBody(rootSource, "var popoverWidth: CGFloat {")
check(widthBody != nil, "the surface's width is a property this suite can read")
// THE INVARIANT ITSELF, as a rule about the source rather than about a number: the width may ask
// about the density and the column count, and about nothing that changes when a tab is clicked. A
// width that names a page is the 2026-08-17 regression exactly - 560pt on Usage, 380pt on the
// board, and the header switch walking 90pt sideways under the pointer on every switch.
let widthWords = identifiers(widthBody ?? "tab session")
check(!widthWords.contains("tab") && !widthWords.contains("tabState"),
      "the width never asks which page is up")
check(!widthWords.contains(where: { $0.lowercased().hasPrefix("session") }),
      "…the session board's page included")
/// The alignment of the stack the PAGES are crossfaded in, found by position: the innermost
/// `ZStack` opened before the page condition.
///
/// Not `contains("ZStack(alignment: .topLeading)")`, which is what this replaced and what it could
/// not see: the view's outer stack already carried that alignment before the crossfade was fixed,
/// so a file-wide test was green either way and said nothing about the line it named (review of
/// c85061f).
func crossfadeAlignment(_ source: String) -> String? {
    guard let pages = source.range(of: "if tab == .usage"),
          let opener = source[..<pages.lowerBound].range(of: "ZStack(alignment: .",
                                                         options: .backwards) else { return nil }
    let rest = source[opener.upperBound...]
    guard let close = rest.firstIndex(of: ")") else { return nil }
    return String(rest[..<close])
}
// And the leaving page is not centred while it fades: a ZStack aligned to the bare `.top` splits
// any difference in width either side of its children, which is sideways movement in a switch whose
// whole vocabulary is a fade in place.
check(crossfadeAlignment(rootSource) == "topLeading",
      "the pages are stacked against the leading edge, not centred")

print("the panel offers no layout choice")
// B-4059: the panel is always the Detailed one with an automatic column count, so neither surface
// has a density or column control and the catalogue carries none of their words.
let footerSource = (try? String(contentsOfFile: "Tally/Views/PopoverFooterView.swift",
                                encoding: .utf8)) ?? ""
let settingsPaneSource = (try? String(contentsOfFile: "Tally/Views/SettingsDisplayPane.swift",
                                      encoding: .utf8)) ?? ""
check(!footerSource.isEmpty && !settingsPaneSource.isEmpty, "both surfaces are readable from this suite")
for (name, source) in [("the panel's view options", footerSource), ("the Settings pane", settingsPaneSource)] {
    check(!source.contains("LayoutColumnPicker") && !source.contains("$settings.panelDensity")
            && !source.contains(#"L("Layout")"#),
          "\(name) has no layout or column control")
}
check(!FileManager.default.fileExists(atPath: "Tally/Views/LayoutColumnPicker.swift"),
      "the column picker view is gone")
check(!storeSource.contains("var panelColumns") && !storeSource.contains("var listColumns")
        && !storeSource.contains("var sessionsColumns") && !storeSource.contains("var densityColumns"),
      "the store keeps no column count")
let catalogue = (try? Data(contentsOf: URL(fileURLWithPath: "Tally/Resources/Localizable.xcstrings")))
    .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
let catalogueStrings = catalogue?["strings"] as? [String: Any] ?? [:]
check(!catalogueStrings.isEmpty, "the string catalogue is readable from this suite")
for word in ["Panel density", "Panel columns", "Sessions columns", "Layout", "Compact", "Detailed", "Auto",
             "Columns chosen automatically", "One column", "Up to one column", "%lld columns",
             "Up to %lld columns", "Panel width follows the Usage pages. Auto takes the columns that fit when "
                 + "the board is opened, and a number is the most it will use."] {
    check(catalogueStrings[word] == nil, "\"\(word.prefix(28))\" is no longer in the string catalogue")
}

print("the panel fits the display it opens on")
// Every display a Mac actually reports, against every count either density lets a user pick. This
// is the invariant the fix exists for: a panel wider than its display loses its right-hand column
// off the screen, and the popover cannot scroll sideways to bring it back.
let displays: [CGFloat] = [1024, 1152, 1280, 1440, 1512, 1680, 1710, 1920, 2048, 2560, 3008]
for display in displays {
    let usable = usableWidth(display: display)
    for chosen in 1 ... 4 {
        let columns = PanelGeometry.seated(chosen, columnWidth: PanelGeometry.cardColumnWidth,
                                           in: usable)
        check(PanelGeometry.cardPanelWidth(columns: columns) <= usable,
              "\(Int(display))pt display, \(chosen) card columns -> \(columns) fits")
    }
    for chosen in 1 ... 3 {
        let columns = PanelGeometry.seated(chosen, columnWidth: listRowWidth, in: usable)
        check(PanelGeometry.listPanelWidth(columns: columns, rowWidth: listRowWidth) <= usable,
              "\(Int(display))pt display, \(chosen) list columns -> \(columns) fits")
    }
}

checkMeterColumns()
checkWeeklyLeading()

if failures == 0 {
    print("\nall panel width assertions passed")
    exit(0)
} else {
    print("\n\(failures) assertion(s) failed")
    exit(1)
}
