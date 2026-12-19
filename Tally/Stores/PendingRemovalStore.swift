import Foundation
import Observation

/// Removing an account is two acts: the account leaves every screen NOW, and its folder goes to the
/// Trash ten seconds later unless the user pressed Undo (the rules are Rust's: `FfiPendingRemovals`,
/// rust/crates/core/src/accounts/pending_removal.rs). Pressing remove changes no setting, no pin and
/// no file, so Undo has nothing to put back except the rows it hid.
///
/// The three writes of one removal (accept, undo, deadline) all go through this store; the hiding
/// itself is `UsageStore.holdForRemoval` and the executing is `RemoveAccountAction.execute`.
@MainActor
@Observable
final class PendingRemovalStore {
    static let shared = PendingRemovalStore()
    static let window: TimeInterval = 10

    /// One bar on the panel and on the Settings page: "Removed X · Undo", or the reason a folder
    /// would not move (no Undo then, the row is already back).
    struct Bar: Identifiable, Equatable {
        let id: UInt64
        let name: String
        var failed = false
        /// The folder really went to the Trash: the same bar now says so, with no Undo (there is
        /// nothing left to undo), and goes away by itself after `movedBarSeconds`.
        var moved = false
    }

    static let movedBarSeconds: TimeInterval = 5

    private struct Held {
        let accountID: String, providerID: String, home: String
        let taken: UsageStore.HeldAccount
    }

    private(set) var bars: [Bar] = []
    private var held: [UInt64: Held] = [:]
    private let engine = FfiPendingRemovals()
    @ObservationIgnored private var timer: Task<Void, Never>?

    private init() {
        // The launch policy file leaves out the pin of an account that is leaving (`publishedPolicies`).
        LaunchPolicyStore.shared.accountIsLeaving = { PendingRemovalStore.shared.isHidden($0) }
    }

    /// Read from view bodies and store filters alike: the count read makes SwiftUI re-ask when a
    /// removal starts or ends, the answer is the Rust state's.
    func isHidden(_ accountID: String) -> Bool {
        _ = held.count
        return engine.isHidden(accountId: accountID)
    }

    private func nowMs() -> UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }

    func remove(accountID: String, providerID: String, label: String, home: String) {
        // Re-asked here rather than trusted from the menu: the main home is not removable down any path.
        guard accountHomeIsRemovable(providerID: providerID, home: home, fresh: true),
              let ticket = engine.accept(accountId: accountID, nowMs: nowMs(),
                                         windowMs: UInt64(Self.window * 1000)) else { return }
        // The same clock the per-operation timing lines use: `click` at acceptance, `row_landed` once
        // the rows are out of the store (`basis=store`, not pixels).
        let trace = AccountOperationTrace.begin(providerID: providerID, kind: .remove)
        held[ticket] = Held(accountID: accountID, providerID: providerID, home: home,
                            taken: UsageStore.shared.holdForRemoval(accountID))
        // Both files again, now that the account is listed as removing (`heldAccounts`).
        UsageStore.shared.commitWithdrawal(of: [accountID])
        bars.append(Bar(id: ticket, name: label))
        trace.mark(.rowLanded)
        armTimer()
    }

    func undo(_ ticket: UInt64) {
        guard engine.undo(ticket: ticket, nowMs: nowMs()), let entry = held.removeValue(forKey: ticket)
        else { return }
        bars.removeAll { $0.id == ticket }
        UsageStore.shared.releaseHold(entry.taken)
        UsageStore.shared.commitWithdrawal(of: [])  // no longer removing: the entry and the pin return
    }

    /// The accounts inside their grace period or on their way to the Trash: out of the roster, still
    /// named to the CLI as `removing` until the move ends one way or the other.
    var heldAccounts: [ProviderAccount] {
        held.values.map { entry in
            entry.taken.discovered ?? ProviderAccount(id: entry.accountID, providerID: entry.providerID,
                                                      label: URL(fileURLWithPath: entry.home).lastPathComponent,
                                                      locator: [:], launchHome: entry.home)
        }
    }

    /// The user closed the bar: no point waiting out the clock.
    func dismiss(_ ticket: UInt64) {
        if let bar = bars.first(where: { $0.id == ticket }), bar.failed || bar.moved {
            bars.removeAll { $0.id == ticket }
        } else if engine.expire(ticket: ticket) {
            execute(ticket, refresh: true)
        }
    }

    /// App quitting: whatever is still waiting happens now, so a removal is never silently dropped.
    func flushForQuit() {
        for ticket in engine.flush() { execute(ticket, refresh: false) }
    }

    private func armTimer() {
        timer?.cancel()
        let next = bars.lazy.filter { !$0.failed && !$0.moved }.compactMap { self.engine.remainingMs(ticket: $0.id, nowMs: self.nowMs()) }.min()
        guard let next else { return }
        timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: (next + 20) * 1_000_000)
            guard !Task.isCancelled, let self else { return }
            for ticket in self.engine.due(nowMs: self.nowMs()) { self.execute(ticket, refresh: true) }
            self.armTimer()
        }
    }

    private func execute(_ ticket: UInt64, refresh: Bool) {
        guard let entry = held[ticket] else { return }
        let moved = RemoveAccountAction.execute(accountID: entry.accountID, providerID: entry.providerID,
                                                home: entry.home,
                                                defaultLabel: entry.taken.discovered?.label ?? "")
        _ = engine.finish(ticket: ticket)
        held[ticket] = nil
        if moved {
            // The same bar turns into the confirmation that it is done, and clears itself.
            if let at = bars.firstIndex(where: { $0.id == ticket }) {
                bars[at].moved = true
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(Self.movedBarSeconds))
                    self?.bars.removeAll { $0.id == ticket && $0.moved }
                }
            }
            UsageStore.shared.commitWithdrawal(of: [])  // gone for good: it stops being named at all
            if refresh { Task { await UsageStore.shared.refresh(userInitiated: true) } }
        } else {
            // The folder is still where it was: the row returns with everything it had, and the bar
            // says why. No alert, no window.
            UsageStore.shared.releaseHold(entry.taken)
            UsageStore.shared.commitWithdrawal(of: [])
            if let at = bars.firstIndex(where: { $0.id == ticket }) { bars[at].failed = true }
        }
    }
}
