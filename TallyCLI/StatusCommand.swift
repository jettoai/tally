// `tally status` - print every account's remaining windows (`--json` for scripts).
import Darwin
import Foundation

func runStatus(json: Bool = false) {
    let read = readSnapshot()
    if case .missing(appRunning: true) = read, !json {
        // The app is up but has published nothing, which it only does while it holds zero accounts.
        // The same exit as a snapshot that lists none: 0. (The JSON shape keeps exit 1 and the
        // sentence on stderr below: its contract has no empty report to print.)
        print(noAccountsYetText)
        print("next: \(noAccountsYetNextStep) · \(tallyStatusHelpHint)")
        return // rc 0
    }
    let (snapshot, problem) = snapshotPair(read)
    if let problem { warn(problem) }
    guard let snapshot else {
        // THE RUN WITH NO REPORT IN IT IS THE ONE THAT NEEDS THE WAY OUT MOST: there is no snapshot
        // before the app has run once, so this is what somebody typing the binary's own name gets on
        // a fresh machine, and the warning above it names a file rather than a command. Same line as
        // the full report ends on and on the same stream, so it is read in the same place whichever
        // way this command came out - the human output is prose either way, and the JSON shape is
        // the contract, so it stays silent here as it does at the foot of the report.
        if !json { print(tallyStatusHelpHint) }
        exit(1)
    }
    // What each account's owner keeps for their own use, read once for the whole report: the arrow
    // predicts a launch and the advisor's verdict is about the capacity Tally may actually spend,
    // so both read it (AccountReserve.swift).
    let reserves = accountReserves()
    let advisor = loadAdvisorReadings(plans: accountPlans(snapshot),
                                      reserves: accountReserveIDs(snapshot, reserves),
                                      flagship: accountFlagshipModels(snapshot),
                                      live: advisorLiveAccounts(snapshot))
    // The arrow marks the account a launch WOULD land on, so it has to skip what the launcher
    // skips: a quarantined account (see Quarantine.swift). Read once for both output shapes.
    //
    // Through the same overlay the launcher applies, and keyed on the directory this command was
    // run in: a project that declares opus is predicted on opus. A status that answered from the
    // fleet-wide default would name a different account than the launch a line later lands on,
    // which is the one thing a prediction may never do (ProjectPolicy.swift).
    let projectKey = projectPolicyKey()
    let projectFile = loadProjectPolicies()
    let policies = Dictionary(uniqueKeysWithValues: providers.map {
        ($0.id, effectivePolicy(launchPolicy($0.id),
                                project: projectFile.policy($0.id, for: projectKey)))
    })
    let quarantined = policies.mapValues { quarantinedAccounts(forPrimary: $0.model) }
    let profile = statusProjectProfile(projectFile, key: projectKey)
    if json {
        // Only the JSON shape carries the live sessions: the human output is a fleet summary, and
        // these are per-conversation answers a script asks for by name (SessionInventory.swift) -
        // how big the conversation on each account is, and where every session on the machine is
        // running. ONE VALUE for both blocks, which is one scan: asked separately they could
        // describe different moments.
        let live = sessionReadings()
        // A private build's read-only rows (OverlayStatus.swift) join HERE and nowhere else:
        // send, clear and every other reader of `sessionReadings()` keep seeing this Mac only.
        print(encodeStatusReport(statusReport(snapshot, policies: policies, advisor: advisor,
                                              quarantined: quarantined,
                                              accountSessions: live.accountSessions,
                                              sessions: live.sessions + OverlayStatus.extraSessions(now: Date()),
                                              projectPolicy: profile, reserves: reserves)))
        return
    }
    // Said before the rows, because it changes how they read: these arrows were placed under this
    // project's model, not under the app's.
    let declaredHere = projectFile.declared(for: projectKey)
    for provider in providers {
        guard let declared = declaredHere[provider.id] else { continue }
        // Named as the rows below name it: the id is what the profile stores, and printing it
        // beside a list of labels asks the reader to do the join themselves.
        print("project \(projectKey): \(provider.id) runs " +
              projectPolicySummary(declared,
                                   accountLabel: projectPolicyAccountLabel(declared, in: snapshot)))
    }
    // One instant for every row, so two windows on one line cannot straddle a reset.
    let reportedAt = Date()
    for provider in providers {
        let accounts = snapshot.accounts.filter { $0.provider == provider.id }
        guard !accounts.isEmpty else { continue }
        let policy = policies[provider.id] ?? LaunchPolicy()
        // Both markers from the one resolver the JSON uses (StatusReport.swift), so the two output
        // shapes cannot disagree about which account a launch would land on.
        let (bestID, pinnedID) = launchMarkers(providerID: provider.id, in: snapshot, policy: policy,
                                               quarantined: quarantined[provider.id] ?? [],
                                               reserves: reserves)
        for account in accounts {
            let pinned = account.id == pinnedID
            let marker = account.id == bestID ? "→" : " "
            var state = account.error.map { " !\($0)" } ?? (account.isStale ? " (stale)" : "")
            if pinned { state += " (pinned)" }
            state += resetStatusSuffix(account) + sharedLoginSuffix(account, in: accounts)
            print("\(marker) \(account.label): " +
                  "session \(account.statusFigure(account.sessionRemaining, resetsAt: account.sessionResetsAt, now: reportedAt)) · " +
                  "weekly \(account.statusFigure(account.weeklyRemaining, resetsAt: account.weeklyResetsAt, now: reportedAt)) · " +
                  "model \(account.statusFigure(account.modelRemaining, resetsAt: account.modelResetsAt, now: reportedAt))\(state)")
        }
        // The pooled cross-account view: the share of each pool still unspent ("fable pool 12%"),
        // with a dry forecast or a sustainable tick. THE ONLY CLI SURFACE THAT PRINTS A POOL - the
        // status line is a session reading (this account, this model, this account's windows), and
        // this report is where somebody asks about the fleet. Present only while the app's fleet
        // gauge is on; older snapshots carry only the single headline pool.
        let pools = (snapshot.fleetPools?[provider.id]
            ?? snapshot.fleet?[provider.id].map { [$0] } ?? [])
            .filter { $0.capacity > 0 }
        if !pools.isEmpty {
            let now = Date()
            let pieces = pools.map { pool -> String in
                var text = (pool.plan.map { "\($0.lowercased()) " } ?? "")
                    + "\(poolLabel(pool.poolName)) "
                    + poolRemainingFigure(remaining: pool.remaining, capacity: pool.capacity)
                if let dryAt = pool.dryAt, dryAt > now {
                    text += " (~\(shortETA(dryAt.timeIntervalSince(now))) left)"
                } else if pool.sustainable {
                    text += " ✓"
                }
                return text
            }
            print("  fleet: \(pieces.joined(separator: " · "))")
        }
    }
    // The "should I add an account?" verdict per provider, from the recorded burn history. One
    // trailing line each (only when there is a reading), same vocabulary as the panel's strip.
    for reading in advisor {
        print("advisor: \(reading.provider) \(advisorHeadline(reading, in: snapshot))")
    }
    // AND WHETHER THE MACHINE UNDER ALL OF IT IS STILL STANDING UP, which no other line here can
    // say: every figure above is about a subscription, and the 2026-09-05 incident was a laptop
    // with no memory left running sessions whose quota was fine (HostHealthLogic.swift). Fail-open
    // on the advisor's terms - a Tally that is not running has published no report, and a report
    // this build cannot read is the same answer, so the section is simply absent.
    if let host = hostHealthStatusLine(loadHostHealthReport()) { print(host) }
    // …and the way out of this report into everything else the binary does (`tallyStatusHelpHint`).
    // Human output only: the JSON shape returned above, and a line of prose in it would be a parse
    // error for every script reading the contract.
    print(tallyStatusHelpHint)
}
