import CoreGraphics
import Foundation

func runAccountRowChecks() {

    // Assertion harness for the two rules an account row runs on:
    //
    //   - its login state (Tally/Core/AccountSignIn.swift): which of "sign in again", "renewing", or
    //     nothing the row shows, from the three facts the app already holds. The rule is small and the
    //     reason it exists is not: two independent sources say "signed out" and each sees a state the
    //     other cannot, while a renewal already in flight has to outrank both. The card learned that
    //     ordering from a live report; the Settings row now shares the answer instead of re-deriving it.
    //   - its identity (Tally/Core/AccountIdentity.swift): which address the row shows, including on a
    //     row nothing is polling.

    var passed = 0, failed = 0
    func check(_ name: String, _ condition: Bool) {
        if condition { passed += 1; print("PASS \(name)") } else { failed += 1; print("FAIL \(name)") }
    }

    // MARK: - Nothing wrong: the row says nothing

    check("a signed-in account offers nothing",
          AccountSignIn.state(isRenewing: false, isExpired: false, isDormant: false) == .signedIn)

    // MARK: - Either source alone is enough

    // The probe asks the provider's CLI, so it sees a credential that expired inside a home that still
    // looks complete to discovery.
    check("the login probe alone raises it",
          AccountSignIn.state(isRenewing: false, isExpired: true, isDormant: false) == .needsSignIn)
    // Discovery sees a home whose login is gone entirely - which is exactly the account the probe can
    // no longer ask about, so waiting for the probe would leave this row silent.
    check("dormancy alone raises it",
          AccountSignIn.state(isRenewing: false, isExpired: false, isDormant: true) == .needsSignIn)
    check("both agreeing is still one answer",
          AccountSignIn.state(isRenewing: false, isExpired: true, isDormant: true) == .needsSignIn)

    // ONE OFFER, TWO SENTENCES (codex review, 2026-08-24). The click is identical, so one state is
    // right; the words are not. A dormant home is one the user signed out of, and telling them their
    // login expired names an event that did not happen.
    check("a rejected credential is described as signed out without inventing an expiry",
          AccountSignIn.detailKey(isDormant: false) == "Signed out. Click to sign in again.")
    check("…and a home with no credential left is told it is not signed in",
          AccountSignIn.detailKey(isDormant: true) == "Not signed in. Click to sign in.")
    // THE ORDERING THAT MATTERS: the probe runs against every account that HAS a config home, so a
    // dormant one answers "signed out" as well. A rule that asked the expiry verdict first would hand
    // it the expiry sentence, which is the whole defect - dormancy has to decide.
    check("dormancy decides even when the probe also calls it signed out",
          AccountSignIn.state(isRenewing: false, isExpired: true, isDormant: true) == .needsSignIn
              && AccountSignIn.detailKey(isDormant: true) == "Not signed in. Click to sign in.")

    // MARK: - A renewal in flight outranks both

    // Offering to start a sign-in that is already running is the bug this ordering exists to prevent:
    // the button would fire a second renewal against the same home.
    check("a running renewal replaces the offer",
          AccountSignIn.state(isRenewing: true, isExpired: true, isDormant: true) == .renewing)
    check("even before either source has noticed",
          AccountSignIn.state(isRenewing: true, isExpired: false, isDormant: false) == .renewing)

    // MARK: - …and so does a renewal that just SUCCEEDED, until discovery agrees (RenewalSettling)

    // The race: on success the store drops the in-flight flag and clears the expired verdict in the
    // same breath, but discovery only catches up when the refresh behind it finishes - and a refresh
    // coalesced into one already running returns immediately without having re-discovered anything. In
    // that window every input said "offer a sign-in" about an account that had just been signed in,
    // and a second click fired a second login into the same config home.
    //
    // The set lives in the store and feeds the SAME `isRenewing` above, which is the point: the offer
    // has four entry points, and the first version of this fix guarded one of them.
    var settling = RenewalSettling()
    let renewed = "codex:.codex2"
    let other = "claude:.claude"

    check("an account nothing renewed is not settling", settling.contains(renewed) == false)
    check("a success starts one", settling.begin(renewed, isDormant: true))
    check("and the account counts as renewing from then on", settling.contains(renewed))
    // Only an account discovery still calls signed out: for any other one the expired verdict was
    // cleared by the same success, so there is no gap and "renewing" would be an invented state.
    check("a success on an account discovery already calls fine starts nothing",
          settling.begin("claude:.claude3", isDormant: false) == false
              && settling.contains("claude:.claude3") == false)
    check("the row therefore offers nothing while it settles",
          AccountSignIn.state(isRenewing: settling.contains(renewed), isExpired: false,
                              isDormant: true) == .renewing)
    check("starting the same one twice is not a second deadline",
          settling.begin(renewed, isDormant: true) == false)
    check("and it says nothing about any other account", settling.contains(other) == false)

    // Discovery is the better witness: an account it no longer calls dormant is signed in again, so
    // the settling ends NOW rather than running out the deadline.
    settling.begin(other, isDormant: true)
    check("discovery keeps the accounts it still calls signed out",
          settling.discovered(dormant: [renewed]) && settling.contains(renewed)
              && settling.contains(other) == false)
    check("a round that changes nothing reports no change",
          settling.discovered(dormant: [renewed]) == false)
    check("and the account it agreed about offers the sign-in again",
          AccountSignIn.state(isRenewing: settling.contains(other), isExpired: false,
                              isDormant: true) == .needsSignIn)

    // Bounded the other way too: a login that reported success but silently did not land has its
    // deadline run out, and the offer comes back.
    check("the deadline ends it", settling.end(renewed))
    check("ending it twice changes nothing", settling.end(renewed) == false)
    check("so the offer is back",
          AccountSignIn.state(isRenewing: settling.contains(renewed), isExpired: false,
                              isDormant: true) == .needsSignIn)
    check("the window is long enough for a coalesced refresh to finish", RenewalSettling.window >= 60)
    // …and short enough that it is a safety net rather than the normal path (discovery ends it first).
    check("and short enough not to be the normal way out", RenewalSettling.window <= 300)

    // A settling account that discovery has NOTHING to say about (it vanished entirely, which is what
    // a removal looks like) stops settling too: there is no row left to protect.
    var vanished = RenewalSettling(["codex:.codex9"])
    check("an account discovery no longer lists at all stops settling",
          vanished.discovered(dormant: []) && vanished.contains("codex:.codex9") == false)

    // MARK: - Which address the row shows

    // Live answers first, and in that order. A memory that outranked either would keep the previous
    // address on a config home that has since been signed into as somebody else.
    check("the probe's answer wins over everything older",
          AccountIdentity.email(probe: "now@example.com", polled: "poll@example.com",
                                remembered: "old@example.com") == "now@example.com")
    check("this round's poll wins over the memory",
          AccountIdentity.email(probe: nil, polled: "poll@example.com",
                                remembered: "old@example.com") == "poll@example.com")
    check("an account nothing could name has no address",
          AccountIdentity.email(probe: nil, polled: nil, remembered: nil) == nil)

    // MARK: - The memory, which is what a switched-off row reads

    var memory = AccountIdentityMemory()
    check("an account never seen has no remembered address", memory.email("codex:.codex2") == nil)
    check("learning an address is a change worth persisting",
          memory.remember(accountID: "codex:.codex2", email: "alex@example.com"))
    check("and it is the answer from then on", memory.email("codex:.codex2") == "alex@example.com")
    check("hearing the same address again changes nothing",
          memory.remember(accountID: "codex:.codex2", email: "alex@example.com") == false)

    // The case the memory exists for: a disabled account is never polled, so nothing live can name it,
    // and the Settings row is exactly where somebody asks which login this is.
    check("a switched-off account still names itself",
          AccountIdentity.email(probe: nil, polled: nil,
                                remembered: memory.email("codex:.codex2")) == "alex@example.com")

    // A round that could not name the account knows LESS than the previous one did, so it must not
    // blank a row that was already answered. One failed poll would otherwise clear every disabled row.
    check("a round with no answer does not erase the memory",
          memory.remember(accountID: "codex:.codex2", email: nil) == false)
    check("nor does one answering with an empty address",
          memory.remember(accountID: "codex:.codex2", email: "") == false)
    check("so the address is still there", memory.email("codex:.codex2") == "alex@example.com")

    // Switched back on: the account is polled again, and the fresh reading replaces what was kept -
    // including when the home was signed into as somebody else while it was off.
    check("a fresh reading replaces the remembered one",
          memory.remember(accountID: "codex:.codex2", email: "dana@example.com"))
    check("and the row shows the new address",
          AccountIdentity.email(probe: nil, polled: "dana@example.com",
                                remembered: memory.email("codex:.codex2")) == "dana@example.com")

    // Accounts are remembered one by one, not as one answer for the machine.
    memory.remember(accountID: "claude:.claude", email: "work@example.com")
    check("each account is remembered on its own",
          memory.email("codex:.codex2") == "dana@example.com"
              && memory.email("claude:.claude") == "work@example.com")

    // A REMOVED account is forgotten outright: a recreated home takes the same id, and the previous
    // account's address on the new one's row would be a lie the user cannot correct.
    check("forgetting a removed account is a change", memory.forget(accountID: "codex:.codex2"))
    check("and it takes the address with it", memory.email("codex:.codex2") == nil)
    check("forgetting it twice changes nothing", memory.forget(accountID: "codex:.codex2") == false)
    check("the other account is untouched", memory.email("claude:.claude") == "work@example.com")

    // It survives a relaunch, which is the other half of "switched off before the last quit".
    let restored = try! JSONDecoder().decode(AccountIdentityMemory.self,
                                             from: JSONEncoder().encode(memory))
    check("the memory round-trips through storage", restored == memory)
    check("and still names the account afterwards", restored.email("claude:.claude") == "work@example.com")

    // MARK: - The line UNDER the address, for when the address is not the answer

    // Every rule below is stated against THIS home, never the one the machine running the test happens
    // to have: an assertion that "/Volumes/work/codex-team" reads as an outside path is only true until
    // somebody's home IS /Volumes/work, and an open-source contributor's machine is not ours to assume.
    let fixtureHome = "/Users/fixture"

    // The case it exists for: one ChatGPT login in a personal workspace and in a team's is two accounts
    // answering with ONE email, and the provider names no organization Tally could add. Plan and config
    // home are what is left, and they do separate them.
    let personal = AccountIdentity.detail(plan: "Pro", home: fixtureHome + "/.codex",
                                          userHome: fixtureHome)
    let team = AccountIdentity.detail(plan: "Team", home: fixtureHome + "/.codex2",
                                      userHome: fixtureHome)
    check("two logins on one address still read as two accounts", personal != team)
    // Even on the same plan, which is the harder half: the plan is often identical, the home never is.
    check("and they do when the plan matches too",
          AccountIdentity.detail(plan: "Pro", home: fixtureHome + "/.codex", userHome: fixtureHome)
              != AccountIdentity.detail(plan: "Pro", home: fixtureHome + "/.codex2",
                                        userHome: fixtureHome))

    // Composition, against the fixture home so the abbreviation is exercised end to end.
    check("both parts, one separator",
          AccountIdentity.detail(plan: "Team", home: fixtureHome + "/.codex2", userHome: fixtureHome)
              == "Team · ~/.codex2")
    check("a plan nobody reported leaves the home alone",
          AccountIdentity.detail(plan: nil, home: fixtureHome + "/.codex", userHome: fixtureHome)
              == "~/.codex")
    check("and an account with no home reads as its plan",
          AccountIdentity.detail(plan: "Max 20x", home: nil) == "Max 20x")
    // Nil rather than an empty string: the surfaces render NOTHING for nil, and an empty second line
    // under an address reads as a rendering fault.
    check("an account neither could describe has no second line",
          AccountIdentity.detail(plan: nil, home: nil) == nil)
    check("an empty answer is the same as no answer",
          AccountIdentity.detail(plan: "", home: nil) == nil)

    // MARK: - …and how a home is written there

    check("a home inside the user's own is abbreviated",
          AccountIdentity.homeName("/Users/fixture/.codex2", userHome: "/Users/fixture") == "~/.codex2")
    check("the home directory itself is just the tilde",
          AccountIdentity.homeName("/Users/fixture", userHome: "/Users/fixture") == "~")
    // A path that merely STARTS with the home directory's characters is a different directory, and
    // abbreviating it would produce a path that does not exist.
    check("a sibling directory with a longer name is left alone",
          AccountIdentity.homeName("/Users/fix2/.codex", userHome: "/Users/fix") == "/Users/fix2/.codex")
    // Said the other way for the longer one, which the length rule below shortens: whatever it comes
    // back as, it must not be the tilde form, because that would name a directory nobody has.
    check("and a long one is still not read as being inside the home",
          AccountIdentity.homeName("/Users/fixture2/.codex", userHome: "/Users/fixture")
              .hasPrefix("~") == false)
    check("a path outside the home is left as it is",
          AccountIdentity.homeName("/opt/codex", userHome: "/Users/fixture") == "/opt/codex")
    check("and no tilde is invented when there is no home to speak of",
          AccountIdentity.homeName("/opt/codex", userHome: "") == "/opt/codex")

    // MARK: - …and a home that is somewhere else entirely (a custom CODEX_HOME)

    // Returning one of these in full is what the rule is shaped around: the card's callout sizes itself
    // to its text and would run past the 380pt panel, and the Settings row truncates from the END -
    // which cuts off the directory name that is the whole reason the home is on screen.
    check("a long home outside the user's own keeps its last segment",
          AccountIdentity.homeName("/Volumes/work/codex-team", userHome: "/Users/fixture")
              == "…/codex-team")
    // The segment itself is never shortened: whatever the user called that directory IS the answer.
    check("and that segment is never itself cut",
          AccountIdentity.homeName("/Volumes/shared/clients/acme/codex-home-for-acme",
                                   userHome: "/Users/fixture") == "…/codex-home-for-acme")
    // Short enough to read as it is: an ellipsis would cost information and buy nothing.
    check("a short outside home is left whole",
          AccountIdentity.homeName("/opt/codex", userHome: "/Users/fixture") == "/opt/codex")
    check("and so is one directly under the root",
          AccountIdentity.homeName("/opt", userHome: "/Users/fixture") == "/opt")
    // Nothing to drop, so nothing is dropped - an ellipsis longer than what it replaces is not shorter.
    check("a long single-segment path has no parent to give up",
          AccountIdentity.homeName("/codex-home-on-this-machine-for-work", userHome: "/Users/fixture")
              == "/codex-home-on-this-machine-for-work")
    check("a trailing slash is not mistaken for the last segment",
          AccountIdentity.homeName("/Volumes/work/codex-team/", userHome: "/Users/fixture")
              == "…/codex-team")
    // The same cap applies under the home too: a deep custom home there overflows the same callout.
    check("a long home under the user's own is shortened the same way",
          AccountIdentity.homeName("/Users/fixture/Documents/work/codex-team", userHome: "/Users/fixture")
              == "…/codex-team")

    // The point of all of it: an outside home and a numbered one still read as two different accounts.
    check("an outside home and a numbered one stay apart",
          AccountIdentity.detail(plan: "Team", home: "/Volumes/work/codex-team", userHome: fixtureHome)
              != AccountIdentity.detail(plan: "Team", home: fixtureHome + "/.codex2",
                                        userHome: fixtureHome))
    check("and the outside one reads as a plan and a place",
          AccountIdentity.detail(plan: "Team", home: "/Volumes/work/codex-team", userHome: fixtureHome)
              == "Team · …/codex-team")

    // The default is the machine's own home, which is what every caller on screen relies on. Said with
    // a path built FROM that home, so the assertion holds wherever the test is run - the point here is
    // that the parameter defaults to a home at all, not which one this machine has.
    check("a caller that names no home gets this machine's",
          AccountIdentity.detail(plan: "Team", home: NSHomeDirectory() + "/.codex2")
              == "Team · ~/.codex2")

    // MARK: - What the LIST says when it has no rows at all (AccountListState.swift)

    // The bug: an empty list was read as an answer. On a cold start - which every self-update performs,
    // and which is when somebody opens Settings to see what survived - discovery has not run yet, and
    // the pane told a user with five accounts that it found none.
    check("nothing found and nothing asked is not an answer",
          AccountListState.resolve(hasDiscovered: false, accountCount: 0) == .discovering)
    check("nothing found AFTER a pass is",
          AccountListState.resolve(hasDiscovered: true, accountCount: 0) == .empty)
    check("accounts are drawn once there are any",
          AccountListState.resolve(hasDiscovered: true, accountCount: 3) == .populated)
    // A set can arrive from the config-dir watcher rather than a refresh, and rows already in hand are
    // never withheld waiting for the flag to catch up.
    check("rows in hand outrank the flag",
          AccountListState.resolve(hasDiscovered: false, accountCount: 1) == .populated)

    // MARK: - …and that the two halves of it are actually wired up

    // The rule is only worth having if the store really reports the fact and the pane really asks for
    // it; neither end compiles into this harness (one is @Observable and @MainActor, the other is a
    // SwiftUI view), so the wiring is checked as text - the same way the login suite does it.
    func readSource(_ path: String) -> String {
        (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    }
    let storeSource = readSource("Tally/Stores/UsageStore.swift")
    let paneSource = readSource("Tally/Views/SettingsAccountsView.swift")

    /// One member's body, cut at its own closing brace at type-member indentation - so a match
    /// elsewhere in the file (the demo branch also sets this flag) cannot stand in for this one.
    func memberBody(_ source: String, from declaration: String) -> String {
        guard let start = source.range(of: declaration),
              let end = source.range(of: "\n    }", range: start.upperBound ..< source.endIndex)
        else { return "" }
        return String(source[start.upperBound ..< end.lowerBound])
    }

    check("the one route every discovered set is adopted through reports the pass",
          memberBody(storeSource, from: "func adoptDiscovered")
              .contains("discoveredAccounts = accounts")
              && memberBody(storeSource, from: "func adoptDiscovered")
              .contains("hasDiscovered = true"))
    check("a demo run, whose refresh replaces the pass entirely, still gets a final answer",
          storeSource.range(of: "if DemoUsage.isActive \\{[^}]*hasDiscovered = true",
                            options: .regularExpression) != nil)
    check("the pane asks the rule rather than reading emptiness as an answer",
          paneSource.contains("AccountListState.resolve(hasDiscovered: store.hasDiscovered")
              && paneSource.contains("if state != .populated"))
    // The placeholders live one file over (SettingsAccountPlaceholders.swift), asked by the pane.
    let placeholderSource = readSource("Tally/Views/SettingsAccountPlaceholders.swift")
    check("and the sentence is only ever reachable through that rule",
          !placeholderSource.isEmpty
              && placeholderSource.components(separatedBy: "No signed-in accounts found").count == 2
              && placeholderSource.contains("if state == .discovering {")
              && paneSource.contains("accountPlaceholder(state, providerID: id)")
              && !paneSource.contains("No signed-in accounts found"))
    // The pane opens before the first round finishes, so it asks for the pass itself instead of
    // waiting out every provider CLI that round polls.
    check("the pane starts the discovery it needs",
          paneSource.range(of: #"\.onAppear\s*\{\s*store\.ensureDiscovered\(\)"#, options: .regularExpression) != nil
              && storeSource.contains("func ensureDiscovered()"))
    check("…once, and never on a demo instance",
          storeSource.contains("guard !hasDiscovered, !DemoUsage.isActive else { return }"))

    // MARK: - The menu-bar switch, in the layout where it decides nothing

    // The pooled layout's segment sums EVERY account of a provider, so the per-account "Menu bar"
    // switch has nothing to pick between there - the strip reads `orderedAccounts` and never asks it
    // (UsageStorePresentation). Left live it would be a silent no-op: flip it, nothing moves in the
    // bar, and nothing on screen says why. So it is disabled, and the hover carries the way back.
    // Checked as text for the reason the section above gives - a SwiftUI view does not compile in here.
    //
    // It lives one file over from the rest of the pane (the row's status strip was split out of it for
    // file size), which is why this reads a source of its own: a member body cut out of the wrong file
    // is an empty string, and an empty string satisfies every `!contains` in here.
    let rowStatusSource = readSource("Tally/Views/SettingsAccountRowStatus.swift")
    check("the row's status strip is readable from these checks", !rowStatusSource.isEmpty)
    check("the switch is dead exactly when the layout is pooled",
          rowStatusSource.contains("let pooled = settings.menuBarLayout == .pooled")
              && memberBody(rowStatusSource, from: "func menuBarToggle").contains(".disabled(pooled)"))
    // NOT SILENTLY: a greyed control with no explanation is the same dead end one step later.
    // AROUND the control rather than on it, since 2026-08-24: this pane answers hovers in Tally's own
    // callout now, and SwiftUI routes no hover into a disabled control - so a `tallyTooltip` on the
    // switch itself would go silent in the one state that has something to say. The system `.help` it
    // replaced did not have that problem, which is why the wrapper is the assertion.
    check("…and says why, with the way back in it",
          rowStatusSource.contains(".tallyTooltipAroundControl(pooled")
              && rowStatusSource.contains("Set Menu bar shows to Accounts in Display to pick which ones appear."))
    // One row layout since B-1355: the card header names the column, so the switch carries no
    // label of its own that could stay lit while the switch greys out.
    check("the switch carries no label of its own: the card header names the column",
          !memberBody(rowStatusSource, from: "func menuBarToggle").contains("Text(")
              && readSource("Tally/Views/SettingsAccountRowCompact.swift")
                  .contains("headerLabel(\"Menu bar\")"))
    // And it is still a live switch in the layout that asks the question.
    check("the per-account layout keeps the switch usable",
          memberBody(rowStatusSource, from: "func menuBarToggle")
              .contains("settings.setShownInMenuBar(accountID, $0)")
              && !memberBody(rowStatusSource, from: "func menuBarToggle").contains(".disabled(true)"))
    // The sentence names two things the Display pane really shows, so it cannot send anyone looking
    // for a control that is not there.
    let displaySource = readSource("Tally/Views/SettingsDisplayPane.swift")
    check("the display pane is readable from these checks", !displaySource.isEmpty)
    check("the hover points at wording the Display pane actually uses",
          displaySource.contains("L(\"Menu bar shows\")")
              && displaySource.contains("Text(L(\"Accounts\")).tag(MenuBarLayout.perAccount)"))


    // MARK: - The personal account and its reserve (Tally/Core/AccountReserve.swift)

    // ONE ACCOUNT MAY BE MARKED as the one the user also browses claude.ai on, and given a water line
    // Tally's own choices may not spend past. The rules are pure so the whole state table below can be
    // asserted without a state file: every combination of {nothing marked, A marked, A -> B, unmarked}
    // against {reserve 0, 30, 100} and against that account later being removed.
    typealias Block = [String: AccountRoleSetting]
    let homeA = "/Users/x/.claude"
    let homeB = "/Users/x/.claude2"

    // Nothing marked - which is every machine until somebody says otherwise.
    let empty = Block()
    check("nobody is the personal account until somebody is marked",
          AccountRoles.personalHome(empty) == nil && !AccountRoles.isPersonal(empty, home: homeA))
    check("…and an unmarked account reserves nothing", AccountRoles.reserve(empty, home: homeA) == 0)
    check("…and asking about no home at all is not an error either",
          AccountRoles.personalHome(empty) == nil && !AccountRoles.isPersonal(empty, home: nil)
              && AccountRoles.reserve(empty, home: nil) == 0)

    // A marked, with no reserve yet: the marking is one answer and the water line is another.
    let markedA = AccountRoles.settingPersonal(empty, home: homeA)
    check("marking an account names it and nothing else",
          AccountRoles.personalHome(markedA) == homeA && AccountRoles.isPersonal(markedA, home: homeA)
              && !AccountRoles.isPersonal(markedA, home: homeB))
    check("…and it starts at no reserve at all", AccountRoles.reserve(markedA, home: homeA) == 0)

    // The water line, at each end of its range and past both.
    let reserved = AccountRoles.settingReserve(markedA, home: homeA, percent: 30)
    check("the marked account takes a reserve", AccountRoles.reserve(reserved, home: homeA) == 30)
    check("…100 is legal: Tally then never picks it by itself",
          AccountRoles.reserve(AccountRoles.settingReserve(markedA, home: homeA, percent: 100),
                               home: homeA) == 100)
    check("…and anything past either end is clamped rather than stored",
          AccountRoles.reserve(AccountRoles.settingReserve(markedA, home: homeA, percent: 250),
                               home: homeA) == 100
              && AccountRoles.reserve(AccountRoles.settingReserve(markedA, home: homeA, percent: -20),
                                      home: homeA) == 0)
    // Zero clears the key rather than storing it: absent and zero are the same answer, and the shorter
    // one is the one an older reader cannot misread.
    check("…and zero leaves nothing behind in the document",
          AccountRoles.settingReserve(reserved, home: homeA, percent: 0)[homeA]?.reserve == nil)

    // AN ACCOUNT THAT DOES NOT HOLD THE ROLE HAS NO RESERVE, in both directions: the stepper cannot
    // write one, and a document that somehow carries one is not read as one. The control lives on the
    // marked row and nowhere else, so a reserve anywhere else is a setting with no surface that could
    // show it, change it, or explain it.
    check("an unmarked account cannot be given a reserve",
          AccountRoles.settingReserve(markedA, home: homeB, percent: 30) == markedA)
    check("…and a hand-edited one on an unmarked account is not read either",
          AccountRoles.reserve([homeB: AccountRoleSetting(role: nil, reserve: 40)], home: homeB) == 0)

    // A -> B. The marking is single select, and the reserve goes with it.
    let movedToB = AccountRoles.settingPersonal(reserved, home: homeB)
    check("marking another account moves the role rather than adding a second",
          AccountRoles.personalHome(movedToB) == homeB && !AccountRoles.isPersonal(movedToB, home: homeA))
    check("…and the old account keeps no reserve, nor an entry to hold one",
          movedToB[homeA] == nil && AccountRoles.reserve(movedToB, home: homeA) == 0)
    check("…while the newly marked one starts fresh at zero",
          AccountRoles.reserve(movedToB, home: homeB) == 0)

    // Unmarking, which leaves the document as empty as it started.
    check("unmarking empties the block rather than leaving a husk in it",
          AccountRoles.settingPersonal(reserved, home: nil).isEmpty)
    check("…and a home that normalizes to nothing is the same instruction as nil",
          AccountRoles.settingPersonal(reserved, home: "   ").isEmpty)

    // THE ACCOUNT BEING REMOVED OUT FROM UNDER THE MARKING. Keyed by a directory, so the id-shaped
    // forgetting cannot reach it: left standing, the entry marks a folder in the Trash as the
    // account this machine browses on, and hands the role plus a number nobody chose to the next
    // `~/.claudeN` created in that slot.
    check("removing the marked account clears it",
          AccountRoles.removingHome(reserved, home: homeA).isEmpty)
    check("…recognised through the same normalization the CLI compares homes with",
          AccountRoles.removingHome(reserved, home: homeA + "/").isEmpty
              && AccountRoles.removingHome(AccountRoles.settingPersonal(empty, home: homeA + "/"),
                                           home: homeA).isEmpty)
    check("removing any other account leaves the marking exactly as it was",
          AccountRoles.removingHome(reserved, home: homeB) == reserved)
    check("…and a home that is a prefix of it is another account",
          AccountRoles.removingHome(AccountRoles.settingPersonal(empty, home: homeB), home: homeA)
              == AccountRoles.settingPersonal(empty, home: homeB))
    check("…and a home that normalizes to nothing clears nothing",
          AccountRoles.removingHome(reserved, home: "   ") == reserved)

    // The lookup itself goes through that normalization on BOTH sides, because this key is written from
    // the app's own discovery and asked about with whatever a caller happens to hold.
    check("a marking is found through a trailing slash",
          AccountRoles.isPersonal(reserved, home: homeA + "/")
              && AccountRoles.reserve(reserved, home: homeA + "//") == 30)
    // And a document with two of them still answers the same thing on every read, rather than following
    // a dictionary's iteration order. Only a hand edit can produce this; the setter never does.
    let twoRoles: Block = [homeB: AccountRoleSetting(role: AccountRoles.personal, reserve: nil),
                           homeA: AccountRoleSetting(role: AccountRoles.personal, reserve: nil)]
    check("a hand-edited document with two markings answers one of them, always the same one",
          (0 ..< 20).allSatisfy { _ in AccountRoles.personalHome(twoRoles) == homeA })
    // AND EVERY QUESTION OVER THE BLOCK ANSWERS WITH THAT ONE. Read entry by entry, the same
    // document badged both rows Personal in Settings, and held quota back on both accounts:
    // surfaces disagreeing about which account this machine is browsed on. There is one marked
    // account by construction, so there is one here.
    check("…and it is the one the marking question answers with",
          AccountRoles.isPersonal(twoRoles, home: homeA)
              && !AccountRoles.isPersonal(twoRoles, home: homeB))
    let twoReserved: Block = [homeB: AccountRoleSetting(role: AccountRoles.personal, reserve: 40),
                              homeA: AccountRoleSetting(role: AccountRoles.personal, reserve: 30)]
    check("…and only that one holds any quota back",
          AccountRoles.reserve(twoReserved, home: homeA) == 30
              && AccountRoles.reserve(twoReserved, home: homeB) == 0)
    check("…the same one `personalHome` answers, on every one of these documents",
          AccountRoles.personalHome(twoReserved) == homeA)
    // AND THE STEPPER WRITES WHERE THE READER LOOKS. A write landing on the entry the reader has already
    // decided is the leftover is a control that appears to do nothing: the number goes into the file and
    // every reading of it still answers with the other account's.
    check("…and a write to the leftover marking changes nothing",
          AccountRoles.settingReserve(twoRoles, home: homeB, percent: 40) == twoRoles)
    check("…while a write to the marking that wins is read straight back",
          AccountRoles.reserve(AccountRoles.settingReserve(twoRoles, home: homeA, percent: 40),
                               home: homeA) == 40)

    // The document itself: only the keys that carry something, so a marked account with no reserve
    // writes no reserve key at all and every reader's "absent means zero" stays true.
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    func written(_ entry: AccountRoleSetting?) -> String {
        String(data: (try? encoder.encode(entry ?? AccountRoleSetting())) ?? Data(),
               encoding: .utf8) ?? ""
    }
    check("an entry writes exactly what was set",
          written(reserved[homeA]) == "{\"reserve\":30,\"role\":\"personal\"}")
    check("…and a marking with no reserve writes no reserve key",
          written(markedA[homeA]) == "{\"role\":\"personal\"}")
    check("…and the block decodes back to the same answers",
          (try? JSONDecoder().decode(Block.self, from:
            (try? encoder.encode(reserved)) ?? Data()))
              .map { AccountRoles.reserve($0, home: homeA) } == 30)

    // MARK: - The ten-cell strip that sets it (Tally/Core/ReserveStrip.swift)

    // THE SCALE HAS TO DIVIDE INTO WHOLE CELLS, or the last one could not reach the top of the bounds
    // and the number nobody can set would be exactly the one that means "never pick this account".
    check("the scale divides into ten whole cells",
          AccountRoles.reserveBounds.upperBound % AccountRoles.reserveStep == 0
              && ReserveStrip.cells == 10)
    check("…and the ends of the strip are the ends of the range",
          ReserveStrip.percent(cell: 1) == AccountRoles.reserveStep
              && ReserveStrip.percent(cell: ReserveStrip.cells) == AccountRoles.reserveBounds.upperBound)

    // WHICH CELL A POINT IS IN, at the pitch the strip draws (12pt cells, 2pt apart).
    let cellW = 12.0, cellGap = 2.0
    func hit(_ x: Double) -> Int { ReserveStrip.cell(atX: x, cellWidth: cellW, gap: cellGap) }
    check("a point anywhere in the first cell is the first cell", hit(0) == 1 && hit(11.9) == 1)
    // The gaps are not dead ground: a sweep crossing one must not fall between two answers.
    check("…and the gap after a cell still belongs to it", hit(13) == 1)
    check("…and the next cell begins one pitch along", hit(14) == 2 && hit(28) == 3)
    // A press that runs off an end belongs to the end it ran off, which is what lets somebody drag
    // hard to the left and land on the first cell rather than on nothing.
    check("a press off either end is the cell at that end",
          hit(-40) == 1 && hit(999) == ReserveStrip.cells)

    // HOW MUCH OF A CELL A VALUE COVERS.
    check("a value on the step fills whole cells and nothing above them",
          ReserveStrip.fill(30, cell: 3) == 1 && ReserveStrip.fill(30, cell: 4) == 0)
    check("zero fills nothing, and the whole range fills everything",
          (1 ... ReserveStrip.cells).allSatisfy { ReserveStrip.fill(0, cell: $0) == 0 }
              && (1 ... ReserveStrip.cells).allSatisfy { ReserveStrip.fill(100, cell: $0) == 1 })
    // A value OFF the step is not a bug to be rounded away: the 5-point stepper this strip replaced
    // could write one, and it is drawn as what it is until the first click snaps it.
    check("35 reads as three cells and half of the fourth",
          ReserveStrip.fill(35, cell: 3) == 1 && ReserveStrip.fill(35, cell: 4) == 0.5
              && ReserveStrip.fill(35, cell: 5) == 0)
    check("…and it survives the round trip on disk rather than being migrated",
          AccountRoles.reserve(AccountRoles.settingReserve(markedA, home: homeA, percent: 35),
                               home: homeA) == 35)

    // WHAT A PRESS MEANS.
    check("a click on a cell sets that cell", ReserveStrip.pressed(cell: 7, from: 30, swept: false) == 70)
    // Every cell sets at least its own step, so without this zero is the one setting on the scale the
    // strip cannot reach - the way a star rating gives its first star a way back.
    check("a second click on the cell already filled clears it",
          ReserveStrip.pressed(cell: 3, from: 30, swept: false) == 0)
    check("…but only a STILL press: a sweep that ends there is choosing 30, not clearing it",
          ReserveStrip.pressed(cell: 3, from: 30, swept: true) == 30)
    check("…and a click on any other cell never clears",
          ReserveStrip.pressed(cell: 3, from: 70, swept: false) == 30)

    // VOICEOVER'S ADJUSTMENT, one cell at a time. Its only caller: the strip does not take the
    // keyboard (it was the first focusable thing in the pane, so it wore a focus ring the moment
    // Settings opened), and a screen reader reaches this through its own cursor rather than through
    // arrow keys the view would have to swallow.
    check("one step up is the next cell, one down the one below",
          ReserveStrip.nudged(30, up: true) == 40 && ReserveStrip.nudged(30, up: false) == 20)
    // Snapped in the DIRECTION OF TRAVEL, which is the difference between 35 going up to 40 and 35
    // going up to 50 (snap-then-step skips the cell edge the user is standing next to).
    check("an off-step value moves to the edge it is heading for, not past it",
          ReserveStrip.nudged(35, up: true) == 40 && ReserveStrip.nudged(35, up: false) == 30)
    check("neither end runs off the bounds",
          ReserveStrip.nudged(100, up: true) == 100 && ReserveStrip.nudged(0, up: false) == 0)
    check("…and both ends stay reachable one step at a time",
          ReserveStrip.nudged(90, up: true) == 100 && ReserveStrip.nudged(10, up: false) == 0)

    // MARK: - …and the surfaces are really wired to those rules

    let facts = readSource("Tally/Views/AccountFacts.swift")
    let reserveRowSource = readSource("Tally/Views/SettingsPersonalAccountRow.swift")
    let policySource = readSource("Tally/Stores/LaunchPolicyStore.swift")
    let markSource = readSource("Tally/Views/ReserveMark.swift")
    // THE CODE ALONE, because what a check below asks is whether something has been REMOVED, and the
    // comment saying why it was removed names the very thing it names. A file's own prose quoting the
    // pattern being searched for is the ordinary case here, not a freak one.
    let markCode = markSource.split(separator: "\n", omittingEmptySubsequences: false)
        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        .joined(separator: "\n")
    check("the personal-account sources are readable from here",
          !facts.isEmpty && !reserveRowSource.isEmpty && !policySource.isEmpty
              && !markCode.isEmpty && markCode.count < markSource.count)
    check("the row sets the reserve with the strip rather than the stepper it replaced",
          reserveRowSource.contains("ReserveCellBar(value: shown)")
              && !reserveRowSource.contains("Stepper("))
    // AND THE STRIP HOLDS NO COPY OF THE RULES ABOVE. A second spelling of "which cell is this" inside
    // the view is how the control and the checks over it would start disagreeing silently - the checks
    // would stay green while the thing on screen answered something else.
    check("the strip asks those rules rather than doing the arithmetic itself",
          markCode.contains("ForEach(1 ... ReserveStrip.cells")
              && markCode.contains("ReserveStrip.cell(atX:")
              && markCode.contains("ReserveStrip.fill(value, cell:")
              && markCode.contains("ReserveStrip.pressed(cell:")
              && markCode.contains("ReserveStrip.nudged(value, up:"))
    // AND IT TAKES NO KEYBOARD FOCUS. It was focusable once, for arrow keys, which made it the first
    // focusable thing in the pane: Settings opened with a blue ring sitting on this row, on a setting
    // most people are not there for (reported from the built app, 2026-08-21). Hiding the ring with
    // `focusEffectDisabled` is the fix that looks like one and is not - the focus would still be there,
    // still swallowing arrow keys, now invisibly. So the keyboard path went, and the one caller left
    // for a step is the screen reader's own.
    check("the strip takes no keyboard focus, by not being focusable rather than by hiding it",
          !markCode.contains(".focusable(") && !markCode.contains(".onKeyPress(")
              && !markCode.contains("focusEffectDisabled")
              && markCode.contains(".accessibilityAdjustableAction"))
    // AND A PRESS THAT IS CANCELLED RATHER THAN ENDED LEAVES NOTHING BEHIND. SwiftUI skips `onEnded`
    // altogether when it cancels a gesture, and cancellation is reachable here: the row is built inside
    // the pane's ForEach under an `if isPersonal`, so a refresh that moves the account list mid-press
    // tears the view down - the same teardown that leaked a floating card preview forever (2026-07-17).
    // Scratch state parked in @State survives that, and a `swept` left true takes away the one route
    // this strip has back to zero. @GestureState resets on cancel as well as on end, which is why both
    // card grids clean up off it (PopoverRootView, SessionTableReorder); this is the third copy.
    check("a cancelled press cleans up through @GestureState, not through onEnded alone",
          markCode.contains("@GestureState private var pressing")
              && markCode.contains(".updating($pressing) { _, state, _ in state = true }")
              && markCode.contains(".onChange(of: pressing) { _, active in if !active { endPress() } }")
              && markCode.contains(".onDisappear { endPress() }"))
    // AND A SWEEP IS A PRESS THAT REACHED ANOTHER CELL, not one that travelled far enough. A distance
    // threshold has to name a number, and the number that was here (2pt) called a hand tremor a sweep -
    // which silently costs that click its clearing, on the only control that can set this back to zero.
    check("a sweep is judged by leaving the starting cell, not by a distance threshold",
          markCode.contains("if here != cellIndex(atX: move.startLocation.x) { swept = true }")
              && !markCode.contains("translation"))
    // ONE HATCHING FOR BOTH SURFACES: what somebody sets here is the texture the meter draws upstairs,
    // and that claim is only true while there is one stroke to re-tune rather than two.
    check("the water line and the strip draw the one hatching",
          markCode.components(separatedBy: "ReserveHatch()").count == 3
              && markCode.components(separatedBy: "DiagonalHatch().stroke(").count == 2)

    // THE STRIP APPEARS ON THE MARKED ROW AND NOWHERE ELSE. A pane that always carried the line would
    // be asking a question a single-account machine cannot answer.
    check("the pane draws the reserve row only under the marked account",
          paneSource.contains("PersonalAccount.isPersonal(accountID: item.id, home: home) {")
              && paneSource.components(separatedBy: "reserveRow(home,").count == 2)
    // One reading for every surface, so a bar cannot draw a water line the pane says is not there.
    let cardMeter = readSource("Tally/Views/MetricRowView.swift")
    let listMeter = readSource("Tally/Views/AccountListRowView.swift")
        + readSource("Tally/Views/AccountListRowView+Meters.swift")
    check("both meters ask the shared reading rather than the store directly",
          facts.contains("PersonalAccount.isPersonal(") && facts.contains("PersonalAccount.reserve(")
              && !cardMeter.contains("LaunchPolicyStore") && !listMeter.contains("LaunchPolicyStore"))
    // The list row's height and its meter columns (B-3445): a row is about 20pt tall, and each window
    // stands in the column of its kind rather than the leading window spanning a missing one.
    let listRow = readSource("Tally/Views/AccountListRowView.swift")
    check("the list row is a fixed 32pt line (PanelStyle.rowHeight), never padded taller",
          listRow.contains(".frame(height: PanelStyle.rowHeight)") && !listRow.contains(".padding(.vertical, 5)"))
    // THE IDENTITY NEVER OVERLAPS ITSELF (B-4334): the pin circle used to be laid OVER the end of the
    // identity on hover, on top of the plan pill. Now the name, the pill and the launch slot are
    // siblings of one stack, the slot has a fixed width on every row of a card, and the name is the
    // only part that truncates. (The widths are asserted in tests/panelcontrast.)
    check("the pin circle is a reserved slot of the identity, not an overlay on it",
          !listRow.contains("hoverPin") && !listRow.contains(".overlay(alignment: .trailing)")
              && listRow.contains("launchSlot\n        }") && listRow.contains("var launchSlot: some View")
              && listRow.contains(".frame(width: Self.launchSlotWidth)"))
    check("the plan pill keeps its size and the name truncates at its tail",
          listRow.contains("PlanBadge(text: plan, providerID: usage.providerID)\n                    .fixedSize()")
              && listRow.contains("TruncatingName(floor: Self.nameFloor)")
              && listRow.contains(".truncationMode(.tail)") && !listRow.contains(".fixedSize(horizontal: fixesName"))
    check("the list row places each meter in its kind's column",
          listRow.contains("MeterSlots(columns: columnKeys.count, gap: Self.meterGap)")
              && listRow.contains(".layoutValue(key: MeterColumn.self, value: columnKeys.firstIndex(of: key))")
              && !listRow.contains("meterSlots"))
    // THE RESET COUNTDOWN IS ONE SHARED PIECE (B-3511): the list row's cluster and the card's context
    // line both draw `ResetCaption` from `UsageFormat.resetState`, the row's spoken label carries the
    // sentence, and the caption sits in a fixed column OUTSIDE its timeline so a minute tick cannot
    // move the figures beside it. The sentences live in the formatter alone, never in a view.
    let caption = readSource("Tally/Views/ResetCaption.swift")
    check("the list cluster and the card both draw the one reset caption",
          listMeter.contains("ResetCaption(state: reset, style: .compact, emphasized: emphasized,")
              && cardMeter.contains("ResetCaption(state: resetState, style: .line)"))
    check("the row's spoken label carries the reset sentence",
          listMeter.contains("UsageFormat.resetSentence(reset)"))
    check("the card no longer words the reset on its own",
          !cardMeter.contains("5h starts on first use") && !cardMeter.contains("resetLabel(")
              && !cardMeter.contains("sessionNotStarted"))
    check("the caption's column is fixed and sits outside its timeline",
          caption.contains(".frame(width: wide ? AccountListRowView.resetWidthWide : packsNow ? AccountListRowView.resetWidthPacked : AccountListRowView.resetWidth, alignment: .trailing)")
              && listMeter.contains("packed: !spent"))
    // THE SOONEST RESET IS EMPHASISED (B-3511): decided once per block and per provider by the grid,
    // handed to each row, drawn by the caption only while it is a countdown; the drag preview is a
    // single row with nothing to compare, so it never lights.
    let grid = readSource("Tally/Views/PopoverDetailedLayout.swift")
    check("the grid decides the soonest resets once per block and hands each row its own",
          grid.contains("let soonest = soonestResets(rowFacts)")
              && grid.contains("soonestResets: soonest[usage.id] ?? []")
              && grid.contains("!$0.isRenewingLogin") && grid.contains("Dictionary(grouping:")
              && !listRow.contains("UsageFormat.soonestResets"))
    // B-4764: flat Detailed keeps each headed provider's head and its real account count.
    check("flat Detailed gives each headed provider a head-only card that counts its accounts",
          grid.contains("showsSectionHeading($0.providerID, headed: false)")
              && grid.contains("providerCard(group.providerID, accounts: group.items, showsRows: false, block: block)")
              && !grid.contains("accounts: [], folded: true"))
    check("only a countdown caption takes the emphasis, and the drag preview never lights",
          caption.contains("emphasized && isCountdown")
              && !readSource("Tally/Views/CardReorder.swift").contains("soonestResets"))

    // AND THEY ASK IT PER BAR. The reserve is held back from the three windows the account shares with
    // the user's browser - its weekly all-models one, its 5h one and its flagship model's - and from no
    // other (Albert's ruling, 2026-09-05; the top of AccountReserve.swift states it), so a hatch on a
    // bar outside that scope would be a line nothing enforces - and the bar is the only place a person
    // ever sees what this number does, which makes it the one surface where a scope error is invisible
    // to every check that reads numbers alone.
    //
    // ASSERTED ON THE RULING ITSELF, which this suite compiles: the app's per-bar reading is a
    // TRANSLATION of `carriesReserve` into `MetricKind` rather than a second list of kinds, so a scope
    // change made in one place cannot leave the meters drawing the old one.
    check("the ruling covers the weekly all-models window and the 5h session window",
          AccountRoles.carriesReserve(window: AccountRoles.weeklyWindowName, isModelWindow: false)
              && AccountRoles.carriesReserve(window: AccountRoles.sessionWindowName,
                                             isModelWindow: false)
              && AccountRoles.weeklyWindowName == "weekly"
              && AccountRoles.sessionWindowName == "session")
    // THE FLAGSHIP WINDOW BY SHAPE AND NOT BY NAME, which is the whole reason this is a rule rather than
    // the set of names it replaced: the provider chooses that window's label, so the same name has to
    // answer yes when the mirror says it is building the flagship window and no when it does not.
    check("…and the flagship one by shape, whatever the provider called it",
          AccountRoles.carriesReserve(window: "fable", isModelWindow: true)
              && AccountRoles.carriesReserve(window: "whatever-comes-next", isModelWindow: true)
              && !AccountRoles.carriesReserve(window: "fable", isModelWindow: false))
    check("…and nothing else at all",
          !AccountRoles.carriesReserve(window: "other", isModelWindow: false)
              && !AccountRoles.carriesReserve(window: nil, isModelWindow: false))
    let personalSource = readSource("Tally/Core/PersonalAccount.swift")
    check("the app's per-window reading asks that rule rather than spelling its own list of kinds",
          personalSource.contains("AccountRoles.carriesReserve(window: windowName(kind),")
              && personalSource.contains("isModelWindow: kind == .weeklyModel && isHeadline)")
              && personalSource.contains("case .session: return AccountRoles.sessionWindowName")
              && personalSource.contains("case .weeklyAll: return AccountRoles.weeklyWindowName")
              && personalSource.contains("case .weeklyModel, .other: return nil"))
    check("…and both meters draw the mark through it rather than off the account's number",
          cardMeter.contains("PersonalAccount.reserved(metric.kind, isHeadline: isHeadline)")
              && cardMeter.contains("? reserve : 0")
              && cardMeter.contains("ReserveMark(reserve: barReserve)")
              && listMeter.contains("PersonalAccount.reserved(metric.kind, "
                                        + "isHeadline: metric.id == facts.headlineID)")
              && listMeter.contains("ReserveMark(reserve: barReserve(metric))"))
    // AND THE HEADLINE IS STATED, NOT INFERRED FROM THE STYLING. The card marks its headline row
    // `prominent`, and reading the water line off that flag would put a hatch back on unprotected bars
    // the day `prominent` comes to mean anything else. The identity is passed instead, and the row that
    // gets it is the headline one and no other (codex review, 2026-09-05).
    let cardHost = readSource("Tally/Views/AccountCardView.swift")
    check("the card tells the headline row that it is one, and tells no other row so",
          cardHost.contains("reserve: facts.reservePercent, isHeadline: true)")
              && cardHost.components(separatedBy: "isHeadline: true").count == 2)
    check("…and the reading is gated on that fact rather than on `prominent`",
          !cardMeter.contains("prominent ? reserve")
              && cardMeter.contains("isHeadline: Bool = false"))
    check("…so neither draws it from the account's number on every window it reports",
          !cardMeter.contains("ReserveMark(reserve: reserve)")
              && !listMeter.contains("ReserveMark(reserve: facts.reservePercent)"))
    // The removal reaches this block, the one thing in that file keyed by a directory rather than by an
    // account id.
    check("removing an account puts this block through the rule above",
          policySource.contains("accountSettings = AccountRoles.removingHome(accountSettings, home: home)"))
    // The Artifact publishing guard is retired, so marking an account no longer writes its setting.
    check("marking an account no longer writes the retired Artifact setting",
          !memberBody(policySource, from: "func setPersonalAccount").contains("artifactAccount"))

    // THE DOCUMENT ITSELF IS THE CONTRACT, and it is written by one process and read by another:
    // the app publishes `~/.tally/state.json` and the `tally` supervisor steers real launches by
    // it. THE TWO HALVES ARE NO LONGER MIRRORED IN TEXT - they compile the ONE file that holds the
    // rules (Tally/Core/AccountReserve.swift, listed under both targets in project.yml), like the
    // other shared contracts there. A rule spelled once per target is a rule that can come to mean
    // two things, and this one decides quota: read literally, a second spelling is a water line the
    // launcher walks straight through, or quota held back on an account whose Settings row shows
    // none. That drift was real for a day and is what this convergence closed (2026-08-20: the CLI
    // read a reserve off an unmarked account, the app read the same entry as zero).
    //
    // So what is checked here is that the CLI reader DELEGATES rather than re-spells. Both files are
    // asserted readable first: an empty string satisfies nothing below, but it would satisfy a
    // `!contains`, and two of these are that.
    check("the app publishes the block at the top level, and omits it while it is empty",
          policySource.contains("var accounts: [String: AccountRoleSetting]?")
              && policySource.contains("accounts: accountSettings.isEmpty ? nil : accountSettings"))
    let cliReader = readSource("TallyCLI/AccountReserveReader.swift")
    check("the CLI's reader of that block is readable from here", !cliReader.isEmpty)
    check("…and decodes it into the shared entry type rather than one of its own",
          cliReader.contains("var accounts: [String: AccountRoleSetting]?"))
    check("…and asks the shared rules for the answer it gives",
          cliReader.contains("AccountRoles.reserve(settings, home: account.launchHome)")
              && !cliReader.contains("personalHome"))
    // The negative half, which is the one that actually holds the line: no second role word, no second
    // clamp, no second normalization. Any of the three coming back is the drift returning.
    check("…and spells no rule of its own",
          !cliReader.contains("= \"personal\"") && !cliReader.contains("min(max(")
              && !cliReader.contains("normalizedConfigHome("))
    let generator = readSource("project.yml")
    check("the project definition is readable from here", !generator.isEmpty)
    // The app compiles it by living in `Tally/`; the CLI has to be told, so THAT is the line that can go
    // missing, and going missing is a build failure rather than a drift - which is the point of moving
    // the rules here rather than mirroring them.
    check("…and the CLI target is told to compile the one file the rules live in",
          generator.contains("- path: Tally/Core/AccountReserve.swift")
              && readSource("Tally/Core/AccountReserve.swift")
                  .contains("static let personal = \"personal\""))

    // EVERY WORD OF THE NEW ROW IS IN THE CATALOGUE, in all four translations: the app ships five
    // languages, and a sentence that reaches somebody in English on a Japanese machine is a missing
    // translation nobody notices until they see it.
    let catalogue = (try? Data(contentsOf: URL(fileURLWithPath:
        "Tally/Resources/Localizable.xcstrings")))
        .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
    let catalogueStrings = catalogue?["strings"] as? [String: Any] ?? [:]
    check("the string catalogue is readable from this suite", !catalogueStrings.isEmpty)
    for word in ["Personal", "Personal account (web)",
                 "Keep at least %lld%% of the week, the 5h window and the flagship one for web use",
                 "Kept for web use",
                 "Tally leaves this much of the account's weekly, 5-hour and flagship-model quota alone "
                     + "when it picks or moves sessions by itself, because your browser draws on all "
                     + "three. The flagship window holds the same line rather than being emptied under "
                     + "it, and launching on it yourself always works.",
                 "The account you are signed into on claude.ai. Tally can keep part of its quota free for you."] {
        let entry = catalogueStrings[word] as? [String: Any]
        let localizations = entry?["localizations"] as? [String: Any] ?? [:]
        check("\(word.prefix(30)) is translated into every language Tally ships",
              ["zh-Hant", "zh-Hans", "ja", "ko"].allSatisfy { localizations[$0] != nil })
    }
    check("the retired Artifact strings are gone from the catalogue",
          !catalogueStrings.keys.contains { $0.contains("rtifact") })

    // MARK: - Rename in place and drag to reorder (B-1033)

    // What a rename stores: the empty field, blanks and the default name all mean "no nickname".
    check("an empty rename restores the default name",
          AccountIdentity.nickname(typed: "", defaultLabel: "Claude 2") == nil)
    check("so do blanks", AccountIdentity.nickname(typed: "   ", defaultLabel: "Claude 2") == nil)
    check("and the default name typed back in",
          AccountIdentity.nickname(typed: " Claude 2 ", defaultLabel: "Claude 2") == nil)
    check("anything else is stored trimmed",
          AccountIdentity.nickname(typed: "  Work ", defaultLabel: "Claude 2") == "Work")

    // The hot-zone table, cell by cell, read off the two views (neither compiles in here).
    let fieldSource = readSource("Tally/Views/AccountNameField.swift")
    let pendingSource = readSource("Tally/Views/SettingsPendingAccountRow.swift")
    check("a click on the name opens the field", fieldSource.contains(".onTapGesture { isEditing = true }"))
    check("Enter saves and closes it; Esc closes without saving",
          fieldSource.contains(".onSubmit { commit() }") && fieldSource.contains(".onExitCommand { isEditing = false }"))
    check("only a deliberate close saves, once, through the one nickname rule; unmounting writes nothing",
          fieldSource.contains("override = AccountIdentity.nickname(typed: text, defaultLabel: defaultLabel)")
              && fieldSource.components(separatedBy: "override =").count == 2 && fieldSource.contains("guard isEditing else { return }")
              && !memberBody(fieldSource, from: ".onDisappear {").contains("override"))
    check("a click anywhere but the field saves and closes it, and still lands where it was aimed",
          fieldSource.contains("if !Self.isInFieldEditor(event) { commit() }")
              && fieldSource.contains("return event  // the click still reaches")
              && fieldSource.contains("NSEvent.removeMonitor(monitor)"))
    check("one rename field: the menu opens the same one, the popover is gone",
          !paneSource.contains("AccountRenamePopover") && !paneSource.contains(".popover(")
              && paneSource.contains("rename: { renamingAccountID = item.id }")
              && paneSource.contains("AccountNameField("))
    check("closing one row's field never closes another's",
          paneSource.contains("else if renamingAccountID == item.id { renamingAccountID = nil }"))
    check("the stand-in row for an add in flight can be neither renamed nor dragged",
          !pendingSource.contains("AccountNameField") && !pendingSource.contains("Gesture")
              && !pendingSource.contains("CardFramePreferenceKey"))
    let dragBody = memberBody(paneSource, from: "private func reorderDrag(")
    check("a row being renamed does not lift", dragBody.contains("renamingAccountID != grip.id"))
    check("only siblings are drop targets, and the move stays inside the provider",
          dragBody.contains("excluding: lift.id, orderedIDs: siblings")
              && dragBody.contains("settings.moveAccountWithinProvider(")
              && paneSource.contains(".highPriorityGesture(reorderDrag(siblings: items.map(\\.id)))"))
    // B-1388: the Settings rows drag the panel's way, through the same shared pieces.
    check("the drag lifts the row under its start and probes with the copy's centre, like the panel",
          dragBody.contains("ReorderLift(grabbing: value.startLocation, at: value.location,")
              && dragBody.contains("reorderTarget(at: lift.previewCentre, frames: rowFrames,")
              && readSource("Tally/Views/PopoverCardGrid.swift")
                  .contains("ReorderLift(grabbing: value.startLocation, at: value.location,"))
    check("the gesture lives on the card, never on a row it reorders",
          !paneSource.contains(".gesture(reorderDrag(") && !paneSource.contains("proxy.frame(in: .global)"))
    check("the row carries the panel's grip on its outer edge",
          readSource("Tally/Views/SettingsAccountRowCompact.swift").contains("ReorderHandle(bright:")
              && readSource("Tally/Views/AccountListRowView.swift").contains("ReorderHandle(bright:"))
    // Frames and pointer from a real drag on the demo Settings list (B-1388): rows 648pt wide from
    // x 196. Grabbed by the right-edge grip at x 830 on row c5 and pulled up over c4's middle.
    let rowFrames: [String: CGRect] = [
        "c1": CGRect(x: 196, y: 97.5, width: 648, height: 28),
        "c4": CGRect(x: 196, y: 219.5, width: 648, height: 28),
        "c5": CGRect(x: 196, y: 248, width: 648, height: 28),
        "x1": CGRect(x: 196, y: 341.5, width: 648, height: 28)]
    let rowIDs = ["c1", "c4", "c5"]
    let grab = CGPoint(x: 830, y: 262)
    /// The target when the grip grabbed at `grab` has been pulled to `pointer`, probed the panel's way.
    func targetWhenPulled(to pointer: CGPoint) -> String? {
        ReorderLift(grabbing: grab, at: pointer, frames: rowFrames).flatMap {
            reorderTarget(at: $0.previewCentre, frames: rowFrames, excluding: "c5", orderedIDs: rowIDs)
        }
    }
    check("the grab locks in the row under the drag's start",
          ReorderLift(grabbing: grab, at: CGPoint(x: 830, y: 233), frames: rowFrames)?.id == "c5")
    check("the pointer itself sits in every row's side dead zone: probing with it never reorders",
          reorderTarget(at: CGPoint(x: 830, y: 233), frames: rowFrames, excluding: "c5",
                        orderedIDs: rowIDs) == nil)
    check("the lifted copy's centre over the next row's middle takes its place",
          targetWhenPulled(to: CGPoint(x: 830, y: 233)) == "c4")
    check("grazing a row's edge is not yet over it", targetWhenPulled(to: CGPoint(x: 830, y: 248)) == nil)
    check("a row of another provider is never a target",
          targetWhenPulled(to: CGPoint(x: 830, y: 369)) == nil)
    check("a grab on a gap between rows lifts nothing",
          ReorderLift(grabbing: CGPoint(x: 830, y: 290), at: CGPoint(x: 830, y: 280),
                      frames: rowFrames) == nil)
    let settingsSource = readSource("Tally/Stores/SettingsStore.swift")
    check("which refuses a target from another provider",
          settingsSource.contains("guard siblings.contains(dragged), siblings.contains(target) else { return false }"))
    check("and the order it writes is the one the menu bar redraws from",
          settingsSource.contains("UsageStore.shared.onChange?()   // keep the AppKit menu-bar order in sync")
              && settingsSource.contains("UserDefaults.standard.set(accountOrder, forKey: \"accountOrder\")"))

    // MARK: - The sharing mark on the home (B-1033 D), against real directories

    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("accountrow-sharing-\(UUID().uuidString)")
    func home(_ name: String) -> String {
        let dir = root.appendingPathComponent(name)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.path
    }
    let main = home(".claude")
    for item in ["skills", "hooks"] { try? fm.createDirectory(atPath: main + "/" + item, withIntermediateDirectories: true) }
    let full = home(".claude3"), partial = home(".claude4"), own = home(".claude5")
    for item in ["skills", "hooks"] { try? fm.createSymbolicLink(atPath: full + "/" + item, withDestinationPath: main + "/" + item) }
    try? fm.createSymbolicLink(atPath: partial + "/skills", withDestinationPath: main + "/skills")
    try? fm.createDirectory(atPath: partial + "/hooks", withIntermediateDirectories: true)
    try? fm.createDirectory(atPath: own + "/skills", withIntermediateDirectories: true)
    let tagOf = { (secondary: String) in
        HarnessSharing.report(primaryHome: main, secondaryHome: secondary, providerID: "claude").tag
    }
    check("every layer linked to the primary is shared", tagOf(full) == .shared)
    check("some linked and some its own is partly shared", tagOf(partial) == .partial)
    check("its own harness carries no mark", tagOf(own) == nil)
    check("nor does an account with nothing to compare",
          HarnessSharing.Report().tag == nil)
    try? fm.removeItem(at: root)
    let tagSource = readSource("Tally/Views/AccountHomeTag.swift")
    check("the mark is worked out off the main thread",
          tagSource.contains("await Task.detached(priority: .utility) {")
              && !paneSource.contains("HarnessSharing.report("))
    check("the primary is never marked against itself",
          readSource("Tally/Views/SettingsAccountRowCompact.swift")
              .contains("if primary?.id != item.id, let report = sharing[item.id]"))
    // Each provider group reports only its own rows, the demo fixture included: an assignment let
    // the second group's report wipe the first group's marks (P2-of 49cba1b).
    check("each provider group merges its sharing reports rather than replacing the other's",
          paneSource.contains("sharing.merge(demo) { $1 }")
              && paneSource.contains("sharing.merge(await AccountHomeTag.reports(")
              && !paneSource.contains("sharing = "))
    check("the pane has one row layout",
          !paneSource.contains("density") && paneSource.contains("compactRow(")
              && !fm.fileExists(atPath: "Tally/Views/SettingsAccountRowLoose.swift"))

    // MARK: - The compact row's two usage columns, matched by kind

    func metric(_ kind: MetricKind) -> UsageMetric {
        UsageMetric(id: kind.rawValue, kind: kind, label: kind.rawValue, modelName: nil,
                    usedPercent: 40, severity: .normal, resetsAt: nil, isActive: false)
    }
    let weeklyOnly = UsageMetric.columns([metric(.weeklyAll)])
    check("a weekly-only plan fills the weekly column and leaves 5h empty",
          weeklyOnly.session == nil && weeklyOnly.weekly?.kind == .weeklyAll)
    let both = UsageMetric.columns([metric(.weeklyModel), metric(.weeklyAll), metric(.session)])
    check("each window lands under its own header whatever the order",
          both.session?.kind == .session && both.weekly?.kind == .weeklyAll)
    check("the compact row reads its columns by kind, not by position",
          readSource("Tally/Views/SettingsAccountRowCompact.swift")
              .contains("UsageMetric.columns(usage.metrics)"))

    // MARK: - The account column of a login that just landed (B-1702)

    check("a new login with no address yet says it is signing in",
          AccountIdentity.column(email: nil, signingIn: true, home: "~/.claude8") == .signingIn)
    check("an address wins over signing in",
          AccountIdentity.column(email: "a@b", signingIn: true, home: "~/.claude8") == .address("a@b"))
    check("an account that was not just added shows its home, and an empty address is none",
          AccountIdentity.column(email: nil, signingIn: false, home: "~/.claude8") == .home("~/.claude8")
              && AccountIdentity.column(email: "", signingIn: false, home: "~/.claude8") == .home("~/.claude8"))

    print(failed == 0 ? "ALL \(passed) PASS" : "\(failed) FAILED")
    exit(failed == 0 ? 0 : 1)
}
