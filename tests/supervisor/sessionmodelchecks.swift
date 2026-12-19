import Foundation

// `tally session model`: the grammar, the menu reader, the name matching, the walk, and the way a
// pick travels (SessionModelCommand.swift, SessionModelPick.swift, SessionModelScreen.swift).
//
// THE WALK IS TESTED AGAINST A FAKE MENU, and the fake is the part to distrust: it is a state
// machine written from what Claude Code 2.1.325 was measured to do (wrapping list, More models
// expanding in place, an 11-row window that scrolls, an effort row that clamps, `s` closing the menu
// with a receipt, Enter anywhere but a collapsed More models row saving the default). The reader is
// therefore ALSO checked against four captures of the real screen (below), so the fake and the real
// menu cannot drift apart without one of the two halves failing.
//
// WHAT IS NOT COVERED HERE, said out loud: the real keystrokes. TIOCSTI delivery of `ESC [ B` to a
// real Claude Code, the 150ms lone Esc and the tmux capture are measured by hand (the 7 step
// real-machine run in the work package's report), not asserted here.

/// A real capture (Claude Code 2.1.325, 120 columns, 2026-11-17).
private let realCollapsed = #"""
▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔ tmux detected · scroll with PgUp/PgDn · or add 'set -g mouse on' to ~/.tmux.conf for wheel scroll ▔
   Select model
   Switch between Claude models. Your pick becomes the default for new sessions. For other/previous model names,
   specify with --model.
     1.  Default (recommended)  Sonnet 5.5 · Efficient for routine tasks
   ❯ 2.  Opus 5.5 ✔             For complex work and everyday tasks
     3.  Fable 5.2              For your toughest challenges
     4.  Sonnet 5.5             Most efficient for simpler tasks
     5.  Haiku 5.5              Fastest for quick answers
     ▸   More models
   ◐ Medium effort (default) ←/→ to adjust
   Enter to set as default · s to use this session only · Esc to cancel
"""#

/// A real capture (Claude Code 2.1.325, 120 columns, 2026-11-17).
private let realCursorOnMore = #"""
▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔ tmux detected · scroll with PgUp/PgDn · or add 'set -g mouse on' to ~/.tmux.conf for wheel scroll ▔
   Select model
   Switch between Claude models. Your pick becomes the default for new sessions. For other/previous model names,
   specify with --model.
     1.  Default (recommended)  Sonnet 5.5 · Efficient for routine tasks
     2.  Opus 5.5 ✔             For complex work and everyday tasks
     3.  Fable 5.2              For your toughest challenges
     4.  Sonnet 5.5             Most efficient for simpler tasks
     5.  Haiku 5.5              Fastest for quick answers
   ❯ ▸   More models
   Enter to expand · Esc to cancel
"""#

/// A real capture (Claude Code 2.1.325, 120 columns, 2026-11-17).
private let realExpanded = #"""
▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔ tmux detected · scroll with PgUp/PgDn · or add 'set -g mouse on' to ~/.tmux.conf for wheel scroll ▔
   Select model
   Switch between Claude models. Your pick becomes the default for new sessions. For other/previous model names,
   specify with --model.
     1.  Default (recommended)  Sonnet 5.5 · Efficient for routine tasks
     2.  Opus 5.5 ✔             For complex work and everyday tasks
     3.  Fable 5.2              For your toughest challenges
     4.  Sonnet 5.5             Most efficient for simpler tasks
     5.  Haiku 5.5              Fastest for quick answers
   ❯ ▾   More models
     6.  Fable 5.1              Most capable for your hardest and longest-running tasks
     7.  Haiku 4.5              Fastest for quick answers
     8.  Sonnet 5               Efficient for routine tasks
     9.  Opus 5                 Best for everyday, complex tasks
   ↓ 10. Fable 5                Most capable for your hardest and longest-running tasks
      … +4 models
   Enter to collapse · Esc to cancel
"""#

/// A real capture (Claude Code 2.1.325, 120 columns, 2026-11-17).
private let realScrolled = #"""
▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔ tmux detected · scroll with PgUp/PgDn · or add 'set -g mouse on' to ~/.tmux.conf for wheel scroll ▔
   Select model
   Switch between Claude models. Your pick becomes the default for new sessions. For other/previous model names,
   specify with --model.
   ↑ 2.  Opus 5.5 ✔             For complex work and everyday tasks
     3.  Fable 5.2              For your toughest challenges
     4.  Sonnet 5.5             Most efficient for simpler tasks
     5.  Haiku 5.5              Fastest for quick answers
     ▾   More models
     6.  Fable 5.1              Most capable for your hardest and longest-running tasks
     7.  Haiku 4.5              Fastest for quick answers
     8.  Sonnet 5               Efficient for routine tasks
     9.  Opus 5                 Best for everyday, complex tasks
     10. Fable 5                Most capable for your hardest and longest-running tasks
   ❯ 11. Opus 4.8               Best for everyday, complex tasks
      … +3 models
   ● High effort (default) ←/→ to adjust
   Enter to set as default · s to use this session only · Esc to cancel
"""#


/// A real capture (Claude Code 2.1.332, 2026-11-30, a window mid-turn): the reworded footer.
private let real332 = #"""
  Select model
  Your pick is the default for new sessions. For other models, use --model.
    1.  Default (recommended)  Opus 5.5 · Best for everyday, complex tasks
    2.  Opus 5.5               For complex work and everyday tasks
    3.  Fable 5.2              For your toughest challenges
  ❯ 4.  Sonnet 5.5 ✔           Most efficient for simpler tasks
    5.  Haiku 5.5              Fastest for quick answers
    ▸   More models
  ● High effort ←/→ to adjust
  s to use this session only · Enter to save · Esc to cancel
"""#

func runSessionModelChecks() {
    // MARK: - The grammar

    check("a model alone, with a level, with the level first, with a space in the name, addressed",
          sessionModelAsk(["fable"]) == SessionModelAsk(model: "fable")
              && sessionModelAsk(["fable", "--effort", "high"])
                  == SessionModelAsk(model: "fable", effort: "high")
              && sessionModelAsk(["--effort", "high", "fable"])
                  == SessionModelAsk(model: "fable", effort: "high")
              && sessionModelAsk(["opus 4.8"]) == SessionModelAsk(model: "opus 4.8")
              && sessionModelAsk(["fable", "--session", "412"])
                  == SessionModelAsk(model: "fable", session: "412"))
    check("…and no model, two models, a valueless or repeated --effort, or a flag it does not know are usage errors",
          sessionModelAsk([]) == nil && sessionModelAsk(["a", "b"]) == nil
              && sessionModelAsk(["fable", "--effort"]) == nil
              && sessionModelAsk(["fable", "--effort", "high", "--effort", "low"]) == nil
              && sessionModelAsk(["fable", "--force"]) == nil)
    check("every level the menu steps through is accepted, in any case",
          sessionModelEffortLadder.allSatisfy {
              sessionModelProblem(SessionModelAsk(model: "fable", effort: $0)) == nil
                  && sessionModelProblem(SessionModelAsk(model: "fable", effort: $0.uppercased())) == nil
          })
    let ultra = sessionModelProblem(SessionModelAsk(model: "fable", effort: "ultra"))
    check("…and one it does not is refused naming the ladder, as is an empty one",
          ultra?.contains("not an effort level the /model menu offers") == true
              && ultra?.contains("low, medium, high, xhigh, max") == true
              && sessionModelProblem(SessionModelAsk(model: "fable", effort: "")) != nil)
    check("a model that is a flag, or has a character no name has, is refused before anything is queued",
          sessionModelProblem(SessionModelAsk(model: "-x")) != nil
              && sessionModelProblem(SessionModelAsk(model: "a;b")) != nil
              && sessionModelProblem(SessionModelAsk(model: "opus 4.8")) == nil
              && sessionModelProblem(SessionModelAsk(model: "claude-fable-5-1")) == nil)

    // MARK: - Reading the real menu

    let collapsed = modelMenuScreen(realCollapsed)
    check("collapsed: six rows, the cursor on 2 (the checked one), the level medium, the session-only footer",
          collapsed?.rows.count == 6 && collapsed?.cursor?.key == "2"
              && collapsed?.cursor?.label == "Opus 5.5" && collapsed?.effort == "medium"
              && collapsed?.footer == .setDefault
              && collapsed?.rows.first?.label == "Default (recommended)")
    let onMore = modelMenuScreen(realCursorOnMore)
    check("cursor on More models: a collapsed More row, no effort row, the expand footer",
          onMore?.cursor?.kind == .moreCollapsed && onMore?.effort == nil
              && onMore?.footer == .expand)
    let expandedScreen = modelMenuScreen(realExpanded)
    check("expanded: the More row is open under the cursor, entries 6 to 10 follow, the collapse footer",
          expandedScreen?.cursor?.kind == .moreExpanded
              && expandedScreen?.rows.last?.key == "10" && expandedScreen?.rows.last?.label == "Fable 5"
              && expandedScreen?.footer == .collapse && expandedScreen?.effort == nil)
    let scrolled = modelMenuScreen(realScrolled)
    check("scrolled: the up arrow row is entry 2 and not the cursor, the cursor is 11, the level is high",
          scrolled?.rows.first?.key == "2" && scrolled?.rows.first?.cursor == false
              && scrolled?.cursor?.key == "11" && scrolled?.cursor?.label == "Opus 4.8"
              && scrolled?.effort == "high" && scrolled?.footer == .setDefault)
    check("the top level is five entries whichever way the screen is cut",
          [collapsed, onMore, expandedScreen, scrolled].allSatisfy {
              $0.flatMap(modelMenuTopCount) == 5
          })
    let levelRows = [("○ Low effort", "low"), ("◐ Medium effort (default)", "medium"),
                     ("● High effort", "high"), ("◉ xHigh effort", "xhigh"),
                     ("◈ Max effort", "max")]
    check("all five effort symbols read as their level",
          levelRows.allSatisfy { symbol, level in
              modelMenuScreen(realCollapsed.replacingOccurrences(of: "◐ Medium effort (default)",
                                                                with: symbol))?.effort == level
          })
    check("a screen with no menu, or a half drawn one with no footer, reads as nothing",
          modelMenuScreen("❯ /model\n  ⎿  Kept model as Opus 5.5") == nil
              && modelMenuScreen(realCollapsed.replacingOccurrences(
                  of: "Enter to set as default · s to use this session only · Esc to cancel",
                  with: "")) == nil)
    let receiptsText = """
    ❯ /model
      ⎿  Set model to `Fable 5.2` for this session only with `high` effort
    ❯ /model
      ⎿  Set model to Opus 4.8 for this session only
      ⎿  Kept model as Opus 4.8
    """
    check("receipts are counted from the words on, not from the glyph that leads them",
          modelMenuReceipts(receiptsText).count == 2
              && modelMenuReceipts(receiptsText).first?.hasPrefix("Set model to") == true)

    // MARK: - Matching a name to an entry

    check("a bare family names the top-level entry only, never an older release",
          modelMenuMatches(query: "fable", label: "Fable 5.2", topLevel: true)
              && !modelMenuMatches(query: "fable", label: "Fable 5.1", topLevel: false)
              && !modelMenuMatches(query: "fable", label: "Fable 5", topLevel: false))
    check("every spelling of a version is the same name",
          ["fable-5-1", "claude-fable-5-1", "Fable 5.1", "fable_5_1", "fable 5 1"].allSatisfy {
              modelMenuMatches(query: $0, label: "Fable 5.1", topLevel: false)
          } && !modelMenuMatches(query: "fable-5", label: "Fable 5.1", topLevel: false)
              && modelMenuMatches(query: "fable-5", label: "Fable 5", topLevel: false)
              && modelMenuMatches(query: "claude-opus-4-8", label: "Opus 4.8", topLevel: false))
    check("default names the Default row only, and a family is not fooled by a description",
          modelMenuMatches(query: "default", label: "Default (recommended)", topLevel: true)
              && !modelMenuMatches(query: "default", label: "Opus 5.5", topLevel: true)
              && !modelMenuMatches(query: "sonnet", label: "Default (recommended)", topLevel: true))
    check("a name no entry carries matches nothing",
          !fakeTop.contains { modelMenuMatches(query: "gpt", label: $0, topLevel: true) })

    // MARK: - The walk, against the fake menu

    let landed = runPick("fable")
    check("a top-level family: set, with Fable 5.2 in the confirmation",
          landed.outcome.outcome == .modelSet && landed.outcome.detail?.contains("Fable 5.2") == true)
    check("…`s` pressed exactly once and Enter never anywhere but a collapsed More models row",
          landed.menu.sPresses == 1 && landed.menu.unsafeEnters == 0 && landed.menu.escapes == 0)
    let older = runPick("opus-4-8")
    check("an entry under More models is reached and set",
          older.outcome.outcome == .modelSet && older.outcome.detail?.contains("Opus 4.8") == true
              && older.menu.sPresses == 1 && older.menu.unsafeEnters == 0)
    let fromExpanded = FakeModelMenu()
    fromExpanded.current = "Opus 4.7"
    let started = runPick("fable-5-1", menu: fromExpanded)
    check("a menu that opens already expanded, on an entry under More models, is walked too",
          started.outcome.outcome == .modelSet && started.menu.unsafeEnters == 0
              && started.menu.sPresses == 1)
    // The right-hand column of a wide pane on the confirmation's own row (sessionmodelreceiptchecks.swift).
    let wide = FakeModelMenu()
    wide.rightColumn = String(repeating: " ", count: 46) + "+50 files edited before this session (show)"
    let widePick = runPick("opus", effort: "high", menu: wide)
    check("…so the pick's detail is the model and effort alone",
          widePick.outcome.outcome == .modelSet
              && widePick.outcome.detail == "Opus 5.5 with high effort")
    let same = runPick("opus")
    check("the entry the cursor starts on needs no walking to",
          same.outcome.outcome == .modelSet && same.outcome.detail?.contains("Opus 5.5") == true
              && same.menu.unsafeEnters == 0)
    let defaultPick = runPick("default")
    check("default is set too", defaultPick.outcome.outcome == .modelSet && defaultPick.menu.sPresses == 1)

    let missing = runPick("gpt")
    check("a name the menu does not offer: refused, `s` never pressed, one Esc, the menu closed",
          missing.outcome.outcome == .refusedModelMissing && missing.menu.sPresses == 0
              && missing.menu.escapes == 1 && !missing.menu.open && missing.menu.unsafeEnters == 0)
    check("…and the answer carries every one of the 14 entries, so the caller learns what is there",
          fakeTop.allSatisfy { missing.outcome.detail?.contains($0) == true }
              && fakeMore.allSatisfy { missing.outcome.detail?.contains($0) == true })
    let twoOpus = FakeModelMenu()
    twoOpus.top = ["Default (recommended)", "Opus 5.5", "Opus 5.4", "Haiku 5.5"]
    let ambiguous = runPick("opus", menu: twoOpus)
    check("a family that two top-level entries answer to is ambiguous: named, refused, `s` never pressed",
          ambiguous.outcome.outcome == .refusedModelMissing
              && ambiguous.outcome.detail?.hasPrefix("ambiguous:") == true
              && ambiguous.outcome.detail?.contains("Opus 5.4") == true
              && ambiguous.menu.sPresses == 0 && ambiguous.menu.escapes == 1)

    // THE LEVEL: always to the floor first, then up, so the start does not matter.
    for (index, level) in sessionModelEffortLadder.enumerated() {
        let menu = FakeModelMenu()
        menu.startEffort = 4 - index
        let run = runPick("fable", effort: level, menu: menu)
        check("level \(level), starting from \(fakeEffortWords[4 - index]): four left, \(index) right, receipt names it",
              run.outcome.outcome == .modelSet && menu.lefts == 4 && menu.rights == index
                  && run.outcome.detail?.contains("with \(level) effort") == true)
    }
    let plain = runPick("fable")
    check("no --effort touches neither arrow, and the receipt names no level",
          plain.menu.lefts == 0 && plain.menu.rights == 0
              && plain.outcome.detail?.contains("effort") == false)
    let noRow = FakeModelMenu()
    noRow.noEffort = ["Haiku 5.5"]
    let noEffortRun = runPick("haiku", effort: "high", menu: noRow)
    check("a level for an entry with no effort row is refused, `s` never pressed",
          noEffortRun.outcome.outcome == .refusedModelMissing
              && noEffortRun.outcome.detail?.contains("offers no effort setting") == true
              && noEffortRun.menu.sPresses == 0 && noEffortRun.menu.escapes == 1)
    check("a level off the ladder is refused inside the supervisor too, with nothing typed",
          { let r = runPick("fable", effort: "ultra"); return r.outcome.outcome == .refusedModelMissing && r.menu.injects == 0 }())

    // NOTHING IS TYPED WHEN THE SCREEN CANNOT BE READ, and nothing but `/model` before the menu is seen.
    let blind = FakeModelMenu()
    blind.paneReadable = false
    let blindRun = runPick("fable", menu: blind)
    check("no readable screen (not in tmux): refused, no byte, `/model` not typed",
          blindRun.outcome.outcome == .refusedModelScreen && blind.pushes == 0 && blind.injects == 0
              && blindRun.outcome.typed == false)
    let closedMenu = FakeModelMenu()
    closedMenu.opens = false
    let closedRun = runPick("fable", menu: closedMenu)
    check("a menu that never opens: refused, `/model` typed once, no key pressed after it",
          closedRun.outcome.outcome == .refusedModelScreen && closedMenu.injects == 1
              && closedMenu.pushes == 0 && closedRun.outcome.typed)
    // A FOOTER CLAUDE CODE REWORDED: nothing to drive, and the menu we opened still has to go.
    for (style, name) in [(FakeFooter.rewordedWithEsc, "keeps the cancel words"),
                          (.rewordedNoEsc, "drops them")] {
        let reworded = FakeModelMenu()
        reworded.footerStyle = style
        reworded.busy = true
        let run = runPick("fable", menu: reworded)
        check("a reworded footer that \(name): refused, `s` never pressed, the menu closed with Esc, the turn left alone",
              run.outcome.outcome == .refusedModelScreen && reworded.sPresses == 0
                  && reworded.unsafeEnters == 0 && !reworded.open && reworded.escapes >= 1
                  && reworded.interruptions == 0
                  && run.outcome.detail?.contains("opened but could not be read") == true
                  && run.outcome.detail?.contains("menu-closed=true") == true)
    }
    // A MENU LEFT BEHIND on the new footer: typing into it would end in a Return, which saves.
    let leftBehind = FakeModelMenu()
    leftBehind.footerStyle = .v2_1_332
    _ = leftBehind.inject()
    let leftRun = runPick("fable", menu: leftBehind)
    check("a 2.1.332 menu left on screen: refused with nothing typed, so no Return saves a default",
          leftRun.outcome.outcome == .refusedModelScreen && leftBehind.injects == 1
              && leftBehind.pushes == 0 && leftBehind.unsafeEnters == 0 && leftBehind.open
              && !leftRun.outcome.typed)
    let alreadyOpen = FakeModelMenu()
    _ = alreadyOpen.inject()
    let alreadyRun = runPick("fable", menu: alreadyOpen)
    check("a menu already open when the request is served is left alone: nothing typed",
          alreadyRun.outcome.outcome == .refusedModelScreen && alreadyOpen.injects == 1
              && alreadyOpen.pushes == 0)

    // A MENU LEFT OPEN whose footer has no cancel words: still seen, still left alone.
    let noEscOpen = FakeModelMenu()
    noEscOpen.footerStyle = .rewordedNoEsc
    _ = noEscOpen.inject()
    let noEscRun = runPick("fable", menu: noEscOpen)
    check("an open menu with no cancel words: refused with nothing typed, so no Return saves a default",
          noEscRun.outcome.outcome == .refusedModelScreen && !noEscRun.outcome.typed
              && noEscOpen.injects == 1 && noEscOpen.pushes == 0 && noEscOpen.unsafeEnters == 0
              && noEscOpen.open)

    // CLAUDE CODE 2.1.332: the reworded footer, read off the real screen and walked end to end.
    let new = modelMenuScreen(real332)
    check("the real 2.1.332 screen is a menu: six rows, the session-only footer, the level high",
          new?.rows.count == 6 && new?.footer == .setDefault && new?.effort == "high"
              && new?.cursor?.label == "Sonnet 5.5")
    let modern = FakeModelMenu()
    modern.footerStyle = .v2_1_332
    let modernRun = runPick("sonnet", effort: "high", menu: modern)
    check("a pick on the 2.1.332 footer is set with `s`, Enter never saving",
          modernRun.outcome.outcome == .modelSet && modern.sPresses == 1 && modern.unsafeEnters == 0
              && !modern.open)
    let replayed = FakeModelMenu()
    replayed.footerStyle = .v2_1_332
    replayed.busy = true
    var menuLeftOpen = 0
    for _ in 0 ..< 10 {
        _ = runPick("sonnet", effort: "high", menu: replayed)
        if replayed.open { menuLeftOpen += 1 }
    }
    print("replay on the fake: runs=10 left_open=\(menuLeftOpen) interrupted=\(replayed.interruptions)")
    check("ten picks in a row on a busy window: the menu left open 0 times, the turn interrupted 0 times",
          menuLeftOpen == 0 && replayed.interruptions == 0 && replayed.unsafeEnters == 0
              && replayed.sPresses == 10)

    // EVERY WAY OUT AFTER `/model` WAS TYPED ends with no menu on screen and the turn still running.
    typealias Fault = (name: String, model: String, effort: String?, set: (FakeModelMenu) -> Void, says: String)
    let faults: [Fault] = [
        ("the terminal refuses the line", "fable", nil, { $0.injectRefused = true }, "did not take the /model line"),
        ("no cursor row", "fable", nil, { $0.hidesCursor = true }, "no cursor row"),
        ("no redraw on the lap", "fable", nil, { $0.frozen = true }, "did not redraw"),
        ("the time limit", "fable", nil, { $0.timeScale = 100 }, "timed out reading"),
        ("no such entry", "gpt", nil, { _ in }, "no entry named"),
        ("two entries", "opus", nil, { $0.top = ["Default (recommended)", "Opus 5.5", "Opus 5.4"] }, "ambiguous"),
        ("an entry out of reach", "model-30", nil,
         { $0.top = (1 ... 60).map { "Model \($0)" }; $0.current = "Model 1" }, "could not reach"),
        ("no redraw on the way there", "fable", nil, { $0.freezeAfterDowns = 15 }, "did not redraw"),
        ("no effort row", "haiku", "high", { $0.noEffort = ["Haiku 5.5"] }, "offers no effort setting"),
        ("an effort row that does not move", "fable", "high", { $0.ignoresEffortKeys = true }, "did not settle"),
        ("no session-only footer", "fable", nil, { $0.brokenItemFooter = true }, "refusing to press s"),
        ("the terminal refuses `s`", "fable", nil, { $0.refusesSessionByte = true }, "refused `s`"),
        ("`s` ignored", "fable", nil, { $0.ignoresSessionKey = true }, "no new confirmation"),
    ]
    for fault in faults {
        let menu = FakeModelMenu()
        menu.busy = true
        fault.set(menu)
        let run = runPick(fault.model, effort: fault.effort, menu: menu)
        check("way out, \(fault.name): the menu is closed and the turn is not interrupted",
              run.outcome.outcome != .modelSet && run.outcome.detail?.contains(fault.says) == true
                  && run.outcome.detail?.contains("menu-closed=true") == true
                  && !menu.open && menu.escapes == 1 && menu.interruptions == 0 && menu.unsafeEnters == 0)
    }
    let unread = FakeModelMenu()
    unread.injectRefused = true
    check("a refused line, with the screen never read since, puts none of the conversation in the log",
          runPick("fable", menu: unread).outcome.detail?.contains("an earlier prompt") == false)
    let neverOpened = FakeModelMenu()
    neverOpened.opens = false
    neverOpened.busy = true
    let neverRun = runPick("fable", menu: neverOpened)
    check("a busy window where no menu opened gets no Esc at all",
          neverOpened.pushes == 0 && neverOpened.interruptions == 0
              && neverRun.outcome.detail?.contains("did not open") == true)

    // WHAT COUNTS AS A MENU ON SCREEN, which is what an Esc is pressed on.
    let rule = String(repeating: "─", count: 60)
    let composer = [rule, "❯ ", rule, "  ⏵⏵ bypass permissions on"].joined(separator: "\n")
    for gap in [0, 30] {
        let quoted = [real332] + Array(repeating: "  a line of output", count: gap) + [composer]
        check("a menu quoted \(gap) lines above the composer is not a menu on screen",
              !modelMenuPresent(quoted.joined(separator: "\n"), baseline: nil))
        for (name, menu) in [("2.1.325 on More models", realCursorOnMore), ("2.1.332", real332)] {
            let quoted = [menu] + Array(repeating: "  a line of output", count: gap) + [composer]
            check("a \(name) menu quoted \(gap) lines above the composer cannot be driven",
                  modelMenuScreen(quoted.joined(separator: "\n")) == nil)
        }
    }
    // A QUOTED MENU is not the menu `/model` opens, even while the real one has not painted yet.
    let lagged = FakeModelMenu()
    lagged.quote = realCursorOnMore
    lagged.paintLag = 1
    lagged.busy = true
    let laggedRun = runPick("fable", menu: lagged)
    check("a quoted menu while the real one paints late: no key on the quote, and the pick lands",
          laggedRun.outcome.outcome == .modelSet && lagged.unsafeEnters == 0
              && lagged.firstByte != 13 && lagged.interruptions == 0)
    for (name, menu) in [("on More models", realCursorOnMore), ("on a model row", real332)] {
        let quotedOnly = FakeModelMenu()
        quotedOnly.quote = menu
        quotedOnly.opens = false
        quotedOnly.busy = true
        let quotedRun = runPick("fable", menu: quotedOnly)
        check("a quoted menu (\(name)) and no menu opened: not one key pressed",
              quotedOnly.pushes == 0 && quotedOnly.escapes == 0 && quotedOnly.interruptions == 0
                  && quotedRun.outcome.detail?.contains("did not open") == true)
    }
    check("…the real one is, however many blank rows the pane has under it",
          modelMenuPresent(real332 + String(repeating: "\n", count: 40), baseline: nil))
    // The expanded list in a narrow pane (2.1.332, 60 columns: the title 37 lines up).
    let wrapped = Array(repeating: "                               a wrapped description", count: 30)
    let tall = real332.replacingOccurrences(
        of: "    ▸   More models", with: (["    ▾   More models"] + wrapped).joined(separator: "\n"))
    check("a menu far taller than the pane's bottom quarter is still a menu on screen",
          modelMenuPresent(tall, baseline: nil))
    check("…and so is one whose footer wraps inside the cancel words, with nothing to compare against",
          modelMenuPresent(real332.replacingOccurrences(of: "Esc to cancel", with: "Esc to\n  cancel"),
                           baseline: nil))
    let noCancel = real332.replacingOccurrences(of: " · Esc to cancel", with: "")
    check("a footer without the cancel words counts only as a NEW title with entries under it",
          modelMenuPresent(noCancel, baseline: "❯ ") && !modelMenuPresent(noCancel, baseline: nil)
              && !modelMenuPresent(noCancel, baseline: noCancel))
    let quotedNoCancel = FakeModelMenu()
    quotedNoCancel.quote = noCancel
    let quotedNoCancelRun = runPick("fable", menu: quotedNoCancel)
    check("a quoted menu with no cancel words above the composer does not block the pick",
          !modelMenuPresent(noCancel + "\n" + composer, baseline: "")
              && quotedNoCancelRun.outcome.outcome == .modelSet
              && quotedNoCancel.unsafeEnters == 0)
    let echoed = FakeModelMenu()
    echoed.opens = false
    echoed.echoesTitle = true
    echoed.busy = true
    let echoedRun = runPick("fable", menu: echoed)
    check("a bare Select model line of new output, with no entries under it, gets no Esc",
          !modelMenuPresent("❯ \n  Select model", baseline: "❯ ")
              && echoedRun.outcome.outcome == .refusedModelScreen && echoed.escapes == 0
              && echoed.pushes == 0 && echoed.interruptions == 0)

    // THE CONFIRMATION, not the keypress, is what says it worked.
    let stale = FakeModelMenu()
    stale.staleReceipts = ["Set model to Fable 5.2 for this session only",
                           "Set model to Opus 5.5 for this session only"]
    let staleRun = runPick("fable", menu: stale)
    check("two old confirmations already on screen do not count: the new one is the third",
          staleRun.outcome.outcome == .modelSet)
    let crowded = FakeModelMenu()
    crowded.staleReceipts = ["Set model to Opus 5.5 for this session only",
                             "Set model to Haiku 5.5 for this session only"]
    crowded.paneHeight = 5
    let crowdedRun = runPick("fable", menu: crowded)
    check("on a full screen the new confirmation pushes the oldest off and the count stays: it still counts",
          crowdedRun.outcome.outcome == .modelSet)
    // THE SAME PICK TWICE ON A FULL SCREEN: count and last line both stay put, the lines above scroll.
    let again = FakeModelMenu()
    again.staleReceipts = ["Set model to Opus 5.5 for this session only",
                           "Set model to Fable 5.2 for this session only"]
    again.paneHeight = 5
    let againRun = runPick("fable", menu: again)
    check("on a full screen the same pick made twice still counts: two confirmations before and after",
          againRun.outcome.outcome == .modelSet && again.sPresses == 1 && again.unsafeEnters == 0
              && modelMenuReceipts(again.capture() ?? "").count == 2)
    let againHigh = FakeModelMenu()
    againHigh.staleReceipts = ["Set model to Opus 5.5 for this session only",
                               "Set model to Fable 5.2 for this session only with high effort"]
    againHigh.paneHeight = 5
    let againHighRun = runPick("fable", effort: "high", menu: againHigh)
    check("…with a level too",
          againHighRun.outcome.outcome == .modelSet && againHigh.sPresses == 1 && againHigh.unsafeEnters == 0)
    let againQuiet = FakeModelMenu()
    againQuiet.staleReceipts = ["Set model to Opus 5.5 for this session only",
                                "Set model to Fable 5.2 for this session only"]
    againQuiet.paneHeight = 5
    againQuiet.silentClose = true
    let againQuietRun = runPick("fable", menu: againQuiet)
    // The closed menu prints its `❯ /model` echo, which alone scrolls the whole window a line.
    check("…but a full screen whose menu closes without a new confirmation is still refused",
          againQuietRun.outcome.outcome == .refusedModelScreen
              && againQuietRun.outcome.detail?.contains("inspect") == true)
    let silent = FakeModelMenu()
    silent.silentClose = true
    silent.staleReceipts = ["Set model to Fable 5.2 for this session only"]
    let silentRun = runPick("fable", menu: silent)
    check("a menu that closes without a new confirmation is not reported as set, even over an old one",
          silentRun.outcome.outcome == .refusedModelScreen
              && silentRun.outcome.detail?.contains("inspect") == true)
    let noLevel = FakeModelMenu()
    noLevel.omitEffortInReceipt = true
    let noLevelRun = runPick("fable", effort: "high", menu: noLevel)
    check("a confirmation that does not name the level that was asked for is not taken as set",
          noLevelRun.outcome.outcome == .refusedModelScreen
              && noLevelRun.outcome.detail?.contains("does not match") == true)
    let saved = FakeModelMenu()
    saved.savedDefault = true
    let savedRun = runPick("fable", menu: saved)
    check("a confirmation that says the pick was saved as the default (its real wording) is a failure that says so",
          savedRun.outcome.outcome == .modelSavedDefault)

    // THE SHARED SETTINGS.json: the receipt says "this session only", the three keys say whether it was.
    func fingerprint(_ effort: String, file: String = "a") -> ModelSettingsFingerprint {
        ModelSettingsFingerprint(
            keys: ["model": Data("m".utf8), "effortLevel": Data(effort.utf8), "modelSettings": Data("s".utf8)],
            file: Data(file.utf8))
    }
    func sequence(_ reads: [ModelSettingsFingerprint?]) -> () -> ModelSettingsFingerprint? {
        var left = reads
        return { left.isEmpty ? nil : left.removeFirst() }
    }
    let quiet = runPick("fable", settings: sequence([fingerprint("high"), fingerprint("high")]))
    check("the three keys the same before and after `s`: set, and nothing about settings.json in the detail",
          quiet.outcome.outcome == .modelSet && quiet.outcome.detail?.contains("settings.json") == false)
    let elsewhere = runPick("fable", settings: sequence([fingerprint("high"), fingerprint("high", file: "b")]))
    check("…the file changed but not those keys (somebody else's key): still set, and the detail says so",
          elsewhere.outcome.outcome == .modelSet
              && elsewhere.outcome.detail?.contains("settings.json changed, but not those keys") == true)
    let leaked = runPick("fable", effort: "xhigh",
                         settings: sequence([fingerprint("high"), fingerprint("SECRET-LEVEL")]))
    check("a key changed under a session-only receipt: the saved-default failure (exit 1), the key named, no value",
          leaked.outcome.outcome == .modelSavedDefault
              && leaked.outcome.detail?.contains("effortLevel") == true
              && leaked.outcome.detail?.contains("SECRET-LEVEL") == false
              && leaked.outcome.detail?.contains("modelSettings") == false
              && sessionInputExitCode(SessionInputResult(epoch: 1, outcome: leaked.outcome.outcome.rawValue,
                                                         detail: nil, waitSeconds: nil)) == 1)
    let unreadable = runPick("fable", settings: sequence([nil, nil]))
    check("an unreadable settings.json skips the check, is not a failure, and says it was not checked",
          unreadable.outcome.outcome == .modelSet
              && unreadable.outcome.detail?.contains("settings.json not checked") == true)

    let homeDir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-settingsprint-\(UUID().uuidString)")
    let shared = homeDir.appendingPathComponent("shared.json")
    try? FileManager.default.createDirectory(at: homeDir, withIntermediateDirectories: true)
    try? Data(#"{"model":"opus","effortLevel":"high","theme":"dark"}"#.utf8).write(to: shared)
    try? FileManager.default.createSymbolicLink(at: homeDir.appendingPathComponent("settings.json"),
                                                withDestinationURL: shared)
    let printBefore = modelSettingsFingerprint(environment: ["CLAUDE_CONFIG_DIR": homeDir.path])
    try? Data(#"{"model":"opus","effortLevel":"high","theme":"light"}"#.utf8).write(to: shared)
    let printOther = modelSettingsFingerprint(environment: ["CLAUDE_CONFIG_DIR": homeDir.path])
    try? Data(#"{"model":"opus","effortLevel":"xhigh","theme":"light"}"#.utf8).write(to: shared)
    let printLevel = modelSettingsFingerprint(environment: ["CLAUDE_CONFIG_DIR": homeDir.path])
    check("the real reader follows the symlink: another key moves only the file, effortLevel moves its key",
          printBefore != nil && printBefore?.keys == printOther?.keys && printBefore?.file != printOther?.file
              && printOther?.keys["effortLevel"] != printLevel?.keys["effortLevel"]
              && printOther?.keys["model"] == printLevel?.keys["model"])
    check("a config dir with no settings.json reads as nil",
          modelSettingsFingerprint(environment: ["CLAUDE_CONFIG_DIR": homeDir.path + "/nowhere"]) == nil)
    try? FileManager.default.removeItem(at: homeDir)

    // WHICH ACCOUNT'S FILE: two accounts with a settings.json each (no symlink), the environment the
    // supervised child runs in naming the second. A leak lands in the child's file, not the supervisor's.
    let acctDir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-settingsacct-\(UUID().uuidString)")
    let acctA = acctDir.appendingPathComponent("a"), acctB = acctDir.appendingPathComponent("b")
    func writeSettings(_ home: URL, _ level: String) {
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try? Data(#"{"model":"opus","effortLevel":"\#(level)"}"#.utf8).write(to: home.appendingPathComponent("settings.json"))
    }
    func leakRun(into home: URL) -> PickRun {
        writeSettings(acctA, "high")
        writeSettings(acctB, "high")
        var reads = 0
        let childEnvironment = ["CLAUDE_CONFIG_DIR": acctB.path]
        return runPick("fable", effort: "xhigh", settings: {
            defer { reads += 1 }
            if reads == 1 { writeSettings(home, "SECRET-LEVEL") }
            return modelSettingsFingerprint(environment: childEnvironment)
        })
    }
    let leakedIntoChild = leakRun(into: acctB)
    check("two accounts, each with its own settings.json: a key moved in the child's account is the exit 1 failure, named",
          leakedIntoChild.outcome.outcome == .modelSavedDefault
              && leakedIntoChild.outcome.detail?.contains("effortLevel") == true
              && leakedIntoChild.outcome.detail?.contains("SECRET-LEVEL") == false)
    check("…and a key moved in the OTHER account's file is not this window's business: set, no false alarm",
          leakRun(into: acctA).outcome.outcome == .modelSet)
    try? FileManager.default.removeItem(at: acctDir)
    // The two lines that carry the child's environment to that reader. A suite cannot drive the real
    // wiring (it opens /dev/tty), so they are locked as source: either one falling back to the
    // supervisor's own environment reads the wrong account's file on a non-default account.
    let supervisorSource = supervisorAllFiles()
    let pickSource = (try? String(contentsOfFile: "TallyCLI/SessionModelPick.swift", encoding: .utf8)) ?? ""
    check("the supervisor hands the pick the environment it started the child with, and the pick reads settings from it",
          supervisorSource.contains("pickModel: { runSessionModelPick($0, draft: $1, environment: environment) }")
              && supervisorSource.contains("return runSessionModelPick($0, draft: $1, environment: environment, transcript: watcher.file)")
              && pickSource.contains("settings: { modelSettingsFingerprint(environment: environment) },"))

    // THE CAPS: a cursor that never moves, and a list longer than the walk allows.
    let stuck = FakeModelMenu()
    stuck.frozen = true
    let stuckRun = runPick("fable", menu: stuck)
    check("a cursor that does not move after a key stops the walk with an Esc, nothing set",
          stuckRun.outcome.outcome == .refusedModelScreen && stuck.escapes == 1
              && stuck.sPresses == 0 && stuck.pushes < 20)
    let longList = FakeModelMenu()
    longList.top = (1 ... 60).map { "Model \($0)" }
    longList.current = "Model 1"
    let longRun = runPick("model-60", menu: longList)
    check("a list longer than the step limit ends in an Esc and a refusal, never an unbounded walk",
          longRun.outcome.outcome == .refusedModelMissing && longList.escapes == 1
              && longList.sPresses == 0 && longList.unsafeEnters == 0
              && longList.pushes < 3 * (2 * sessionModelStepLimit + 12))

    // ONE KEY, ONE BURST: a wait inside an escape sequence turns an arrow into Esc plus typed text.
    let keyed = FakeModelMenu()
    var bursts: [[UInt8]] = [[]]
    var clock = 0.0
    _ = runSessionModelPick(
        SessionInputRequest(epoch: 1, text: "/model", waitSeconds: 6, model: "fable-5", effort: "high"),
        capture: { keyed.capture() }, push: { bursts[bursts.count - 1].append($0); return keyed.push($0) },
        inject: { keyed.inject() }, sleep: { clock += $0; bursts.append([]); keyed.slept($0) },
        now: { Date(timeIntervalSince1970: clock) })
    let pressedKeys = Set(bursts.filter { !$0.isEmpty })
    let arrows: Set<[UInt8]> = [[27, 91, 66], [27, 91, 67], [27, 91, 68]]
    check("every key's bytes go out with no wait between them, and a wait separates one key from the next",
          pressedKeys == arrows.union([[13], [0x73]]))

    // MARK: - How a pick travels

    let bare = SessionInputRequest(epoch: 1, text: "x", waitSeconds: 6)
    let bareText = sessionInputData(bare).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    check("a request that is not a pick never carries the two keys",
          !bareText.isEmpty && !bareText.contains("model") && !bareText.contains("effort"))
    let pick = SessionInputRequest(epoch: 1, text: "/model", waitSeconds: 6,
                                   intent: sessionModelRequestIntent, composerOnly: true,
                                   model: "fable", effort: "high")
    let pickData = sessionInputData(pick)
    check("…and a pick carries them and reads back the same",
          pickData.flatMap { String(data: $0, encoding: .utf8) }?.contains("\"model\":\"fable\"") == true
              && pickData.flatMap { try? JSONDecoder().decode(SessionInputRequest.self, from: $0) } == pick)
    check("…a request written before the keys existed reads as having none",
          (try? JSONDecoder().decode(SessionInputRequest.self, from: Data(#"{"epoch":1,"text":"x"}"#.utf8)))
              .map { $0.model == nil && $0.effort == nil } == true)

    func answer(_ outcome: String, _ detail: String? = nil) -> SessionInputResult {
        SessionInputResult(epoch: 1, outcome: outcome, detail: detail, waitSeconds: nil)
    }
    check("the four outcomes are spelled as the log and the receipt spell them",
          SessionInputOutcome.modelSet.rawValue == "model-set"
              && SessionInputOutcome.refusedModelMissing.rawValue == "refused-model-missing"
              && SessionInputOutcome.refusedModelScreen.rawValue == "refused-model-screen"
              && SessionInputOutcome.modelSavedDefault.rawValue == "model-saved-default")
    check("model-set is a delivery and exits 0, the refusals exit 3, a saved default is not a delivery and exits 1",
          answer("model-set").delivered && sessionInputExitCode(answer("model-set")) == 0
              && !answer("refused-model-missing").delivered
              && sessionInputExitCode(answer("refused-model-missing")) == 3
              && sessionInputExitCode(answer("refused-model-screen")) == 3
              && !answer("model-saved-default").delivered
              && sessionInputExitCode(answer("model-saved-default")) == 1)
    check("each is worded for the caller, the menu text and the confirmation riding along",
          said(answer("model-set", "Fable 5.2"), sessionKey: "9").hasPrefix("model set for session 9 only")
              && said(answer("refused-model-missing", "1. Default"), sessionKey: "9")
                  .contains("has no such entry; nothing was changed")
              && said(answer("refused-model-missing", "1. Default"), sessionKey: "9").contains("1. Default")
              && said(answer("refused-model-screen"), sessionKey: "9").contains("could not read or drive")
              && said(answer("model-saved-default"), sessionKey: "9").contains("check settings.json"))

    check("a supervisor older than the first one that drives the menu is refused, and so is one that does not say",
          sessionModelPickUnsupported(supervisorVersion: "0.85.92") != nil
              && sessionModelPickUnsupported(supervisorVersion: nil) != nil
              && sessionModelPickUnsupported(supervisorVersion: sessionModelPickSince) == nil
              && sessionModelPickUnsupported(supervisorVersion: "0.85.100") == nil
              && sessionModelPickUnsupported(supervisorVersion: "0.9.0") != nil)

    // MARK: - The supervisor's tick

    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-sessionmodel-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let log = dir.appendingPathComponent("input.log")
    let t0 = Date(timeIntervalSince1970: 1_786_571_200)
    func tick(_ key: String, dialog: Bool, picked: inout Int, typed: inout [String],
              result: SessionModelPickOutcome) {
        var input = SessionInputState(sessionKey: key, servedEpoch: 0)
        var pickedHere = 0
        var typedHere: [String] = []
        applySessionInput(&input, session: .idle, quiet: .quiet, turnEnded: { false },
                          keyboardIdle: true, relaunchPlanned: false, draftSuspected: false,
                          waitingOnPerson: false, composerOnlyDialog: dialog, dir: dir, log: log,
                          now: t0.addingTimeInterval(1),
                          pickModel: { _, _ in pickedHere += 1; return result },
                          inject: { text, _ in typedHere.append(text); return .done })
        picked += pickedHere
        typed += typedHere
    }
    var pickedCount = 0
    var typedLines: [String] = []
    try? writeSessionInputRequest(
        SessionInputRequest(epoch: 1_786_571_200_000, text: "/model", waitSeconds: 6,
                            intent: sessionModelRequestIntent, composerOnly: true, model: "fable"),
        sessionKey: "9701", dir: dir)
    tick("9701", dialog: false, picked: &pickedCount, typed: &typedLines,
         result: SessionModelPickOutcome(outcome: .refusedModelMissing, detail: "no entry\n1. Default",
                                         typed: true))
    let answered = readSessionInputResult(sessionKey: "9701", dir: dir)
    let logText = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
    check("a pick is handed to the menu driver and never typed as a line",
          pickedCount == 1 && typedLines.isEmpty)
    check("…its answer carries the driver's outcome and detail, and the log keeps the menu text on one line",
          answered?.outcome == "refused-model-missing" && answered?.detail == "no entry\n1. Default"
              && logText.contains("input=refused-model-missing")
              && logText.contains("input=model-detail outcome=refused-model-missing detail=no entry | 1. Default"))
    clearSessionInputResult(sessionKey: "9701", dir: dir)

    try? writeSessionInputRequest(
        SessionInputRequest(epoch: 1_786_571_200_001, text: "/model", waitSeconds: 6,
                            intent: sessionModelRequestIntent, composerOnly: true, model: "fable"),
        sessionKey: "9702", dir: dir)
    tick("9702", dialog: true, picked: &pickedCount, typed: &typedLines,
         result: SessionModelPickOutcome(outcome: .modelSet, detail: nil, typed: true))
    check("a pick meeting a dialog that may be open is refused like any composer-only line: the driver is not asked",
          pickedCount == 1 && readSessionInputResult(sessionKey: "9702", dir: dir)?.outcome == "refused-dialog")
    clearSessionInputResult(sessionKey: "9702", dir: dir)
    try? FileManager.default.removeItem(at: dir)

    // A dead window is exit 4 and a refused ask is exit 3, so the code alone tells them apart.
    let goneWindow = String(deadFixturePid())
    check("tally session model against a pid nothing supervises exits 4",
          runSessionModel(args: ["fable", "--effort", "high", "--session", goneWindow]) == 4)
    check("…while a bad effort level for the same dead pid is still the refusal (3), checked first",
          runSessionModel(args: ["fable", "--effort", "bogus", "--session", goneWindow]) == 3)

    check("…and a --session that is not a number is a typo (3), not a window that exited",
          runSessionModel(args: ["fable", "--session", "abc"]) == 3)

    let tickSource = (try? String(contentsOfFile: "TallyCLI/SessionInputTick.swift", encoding: .utf8)) ?? ""
    let pickAt = tickSource.range(of: "asked.intent == sessionModelRequestIntent")?.lowerBound
    let landAt = tickSource.range(of: "landSessionInput(asked")?.lowerBound
    let refuseAt = tickSource.range(of: "sessionInputComposerOnlyRefusal(asked")?.lowerBound
    check("the pick branch sits after the composer-only refusal and before the landing, in the source",
          pickAt != nil && landAt != nil && refuseAt != nil && refuseAt! < pickAt! && pickAt! < landAt!)
}
