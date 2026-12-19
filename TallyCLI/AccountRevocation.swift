import Foundation

// What the `tally` CLI does with the app's published withdrawals (Snapshot.withdrawn): a typed name
// resolved against the WHOLE roster before eligibility is judged, a pin or an explicit path that
// cannot be launched named by its reason, and a last re-read of both files right before the exec.
// The rules are Rust's (rust/crates/core/src/accounts/eligibility.rs); this file only reads files
// and builds the facts.

extension Snapshot {
    struct Revoked: Decodable, Equatable {
        var id: String
        var provider: String
        var label: String
        var home: String?
        /// `Eligibility.name`: "removing", "disabled", "signedOut" or "noSubscription".
        var reason: String
    }
}

func revocationText(label: String, reason: FfiEligibility) -> String {
    switch reason {
    case .removing: return "\(label) is being removed in Tally"
    case .disabled: return "\(label) is switched off in Tally - turn it back on in Settings"
    case .signedOut: return "\(label) is signed out - renew its login in Tally"
    case .noSubscription: return "\(label) has no subscription, so there is nothing to launch on"
    case .unknown: return "\(label) cannot be confirmed launchable right now - give Tally a moment and try again"
    case .eligible: return label
    }
}

/// The reason a launch target is withdrawn, by account id or by the home the launch would use. A home
/// that still has an open account on it (a row with a launch home the app has not withdrawn) is not
/// closed by a sibling's withdrawal; the rule is Rust's `find_revoked`.
func revokedReason(id: String?, home: String?, in snapshot: Snapshot?) -> FfiEligibility? {
    guard let list = snapshot?.withdrawn, !list.isEmpty else { return nil }
    let gone = Set(list.map(\.id))
    let open = home == nil ? [] : (snapshot?.accounts ?? [])
        .filter { !gone.contains($0.id) }.compactMap { normalizedConfigHome($0.launchHome) }
    return accountRevokedReason(
        id: id, home: normalizedConfigHome(home), openHomes: open,
        list: list.map { FfiRevoked(id: $0.id, home: normalizedConfigHome($0.home),
                                    reason: accountEligibilityParse(word: $0.reason)) })
}

/// What a row of `accounts` is: a withdrawal outranks everything the row says, no plan is its own
/// answer, a launch home is eligible, and a row with none from an app that publishes withdrawals is
/// unknown rather than guessed signed out (an older app's row is the signed-out case it always was).
func rowEligibility(_ account: Snapshot.Account, in snapshot: Snapshot) -> FfiEligibility {
    if let why = revokedReason(id: account.id, home: nil, in: snapshot) { return why }
    if account.noSubscription == true { return .noSubscription }
    if account.launchHome != nil { return .eligible }
    return snapshot.revision != nil ? .unknown : .signedOut
}

private func configDirName(id: String, provider: String, home: String?) -> String {
    if let home { return URL(fileURLWithPath: home).lastPathComponent }
    return id.hasPrefix("\(provider):") ? String(id.dropFirst(provider.count + 1)) : id
}

/// What one typed name resolved to, with the account a hit stands for.
enum AccountResolved {
    case one(Snapshot.Account)
    case refused(label: String, reason: FfiEligibility)
    case several([Snapshot.Account])
    case none
}

/// `accountMatching`'s answer without the information loss: the whole roster (rows, then accounts
/// only named as withdrawn) is searched, so an exact hit on an account that cannot launch says why.
func accountResolving(_ name: String, provider: String, in snapshot: Snapshot?) -> AccountResolved {
    guard let snapshot else { return .none }
    var accounts = snapshot.accounts.filter { $0.provider == provider }
    let listed = Set(accounts.map(\.id))
    for gone in snapshot.withdrawn ?? [] where gone.provider == provider && !listed.contains(gone.id) {
        accounts.append(Snapshot.Account(id: gone.id, provider: provider, label: gone.label,
                                         launchHome: nil, isStale: false))
    }
    let homes = Dictionary((snapshot.withdrawn ?? []).map { ($0.id, $0.home) },
                           uniquingKeysWith: { first, _ in first })
    let roster = accounts.map { account in
        FfiRosterEntry(id: account.id, label: account.label,
                       dir: configDirName(id: account.id, provider: provider,
                                          home: account.launchHome ?? homes[account.id] ?? nil),
                       eligibility: rowEligibility(account, in: snapshot))
    }
    func row(_ id: String) -> Snapshot.Account? { accounts.first { $0.id == id } }
    switch accountResolveName(query: name, roster: roster) {
    case .one(let id): return row(id).map(AccountResolved.one) ?? .none
    case .refused(let id, let reason): return .refused(label: row(id)?.label ?? name, reason: reason)
    case .several(let ids): return .several(ids.compactMap(row))
    case .noMatch: return .none
    }
}

/// Why the manual pin cannot launch, or nil when nothing the app published says so. Looked up by
/// the pinned id and by the home the policy denormalized, so the fallback to that home cannot
/// reach an account the app has withdrawn.
func pinnedIneligibility(_ snapshot: Snapshot?, policy: LaunchPolicy) -> FfiEligibility? {
    guard policy.mode == "manual", let snapshot else { return nil }
    if let why = revokedReason(id: policy.pinnedAccountID, home: policy.pinnedHome, in: snapshot) {
        return why
    }
    guard let row = snapshot.accounts.first(where: { $0.id == policy.pinnedAccountID }),
          row.launchHome == nil else { return nil }
    return rowEligibility(row, in: snapshot)
}

func pinnedIneligibleNotice(_ reason: FfiEligibility) -> String {
    switch reason {
    case .signedOut: return "pinned account is signed out - renew its login in Tally; picking by headroom instead"
    case .disabled: return "pinned account is switched off in Tally; picking by headroom instead"
    case .noSubscription: return "pinned account has no subscription; picking by headroom instead"
    case .removing: return "pinned account is being removed; picking by headroom instead"
    default: return "pinned account cannot be confirmed launchable right now; picking by headroom instead"
    }
}

/// Only these two close a path: the user took the account away. A signed-out or plan-less home is
/// still the place to sign in (bare `claude` in the default home, or an exported `CLAUDE_CONFIG_DIR`
/// is how a person logs a folder in again), so a launch that names a PATH is let through for those.
func reasonClosesAPath(_ reason: FfiEligibility) -> Bool { reason == .removing || reason == .disabled }

/// The refusal for a launch that would use `home` (an exported path, the default home) when the app
/// has removed or switched off the account that lives there; nil otherwise.
func withdrawnHomeRefusal(_ home: String, in snapshot: Snapshot?) -> String? {
    guard let reason = revokedReason(id: nil, home: home, in: snapshot), reasonClosesAPath(reason)
    else { return nil }
    // The label of the account the reason came from (the first one on that folder with that reason).
    let label = snapshot?.withdrawn?.first {
        normalizedConfigHome($0.home) == normalizedConfigHome(home) && accountEligibilityParse(word: $0.reason) == reason
    }?.label ?? URL(fileURLWithPath: home).lastPathComponent
    return revocationText(label: label, reason: reason)
}

/// The revision the policy file was written under, nil from an app that predates it.
func launchStateRevision(url: URL = stateURL) -> UInt64? {
    struct Header: Decodable { var revision: UInt64? }
    guard let data = try? Data(contentsOf: url) else { return nil }
    return (try? JSONDecoder().decode(Header.self, from: data))?.revision
}

/// The last check before the exec: both files again, so a withdrawal the app committed between the
/// decision and the launch still stops it. Two present revisions that differ are two different
/// writes of the app's state, read between its two file writes, so they are read again a few
/// times; when they still differ the only account refused is the one the policy pins, because the
/// policy is the file a stale answer would come from.
///
/// SHORTCUT: no lock shared with the app, so a withdrawal committed after this read and before the
/// exec is still launched. Narrowing it further needs a cross-process lock held through the spawn.
func revocationRefusalBeforeExec(_ provider: Provider, account: Snapshot.Account,
                                 read: () -> SnapshotRead = { readSnapshot() },
                                 stateRevision: () -> UInt64? = { launchStateRevision() },
                                 policy: (String) -> LaunchPolicy = { launchPolicy($0) },
                                 pause: () -> Void = { usleep(40_000) },
                                 pathRoute: Bool = false) -> String? {
    var latest: Snapshot?
    var agreed = false
    for attempt in 0..<4 {
        guard case .loaded(let snapshot, _) = read() else { return nil }
        latest = snapshot
        if accountRevisionsAgree(snapshot: snapshot.revision, state: stateRevision()) { agreed = true; break }
        if attempt < 3 { pause() }
    }
    guard let snapshot = latest else { return nil }
    // A launch that named a PATH (the default home, an exported config dir) is only stopped by a
    // removal or a switch-off, as at the decision; a pin or a name is stopped by every reason.
    func stops(_ reason: FfiEligibility) -> Bool { !pathRoute || reasonClosesAPath(reason) }
    if let reason = revokedReason(id: account.id, home: account.launchHome, in: snapshot), stops(reason) {
        // Named by the account the reason belongs to: when it came from the folder (a sibling being
        // removed), that is the sibling, not this account.
        let sibling = (snapshot.withdrawn ?? []).contains { $0.id == account.id } ? nil
            : snapshot.withdrawn?.first {
                normalizedConfigHome($0.home) == normalizedConfigHome(account.launchHome)
                    && accountEligibilityParse(word: $0.reason) == reason
            }?.label
        return revocationText(label: sibling ?? account.label, reason: reason)
    }
    if let row = snapshot.accounts.first(where: { $0.id == account.id }), row.launchHome == nil,
       account.launchHome != nil {
        let reason = rowEligibility(row, in: snapshot)
        if stops(reason) { return revocationText(label: account.label, reason: reason) }
    }
    let pin = policy(provider.id)
    if !pathRoute, !agreed, pin.mode == "manual", pin.pinnedAccountID == account.id {
        return revocationText(label: account.label, reason: .unknown)
    }
    return nil
}
