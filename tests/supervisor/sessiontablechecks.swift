import Foundation

// THE SESSIONS TABLE'S SOURCE RULES (Tally/Views/SessionTable*.swift, SessionMachineSection.swift): what
// Rust decides stays in Rust. Read off the source, like the rest of this family, because the views
// are not constructible from this harness.

func runSessionTableChecks() {
    func read(_ path: String) -> String {
        (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    }
    func code(_ source: String) -> String {
        source.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }
    let table = code(read("Tally/Views/SessionTableView.swift"))
    let cell = code(read("Tally/Views/SessionTableCell.swift"))
    let reorder = code(read("Tally/Views/SessionTableReorder.swift"))
    let machine = code(read("Tally/Views/SessionMachineSection.swift"))
    let page = code(read("Tally/Views/SessionBoardView.swift"))
    check("the table sources are readable from this suite",
          !table.isEmpty && !cell.isEmpty && !reorder.isEmpty && !machine.isEmpty && !page.isEmpty)
    // A done-and-unseen turn is not drawn: Rust maps it to idle or asleep before a cell sees it.
    check("the table never reads the done-unseen state, and the cell never the ledger that decides it",
          !table.contains("Unseen") && !table.contains("doneUnseen")
              && !cell.contains("doneUnseen"))
    // The tightest percent, the lead state and the order are Rust's: Swift hands the readings over.
    check("the account readings are handed to Rust whole, with no minimum taken here",
          table.contains("remaining: $0.metrics.map(\\.remainingPercent)")
              && !table.contains("min(") && !table.contains(".sorted") && !table.contains("sort("))
    check("a cell's click runs the jump and marks the turn seen",
          cell.contains("allowMark: true)") && cell.contains("SessionSeenMark.mark(after: outcome, seat)"))
    // The button, the menu and the item are each wired to the jump: the jump's own body is not what makes a click work.
    check("a click is wired: one window jumps, several open the menu, and a menu item jumps to its window",
          cell.contains("Button { windows.first.map(jump) }") && cell.contains("Button { popMenu(windows) }")
              && cell.contains("MenuJump { jump(window) }"))
    // A cell finds its window by the whole key, in the rows of the scan the table was drawn from.
    check("a cell never matches a window by its pid alone",
          cell.contains("sources[window.key]") && !cell.contains("split(separator: \":\")"))
    check("the empty page is said only for a scan that found nothing at all, and a window no account placed is counted",
          table.contains("model.nothingRunning") && !table.contains("table.rows.isEmpty")
              && table.contains("model.unplaced"))
    check("the This Mac line is Rust's total, never a sum over the cards here",
          machine.contains("total?.processes") && !machine.contains("footprints.values"))
    check("the page keeps the viewing counts the scan clocks and the sampler hang on",
          page.contains("SessionRosterStore.shared.beginViewingBoard()")
              && page.contains("SessionRosterStore.shared.endViewingBoard()")
              && page.contains("ProcessFootprintStore.shared.beginViewing()")
              && page.contains("ProcessFootprintStore.shared.endViewing()"))
    // One window's word comes from the same rule the cells use, so there is no second copy to drift.
    check("a window's shown state is Rust's, not a second switch over the raw state",
          cell.contains("sessionWindowShown(window: window)") && !cell.contains("case .unseen")
              && !cell.contains("func state(of"))
    // Rows keep their identity through a reorder, so the move is animated rather than the contents swapped.
    check("a table row is identified by its directory, never by its place in the list",
          table.contains("Self.sessionRowIDs(table.rows)") && table.contains("row.directory ?? ")
              && !table.contains("id: \\.offset"))
    check("the drag respects reduce motion like the rest of the table",
          reorder.contains("withAnimation(reduceMotion ? nil : CardMotion.spring)")
              && !reorder.contains("withAnimation(CardMotion.spring)"))
    // A load line opens its trend lines on a press: only a line that has a trend can be pressed, the
    // state is not saved, and the section's own fold stays the only saved one.
    check("a load line with a trend opens it under itself, and one without has nothing to press",
          machine.contains("@State private var open = false")
              && machine.contains("let canOpen = card.hasDetail")
              && machine.contains("if open && canOpen")
              && machine.contains(".accessibilityValue(Text(open ? L(\"expanded\") : L(\"collapsed\")))")
              && machine.contains("withAnimation(reduceMotion ? nil : .snappy(duration: 0.2))")
              && machine.components(separatedBy: "@AppStorage").count == 2)
    // The fan-out and the disk's writing have no column: they open above the trends, a line with nothing
    // takes no room, a row with only them can still be opened, and a warned disk is marked while folded.
    let cardView = code(read("Tally/Views/SessionCardView.swift"))
    check("the fields without a shape open above the trends, and a row with only them can be opened",
          cardView.contains("            sessionFootprint\n            if !sessionFootprintTrendGroups.isEmpty { sessionCardLine { sessionFootprintTrends } }")
              && cardView.contains("var hasDetail: Bool { !sessionFootprintRest.isEmpty || !sessionFootprintTrendGroups.isEmpty }")
              && machine.contains("let canOpen = card.hasDetail") && machine.contains(".opacity(card.hasDetail ? 1 : 0)"))
    check("a warned disk is marked beside the name with the figures' own triangle, named by its own tooltip",
          machine.contains("segments.first(where: { $0.kind == .disk && $0.level != .calm })")
              && machine.contains("SessionCardView.drawn(\"\", level: disk.level)")
              && machine.contains(".tallyTooltip(SessionCardView.spoken([disk]))"))
    // The warning sentence is the card's own (`SessionCardView.spoken`), for the ear and for the hover.
    check("every figure and every warned field in the hover is said by SessionCardView.spoken, never spelled here",
          machine.contains(".accessibilityLabel(Text(SessionCardView.spoken([segment])))")
              && machine.contains("segment.level == .calm ? segment.text : SessionCardView.spoken([segment])")
              && !machine.contains("while nothing is running") && !machine.contains("SessionCardView.warning("))
    check("nothing here sizes the surface",
          !(table + cell + reorder + machine + page).contains("sizingOptions")
              && !(table + cell + reorder + machine + page).contains("setContentSize")
              && !(table + cell + reorder + machine + page).contains("setFrame"))
}
