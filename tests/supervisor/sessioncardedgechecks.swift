import Foundation

// HOW A CARD SAYS IT IS WAITING FOR SOMEBODY (Tally/Views/SessionTableCell.swift,
// Tally/Views/TallyVisualStyle.swift), which is four channels
// and used to be five: the dot's colour, the word, the age ticking beside it, and the card's own
// red edge - the one thing here found by sweeping a board rather than by reading it. The fifth was
// a red line of the hook's own sentence, clipped to the card's width; it became a hover of the word
// (Albert, 2026-08-17), which is the only hover this board answers.
//
// Read off the source, like every other check in this family that is about a SwiftUI surface: the
// modifier under test is a view modifier on a card this harness has no target to construct. What
// can be pinned from here is the whole of what the rule is - which state gets an edge, that no
// other card in the app asks for one, that the channels the edge was added BESIDE are still there,
// and that the one modifier every card goes through still draws the plain hairline for everybody.

func runSessionCardEdgeChecks() {
    // Both halves of the card, read as one: the edge is asked for where the card is assembled and
    // the three channels inside it are drawn beside it (`SessionTableCell.swift`).
    let card = ["Tally/Views/SessionTableCell.swift"]
        .map { (try? String(contentsOfFile: $0, encoding: .utf8)) ?? "" }
        .joined(separator: "\n")
    let style = (try? String(contentsOfFile: "Tally/Views/TallyVisualStyle.swift",
                             encoding: .utf8)) ?? ""
    check("the sources this suite reads are readable from it", !card.isEmpty && !style.isEmpty)
    // Asked of the CODE rather than of the file: both of these explain in prose why the edge is
    // rationed, and an assertion that cannot tell a comment from a modifier would be green for the
    // sentence and red for nothing (the same treatment the grip checks give this file).
    func code(_ source: String) -> String {
        source.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }
    let cardCode = code(card), styleCode = code(style)

    // THE WAIT IN THE TABLE CELL (Tally/Views/SessionTableCell.swift): three channels now - red text, bold
    // weight and a filled dot - because a cell has no edge of its own to colour. The card's fourth
    // channel (the red edge) retired with the card; the shape and the words stay what a reader who
    // cannot separate red from green gets, and the sentence behind the wait is the cell's hover.
    check("a waiting cell is red, bold and a filled dot",
          cardCode.contains("case .waiting: TallyColor.critical")
              && cardCode.contains("weight(cell.state == .waiting ? .semibold : .regular)")
              && cardCode.contains("case .waiting, .running:\n            Circle().fill(stateColour)"))
    check("…and only the waiting state is red (the account name beside it keeps its own colour)",
          cardCode.components(separatedBy: "TallyColor.critical").count - 1 == 1
              && cardCode.contains("foregroundStyle(Color(nsColor: .secondaryLabelColor))"))
    for (source, expected) in [("Tally/Views/SessionTableCell.swift", 0),
                               ("Tally/Views/SessionTableView.swift", 0),
                               ("Tally/Views/SessionCardView.swift", 0),
                               ("Tally/Views/AccountCardView.swift", 0),
                               ("Tally/Views/PopoverCardGrid.swift", 0),
                               ("Tally/Views/CardReorder.swift", 0),
                               ("Tally/Views/TokenStatsView.swift", 0)] {
        let text = (try? String(contentsOfFile: source, encoding: .utf8)) ?? ""
        check("\(source) is readable from this suite", !text.isEmpty)
        check("…and asks for an accented card \(expected) time(s)",
              code(text).components(separatedBy: "tallyCard(accent:").count - 1 == expected)
    }
    check("the reason is the cell hover's line, and only for a waiting window that named one",
          cardCode.contains("if state == .waiting, let reason = window.reason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {"))
    check("…and a click still says what it does, on the cell's own element",
          cardCode.contains(".accessibilityHint(Text(L(\"Click to bring its terminal to the front\")))"))
    check("every surface that draws the table hosts the callout layer",
          ((try? String(contentsOfFile: "Tally/Views/PopoverRootView.swift", encoding: .utf8)) ?? "")
              .contains(".tallyTooltipLayer(suppressed: cardLift != nil || sessionLift != nil)"))

    // WHAT THE MODIFIER DOES WITH IT. One edge is drawn rather than a colour laid over a hairline,
    // and the accent survives the glass path, where the plain hairline is deliberately dropped: the
    // system's rim already says where a card is, and no rim says which card is asking for somebody.
    check("a card with no accent still draws the neutral hairline it always did",
          styleCode.contains("shape.strokeBorder(Color.primary.opacity(0.08),"
                             + " lineWidth: TallyMetrics.hairline)"))
    check("…and an accented one draws its accent instead of that, not as well as it",
          styleCode.contains("if accent != nil {\n            accentEdge\n        } else {"))
    check("…thicker than the hairline, because a mark is not a boundary",
          TallyCardEdge.accentWidth > TallyCardEdge.hairline)
    check("…and held back from full strength, because a border is a long mark",
          TallyCardEdge.accentOpacity > 0 && TallyCardEdge.accentOpacity < 1)
    check("the glass surface keeps the accent although it drops the hairline",
          styleCode.contains("content.glassEffect(.regular, in: shape).overlay(accentEdge)"))
    check("…and the default is still no accent, so every other card is untouched",
          styleCode.contains("func tallyCard(accent: Color? = nil) -> some View"))
}

/// The three numbers the card's edges are drawn with, read out of the source because two of them
/// are private to a view modifier this suite has no target to construct.
///
/// READ RATHER THAN COPIED, which is the difference between an assertion about the code and an
/// assertion about a number somebody typed twice: a value edited in the source is the value these
/// checks are then asserting about, and a value that stops being findable reads as `nan`, which
/// fails every comparison below rather than passing one.
enum TallyCardEdge {
    static let accentWidth = number("accentWidth")
    static let accentOpacity = number("accentOpacity")
    static let hairline = number("hairline")

    private static func number(_ name: String) -> Double {
        let source = (try? String(contentsOfFile: "Tally/Views/TallyVisualStyle.swift",
                                  encoding: .utf8)) ?? ""
        guard let mark = ["let \(name): CGFloat = ", "let \(name): Double = "]
            .compactMap({ source.range(of: $0) }).first
        else { return .nan }
        return Double(source[mark.upperBound...].prefix { $0.isNumber || $0 == "." }) ?? .nan
    }
}
