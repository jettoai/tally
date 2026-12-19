import Foundation

// READING THE `/model` MENU off a tmux capture, for the walk in SessionModelPick.swift.
//
// TWO QUESTIONS, ASKED SEPARATELY. "Can this menu be driven" (`modelMenuScreen`) needs every anchor
// and answers nil without them. "Is a menu on screen at all" (`modelMenuPresent`) needs far less,
// because it decides what may not be left behind: Claude Code words these strings, not us, and a
// footer reworded in 2.1.332 once made an open menu read as none, so it was never closed.

// MARK: - Reading the menu

enum ModelMenuRowKind: Equatable {
    case item(Int)
    case moreCollapsed
    case moreExpanded
}

struct ModelMenuRow: Equatable {
    var kind: ModelMenuRowKind
    /// The name column only: "Default (recommended)", "Opus 5.5". The description is never read, so
    /// a model name inside somebody's description cannot be mistaken for an entry.
    var label: String
    var cursor: Bool

    /// What identifies a row across redraws.
    var key: String {
        if case .item(let number) = kind { return String(number) }
        return "more"
    }
}

enum ModelMenuFooter: Equatable {
    /// `s to use this session only · Enter to save · Esc to cancel` (2.1.332), or
    /// `Enter to set as default · s to use this session only · Esc to cancel` (2.1.325)
    case setDefault
    /// `Enter to expand · Esc to cancel` (cursor on a collapsed More models row)
    case expand
    /// `Enter to collapse · Esc to cancel`
    case collapse
}

struct ModelMenuScreen: Equatable {
    var rows: [ModelMenuRow]
    /// The level on the effort row (`low` ... `max`), nil when the row is not shown.
    var effort: String?
    var footer: ModelMenuFooter

    var cursor: ModelMenuRow? { rows.first { $0.cursor } }
}

/// One confirmation line: `Set model to X for this session only ...` (the `s` key) or the real
/// `Set model to X and saved as your default for new sessions ...` (Enter), from the words
/// `Set model to` on (the `⎿` that leads it in the transcript is not part of the line).
/// ANCHORED AT THE START: past the lead-in and the `⎿` the line has to open with those words. A
/// refusal is worded by the hook that made it, and one that quotes a confirmation (`Model switch to
/// X was blocked by a PreModelSwitch hook: Set model to X for this session only`) is not one.
private func modelMenuReceiptLine(_ line: String) -> String? {
    let words = line.drop(while: { $0.isWhitespace || $0 == "⎿" })
    guard words.hasPrefix("Set model to"),
          words.contains("for this session only") || words.contains("saved as your default")
    else { return nil }
    return modelMenuLeftColumn(line)
}

/// A transcript line past its lead-in and `⎿`, cut at the first run of three spaces: what follows is
/// the right-hand column a wide pane prints on the same row, which changes in place.
private func modelMenuLeftColumn(_ line: String) -> String {
    line.drop(while: { $0.isWhitespace || $0 == "⎿" })
        .components(separatedBy: "   ")[0].trimmingCharacters(in: .whitespaces)
}

/// Every confirmation line on the screen, oldest first.
func modelMenuReceipts(_ text: String) -> [String] {
    text.components(separatedBy: "\n").compactMap(modelMenuReceiptLine)
}

/// The line `/model` leaves in the transcript, matched whole: the composer's own `❯ `, or a draft
/// that mentions /model, is not one.
private func modelMenuEcho(_ line: String) -> Bool {
    line.trimmingCharacters(in: .whitespaces) == "❯ /model"
}

/// Whether `text`, read after `s`, shows THIS pick's confirmation: the newest `⎿` line is one, and it
/// is the first `⎿` under the newest `❯ /model` echo with no prompt between them. Claude Code prints
/// the outcome of `/model` as one line led by `⎿` under that echo, so a pick a PreModelSwitch hook
/// blocked prints `Model switch to X was blocked by a PreModelSwitch hook` there instead (B-5943,
/// 2026-12-01 12:25:43Z: refused by the hook, reported as set).
///
/// BOUND TO THE ECHO, NOT TO WHAT MOVED. On a full screen one line of output scrolls the whole window,
/// so the stretch above an older confirmation changes whatever was printed. The echo alone, its
/// result not printed yet, did that between the menu closing and the PreModelSwitch hook returning,
/// and the older confirmation was taken for this one (geo, 12:35:57Z and 12:36:31Z on 2026-12-01).
/// `base` was read before `/model` was typed, so the echo is this pick's unless `base` already had it:
/// the newest echo there is an older pick's, and this one has not been drawn, when the echo sits no
/// lower, the same lines are above it once the scroll is taken off, AND the same result is under it
/// (the first `⎿` line, right-hand column cut off; none under either counts as the same). The result
/// is what tells a pane full of one model's picks apart: a new pick scrolls it by exactly one pick, so
/// the new echo lands on the old echo's row with the same lines above it (B-5943 review, 2026-12-02).
/// The column is cut because a wide pane rewrites it in place under an older echo.
///
/// SCREEN ONLY, SO A FALLBACK. Two screens do not hold the order of events: this is meant to back up a
/// read of the transcript, and on its own it is still wrong when (a) output above an older echo
/// changed in place (right-hand text, a resize, a manual scroll, or the result under an older echo
/// reflowed past what the packed comparison absorbs) or the whole body moved down as the
/// composer shrank, before this pick's echo was drawn: an older confirmation is taken for this one;
/// (b) the screen is nothing but identical echoes and confirmations and the same model is picked
/// again: before and after are the same text; (c) the echo is not read whole (text beside it, wrapped,
/// scrolled off the bottom); (d) a narrow pane wraps the confirmation; (e) another `⎿` line is printed
/// under the confirmation. (a) takes a pick as set, (b) to (e) report it refused.
func modelMenuNewReceipt(_ text: String, before base: String) -> Bool {
    let lines = text.components(separatedBy: "\n")
    guard let echo = lines.lastIndex(where: modelMenuEcho) else { return false }
    let earlier = base.components(separatedBy: "\n")
    // The result under an echo: its first `⎿` line, and that line with whatever follows it up to the next
    // `⎿`, a prompt or a blank line, each cut at the right-hand column and packed without whitespace (as
    // `screenLines(_:hold:)` does) so a narrow pane that wrapped the result reads as the same one.
    func result(under row: Int, of screen: [String]) -> (first: String, block: String)? {
        guard let at = screen[(row + 1)...].firstIndex(where: { $0.contains("⎿") }) else { return nil }
        func packed(_ line: String) -> String { modelMenuLeftColumn(line).filter { !$0.isWhitespace } }
        var block = packed(screen[at])
        for line in screen[(at + 1)...] {
            if line.contains("⎿") || line.trimmingCharacters(in: .whitespaces).isEmpty
                || line.trimmingCharacters(in: .whitespaces).hasPrefix("❯") { break }
            block += packed(line)
        }
        return (packed(screen[at]), block)
    }
    /// The same result: equal first lines, or one wrapped (its first line is a prefix of the other's, and
    /// the other's whole block starts with that line). A result that merely grew (`with high effort`)
    /// is not the same.
    func sameResult(_ a: (first: String, block: String)?, _ b: (first: String, block: String)?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return a.first == b.first || (a.block.hasPrefix(b.first) && b.block.hasPrefix(a.first))
    }
    if let was = earlier.lastIndex(where: modelMenuEcho), echo <= was,
       lines[..<echo].elementsEqual(earlier[(was - echo)..<was]),
       sameResult(result(under: echo, of: lines), result(under: was, of: earlier)) { return false }
    guard let result = lines.lastIndex(where: { $0.contains("⎿") }), result > echo,
          !lines[(echo + 1)..<result].contains(where: {
              $0.contains("⎿") || $0.trimmingCharacters(in: .whitespaces).hasPrefix("❯")
          }) else { return false }
    return modelMenuReceiptLine(lines[result]) != nil
}

/// Whether the newest `❯ /model` echo on `text` has, as its result, the line a PreModelSwitch hook
/// prints when it blocks the pick (`Model switch to X was blocked by a PreModelSwitch hook: ...`).
/// The one wording the screen fallback treats as an explicit refusal; a notice line is not one.
func modelMenuRefused(_ text: String) -> Bool {
    let lines = text.components(separatedBy: "\n")
    guard let echo = lines.lastIndex(where: modelMenuEcho),
          let result = lines[(echo + 1)...].firstIndex(where: { $0.contains("⎿") }),
          !lines[(echo + 1)..<result].contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("❯") })
    else { return false }
    let words = lines[result].drop(while: { $0.isWhitespace || $0 == "⎿" })
    return words.hasPrefix("Model switch to") && words.contains("was blocked by a PreModelSwitch hook")
}

/// The composer's border: a line of `─` alone. A real menu takes the composer's place, so a
/// `Select model` with this under it is text in the transcript, not a menu.
func modelMenuComposerBorder(_ line: String) -> Bool {
    let drawn = line.trimmingCharacters(in: .whitespaces)
    return drawn.count >= 10 && drawn.allSatisfy { $0 == "─" }
}

/// The line that titles the `/model` menu.
let modelMenuTitleWords = "Select model"

private func modelMenuTitle(_ line: String) -> Bool {
    line.trimmingCharacters(in: .whitespaces) == modelMenuTitleWords
}

/// Whether these screen lines hold `words`, whitespace and case ignored on both sides: a narrow pane
/// wraps a footer between its words or inside one, and Claude Code 2.1.341 on draws every footer in lower
/// case (`esc to close`; 2.1.340 drew `Esc to close`).
func screenLines(_ lines: some Sequence<String>, hold words: String) -> Bool {
    func packed(_ text: String) -> String { text.filter { !$0.isWhitespace }.lowercased() }
    return packed(lines.joined()).contains(packed(words))
}

/// The lines under the newest `Select model`, or nil when there is no title or the composer's border
/// is under it (quoted text). Both reads below start here, so neither can take a quote for a menu.
private func modelMenuBody(_ lines: [String]) -> ArraySlice<String>? {
    guard let title = lines.lastIndex(where: modelMenuTitle) else { return nil }
    let under = lines[(title + 1)...]
    return under.contains(where: modelMenuComposerBorder) ? nil : under
}

/// Whether a `/model` menu is on screen, readable or not. A real menu takes the composer's place, so
/// a title with the composer's border (a line of `─` alone) anywhere under it is only text in the
/// conversation. NOT A LINE COUNT: the real menu stands 13 lines tall to 37 (2.1.332, the list
/// expanded in a 60-column pane), and a 25-line limit left one open at 70 columns while reporting it
/// closed. With no border under it, a `Select model` line followed by `Esc to cancel` is a menu. So is
/// one that is NEW since `baseline` (the screen before anything was typed) with two numbered entries
/// under it, for a release that drops the cancel words: the title alone is something a busy window
/// can print, and an Esc on that would interrupt its turn. Not covered: a view that draws no composer
/// and quotes the menu, a pane too short to still show the title, and a footer without the cancel
/// words whose menu pushed an older title off the top (the title count then does not grow).
func modelMenuPresent(_ text: String, baseline: String?) -> Bool {
    let lines = text.components(separatedBy: "\n")
    guard let under = modelMenuBody(lines) else { return false }
    if screenLines(under, hold: "Esc to cancel") { return true }
    guard let baseline,
          lines.filter(modelMenuTitle).count
            > baseline.components(separatedBy: "\n").filter(modelMenuTitle).count
    else { return false }
    return under.filter {
        if case .item = modelMenuRow($0)?.kind { return true }
        return false
    }.count >= 2
}

/// The open `/model` menu on this screen, or nil when there is none that can be driven (none, half
/// drawn, or a footer that says nothing we know). Anchors: a line `Select model`, a footer line
/// holding `Esc to cancel` and one of `s to use this session only`, `to expand`, `to collapse`
/// (whatever order and lead-in it has), numbered rows with `❯` on the
/// one under the cursor and `↑`/`↓` where the window scrolls, a `▸`/`▾ More models` row, and an
/// effort row `<Level> effort ... to adjust`. A title with the composer's border under it is quoted
/// text, as in `modelMenuPresent`: the screen from before the menu paints must not take a key.
func modelMenuScreen(_ text: String) -> ModelMenuScreen? {
    guard let body = modelMenuBody(text.components(separatedBy: "\n")) else { return nil }
    var rows: [ModelMenuRow] = []
    var effort: String?
    var footer: ModelMenuFooter?
    for line in body {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        // The footer in either case (2.1.341 on: `... · enter to save · esc to cancel`).
        if trimmed.lowercased().contains("esc to cancel") {
            if trimmed.contains("s to use this session only") {
                footer = .setDefault
            } else if trimmed.contains("to expand") {
                footer = .expand
            } else if trimmed.contains("to collapse") {
                footer = .collapse
            }
        } else if trimmed.contains("effort"), trimmed.contains("to adjust") {
            let words = trimmed.split(separator: " ").map { $0.lowercased() }
            if let at = words.firstIndex(of: "effort"), at > 0,
               sessionModelEffortLadder.contains(words[at - 1]) { effort = words[at - 1] }
        } else if let row = modelMenuRow(line) {
            rows.append(row)
        }
    }
    guard let footer, !rows.isEmpty else { return nil }
    return ModelMenuScreen(rows: rows, effort: effort, footer: footer)
}

private func modelMenuRow(_ line: String) -> ModelMenuRow? {
    var rest = Substring(line).drop(while: { $0 == " " })
    var cursor = false
    if let lead = rest.first, "❯↑↓".contains(lead) {
        cursor = lead == "❯"
        rest = rest.dropFirst().drop(while: { $0 == " " })
    }
    if let mark = rest.first, "▸▾".contains(mark) {
        guard rest.contains("More models") else { return nil }
        return ModelMenuRow(kind: mark == "▸" ? .moreCollapsed : .moreExpanded,
                            label: "More models", cursor: cursor)
    }
    let digits = rest.prefix(while: { $0.isASCII && $0.isNumber })
    guard let number = Int(digits) else { return nil }
    rest = rest.dropFirst(digits.count)
    guard rest.first == "." else { return nil }
    rest = rest.dropFirst().drop(while: { $0 == " " })
    let name = String(rest).components(separatedBy: "  ").first ?? ""
    let label = name.replacingOccurrences(of: "✔", with: "").trimmingCharacters(in: .whitespaces)
    return label.isEmpty ? nil : ModelMenuRow(kind: .item(number), label: label, cursor: cursor)
}

/// How many entries belong to the top level (above More models), read off one screen: the number of
/// the last entry before the More row, or the one before the first entry after it.
func modelMenuTopCount(_ screen: ModelMenuScreen) -> Int? {
    guard let more = screen.rows.firstIndex(where: { $0.key == "more" }) else { return nil }
    if let after = screen.rows[(more + 1)...].first(where: { $0.key != "more" }),
       case .item(let number) = after.kind { return number - 1 }
    if let before = screen.rows[..<more].last(where: { $0.key != "more" }),
       case .item(let number) = before.kind { return number }
    return nil
}
