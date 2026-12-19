import Foundation

// The launch-side load gate (jettoai/tally#4): a THIN account (binding window at or under the
// runway line, `quotaKnockPercent`) that already carries `clearanceMaxSessions` live conversations
// takes no new launch while a sibling can. Fixture: the 2026-10-10T12:32Z `tally status` in #4.
func runLoadChecks() {
    let saved = clearanceSessionCounter
    defer { clearanceSessionCounter = saved }
    let am = account("AM", session: (100, nil), weekly: (100, inHours(152.47)))
    let fp = account("FP", session: (100, nil), weekly: (7, inHours(16.45)))
    let fs = account("FS", session: (100, nil), weekly: (7, inHours(3.47)))
    let gm = account("GM", session: (100, nil), weekly: (100, inHours(152.47)))
    let fleet = [am, fp, fs, gm]
    let issueLoad: [String: Int] = ["FS": 9, "FP": 6]
    func launch(_ accounts: [Snapshot.Account], _ load: [String: Int]?,
                empty: Bool = false) -> String? {
        clearanceSessionCounter = load.map { counts in { counts[$0] ?? 0 } }
        return launchPick(providerID: "claude",
                          in: Snapshot(version: 2, generatedAt: now, accounts: accounts),
                          primaryModel: nil, quarantined: [], emptyConversation: empty,
                          now: now)?.id
    }
    check("L0 premise: with no live sessions the ranking still spends FS's dying 7%",
          launch(fleet, [:]) == "FS")
    check("L1 #4: FS carrying 9 sessions on 7% takes no new launch", launch(fleet, issueLoad) == "AM")
    check("L1 …nor does a new conversation", launch(fleet, issueLoad, empty: true) == "AM")
    check("L2 a thin account with one live session still takes the launch",
          launch(fleet, ["FS": 1]) == "FS")
    check("L3 …two is the cap", launch(fleet, ["FS": 2]) == "AM")
    check("L4 an unknown count is full", launch(fleet, nil) == "AM")
    clearanceSessionCounter = { _ in clearanceMaxSessions }
    check("L4 …and so is the wiring's unknown (nil read as clearanceMaxSessions)",
          launchPick(providerID: "claude",
                     in: Snapshot(version: 2, generatedAt: now, accounts: fleet),
                     primaryModel: nil, quarantined: [], now: now)?.id == "AM")
    check("L5 every account thin and crowded: the field is kept whole and ranked",
          launch([fp, fs], issueLoad) == "FS")
    check("L6 one account only: it is launched on however crowded", launch([fs], issueLoad) == "FS")
    let dying = account("X", session: (100, nil), weekly: (40, inHours(24)))
    check("L7 a crowded account above the runway line is never avoided",
          launch([am, dying, gm], ["X": 5, "AM": 9]) == "X")
    let refilling = account("FS", session: (100, nil), weekly: (7, inHours(0.08)))
    check("L8 a window refilling inside the grace is not thin",
          launch([am, refilling, gm], issueLoad) == "FS")
    let shortSession = account("S", session: (10, inHours(2)), weekly: (80, inHours(100)))
    let steady = account("T", session: (100, nil), weekly: (60, inHours(100)))
    check("L9 premise: the 5h-thin account outranks its sibling", launch([shortSession, steady], [:]) == "S")
    check("L9 three sessions on 10% of a 5h window send the launch to the sibling",
          launch([shortSession, steady], ["S": 3]) == "T")
    let clear = account("C", session: (100, nil), weekly: (3, inHours(18)))
    check("L10 the clearance lane still comes first for a new conversation",
          launch(fleet + [clear], issueLoad, empty: true) == "C")
    clearanceSessionCounter = { issueLoad[$0] ?? 0 }
    let snapshot = Snapshot(version: 2, generatedAt: now, accounts: fleet)
    check("L11 the follow re-pick keeps a session on its incumbent FS (not an evacuation)",
          incumbentSeededBest(providerID: "claude", in: snapshot, incumbentID: "FS",
                              primaryModel: nil, now: now)?.id == "FS")
    check("L11 …but its fallback to best (incumbent gone) avoids the pile",
          incumbentSeededBest(providerID: "claude", in: snapshot, incumbentID: "gone",
                              primaryModel: nil, now: now)?.id == "AM")
}

// The movers (coordinator follow-up): a LIVE conversation moved onto the pile is the worst form of
// it, a long context walling with eight others. Same fleet as above.
func runLoadMoveChecks() {
    let saved = clearanceSessionCounter
    defer { clearanceSessionCounter = saved }
    let am = account("AM", session: (100, nil), weekly: (100, inHours(152.47)))
    let fs = account("FS", session: (100, nil), weekly: (7, inHours(3.47)))
    let gm = account("GM", session: (100, nil), weekly: (100, inHours(152.47)))
    let snapshot = Snapshot(version: 2, generatedAt: now, accounts: [am, fs, gm])
    func follow() -> String? {
        incumbentSeededBest(providerID: "claude", in: snapshot, incumbentID: "AM",
                            primaryModel: nil, now: now)?.id
    }
    clearanceSessionCounter = { _ in 0 }
    check("M1 premise: an empty FS still draws the follow re-pick off AM", follow() == "FS")
    check("M2 premise: an empty FS is the cap handoff's target",
          capHandoffTarget([am, fs, gm], primaryModel: nil, now: now)?.id == "FS")
    clearanceSessionCounter = { $0 == "FS" ? 9 : 0 }
    check("M1 the follow re-pick does not move a session onto FS carrying 9", follow() == "AM")
    check("M2 the cap handoff does not move a session onto FS carrying 9",
          capHandoffTarget([am, fs, gm], primaryModel: nil, now: now)?.id == "AM")
    check("M3 FS as the only comfortable target is still a target (no move turned into a wait)",
          capHandoffTarget([fs], primaryModel: nil, now: now)?.id == "FS")
}

// B-4937: the LAUNCH's load gate counts only WORKING sessions; a move of a live conversation keeps
// counting every one. Fixture: the 2026-11-18T13:28Z `tally status` (albert3 at 8% of its week with
// 4 sessions, 1 of them working, was passed over for albert4 at 97%). hyde sits under its own
// reserve line and albert/albert2 are at 0%, so they leave the field either way and are left out.
func runWorkingLoadChecks() {
    let saved = (clearanceSessionCounter, workingSessionCounter)
    defer { (clearanceSessionCounter, workingSessionCounter) = saved }
    let a3 = account("claude:.claude6", weekly: (8, inHours(4.5)))
    let fleet = [
        account("claude:.claude2", weekly: (39, inHours(70.5))),
        account("claude:.claude5", weekly: (23, inHours(79.52))),
        a3,
        account("claude:.claude7", weekly: (97, inHours(146.5))),
        account("claude:.claude8", weekly: (34, inHours(75.52))),
        account("claude:.claude9", weekly: (77, inHours(139.52))),
    ]
    let snapshot = Snapshot(version: 2, generatedAt: now, accounts: fleet)
    let all: [String: Int] = ["claude:.claude7": 4, "claude:.claude8": 15, "claude:.claude5": 7,
                              "claude:.claude9": 8, "claude:.claude2": 5, "claude:.claude6": 4]
    let working: [String: Int] = ["claude:.claude8": 2, "claude:.claude5": 4, "claude:.claude2": 1,
                                  "claude:.claude6": 1, "claude:.claude9": 1]
    func launch() -> String? {
        launchPick(providerID: "claude", in: snapshot, primaryModel: nil, quarantined: [], now: now)?.id
    }
    clearanceSessionCounter = { all[$0] ?? 0 }
    workingSessionCounter = nil
    check("W1 premise: counting every session, albert3 (4 on 8%) is passed over for albert4",
          launch() == "claude:.claude7")
    workingSessionCounter = { working[$0] ?? 0 }
    check("W2 B-4937: counting working sessions only (1 of albert3's 4), albert3 wins the launch",
          launch() == "claude:.claude6")
    workingSessionCounter = { $0 == "claude:.claude6" ? 2 : 0 }
    check("W3 …two working sessions is still the cap", launch() == "claude:.claude7")
    workingSessionCounter = { _ in clearanceMaxSessions }
    check("W4 the wiring's unknown (full) still keeps a launch off the thin account",
          launch() == "claude:.claude7")
    workingSessionCounter = { working[$0] ?? 0 }
    check("W5 the cap handoff still counts every session: albert3 is not a target",
          capHandoffTarget(fleet, primaryModel: nil, now: now)?.id == "claude:.claude7")
    check("W6 best() without `launching` (the follow re-pick's fallback) counts every session",
          best(providerID: "claude", in: snapshot, now: now)?.id == "claude:.claude7")
    check("W7 …and with it counts working ones",
          best(providerID: "claude", in: snapshot, now: now, launching: true)?.id == "claude:.claude6")
    check("W8 the follow re-pick's challenger gate still counts every session",
          incumbentSeededBest(providerID: "claude", in: snapshot, incumbentID: "claude:.claude7",
                              primaryModel: nil, now: now)?.id == "claude:.claude7")
}

// B-4937: the CLEARANCE lane's cap counts WORKING sessions only, like the launch's load gate. Fixture:
// the 2026-11-18 23:05 fleet shape, albert3 at 5% of its week resetting in 2.9 hours with 3 sessions
// none of them working, against albert4 at 97%. A NEW conversation takes the clearance account; a
// move of a live one never does.
func runWorkingClearanceChecks() {
    let saved = (clearanceSessionCounter, workingSessionCounter)
    defer { (clearanceSessionCounter, workingSessionCounter) = saved }
    let a3 = account("claude:.claude6", weekly: (5, inHours(2.9)))
    let a4 = account("claude:.claude7", weekly: (97, inHours(146.5)))
    let snapshot = Snapshot(version: 2, generatedAt: now, accounts: [a3, a4])
    func fresh(_ empty: Bool) -> String? {
        launchPick(providerID: "claude", in: snapshot, primaryModel: nil, quarantined: [],
                   emptyConversation: empty, now: now)?.id
    }
    check("X0 premise: albert3 (5%, resets in 2.9 hours) is a clearance account",
          isClearanceCandidate(a3, primaryModel: nil, now: now))
    clearanceSessionCounter = { $0 == "claude:.claude6" ? 3 : 0 }
    workingSessionCounter = nil
    check("X1 premise: counting every session (3), an empty conversation skips albert3",
          fresh(true) == "claude:.claude7")
    workingSessionCounter = { _ in 0 }
    check("X2 B-4937: 3 sessions, none working, the empty conversation takes albert3",
          fresh(true) == "claude:.claude6")
    workingSessionCounter = { $0 == "claude:.claude6" ? 1 : 0 }
    check("X3 …one working is still under the cap", fresh(true) == "claude:.claude6")
    workingSessionCounter = { $0 == "claude:.claude6" ? clearanceMaxSessions : 0 }
    check("X4 …two working is the cap", fresh(true) == "claude:.claude7")
    workingSessionCounter = { _ in clearanceMaxSessions }
    check("X5 the wiring's unknown (full) takes no clearance account", fresh(true) == "claude:.claude7")
    workingSessionCounter = nil
    clearanceSessionCounter = nil
    check("X6 neither counter wired: no clearance account", fresh(true) == "claude:.claude7")
    clearanceSessionCounter = { _ in 0 }
    check("X6b only the all-state counter wired: it is the fallback", fresh(true) == "claude:.claude6")
    clearanceSessionCounter = { $0 == "claude:.claude6" ? 3 : 0 }
    workingSessionCounter = { _ in 0 }
    check("X7 the cap handoff (a live conversation) still counts every session",
          capHandoffTarget([a3, a4], primaryModel: nil, now: now)?.id == "claude:.claude7")
    check("X8 a resumed conversation is not an empty one: no clearance lane", fresh(false) == "claude:.claude7")
    check("X9 the follow re-pick's challenger gate does not take albert3 either",
          incumbentSeededBest(providerID: "claude", in: snapshot, incumbentID: "claude:.claude7",
                              primaryModel: nil, now: now)?.id == "claude:.claude7")
}
