import AppKit
import SwiftUI

/// The one confirm-and-write behind every in-app "reload running sessions" control (the Settings
/// row and the panel footer button). Both surfaces are the same act, so they share this rather than
/// each carrying their own alert: one sentence to translate, one place a change lands.
///
/// The write itself is `writeReloadRequest` from ReloadRequest.swift, compiled into both targets,
/// so the button and `tally reload` stamp the identical file.
enum ReloadAction {
    /// Ask first, then stamp the request. Confirmed on purpose: a button sits one stray click away
    /// from restarting every session on the machine, while typing `tally reload` IS the intent.
    /// The question is a sheet on `window`, the one the button was pressed in.
    ///
    /// The state is read HERE, on the press, and the callers never disable themselves on it: nothing
    /// tells SwiftUI that ~/.tally/supervisor-state changed, so a rendered count goes stale the
    /// moment a session starts or ends. A control disabled by a stale zero reads as broken, and one
    /// enabled by a stale count would silently do nothing. So the button is always live and answers
    /// with what is true at the moment of the click: the confirmation when sessions will act on it,
    /// and the note below when they will not.
    @MainActor
    static func presentConfirm(on window: NSWindow?) {
        let readiness = currentReloadReadiness()
        guard case .ready(let live) = readiness else {
            // Nothing to confirm either way, but the two remaining states are not the same news:
            // one says the machine is idle, the other that sessions are running and need one
            // restart first.
            CentredAlert.notice(title: L("Reload running sessions"), body: readinessNote(readiness),
                                on: window)
            return
        }
        CentredAlert.confirm(
            title: L("Reload running sessions"),
            body: String(format: L(live == 1
                ? "Reload %d running session? Each restarts when it goes idle; conversations continue."
                : "Reload %d running sessions? Each restarts when it goes idle; conversations continue."),
                live),
            confirmTitle: L("Reload"), destructive: false, on: window) { [weak window] confirmed in
            guard confirmed else { return }
            do {
                try writeReloadRequest()
            } catch {
                // A request that never landed must never pass for a quiet success. The question
                // has come down by now, so the notice sits on the same window.
                CentredAlert.notice(title: L("Could not request a reload"),
                                    body: error.localizedDescription, on: window)
            }
        }
    }

    /// What every surface says about a given state, so the alert, the footer tooltip, and the
    /// Settings row cannot disagree. Empty while sessions are registered and will act: there is
    /// nothing to warn about, and the caller supplies its own ordinary wording. Takes the state
    /// rather than reading it, so a caller that already has one does not pay for a second scan.
    @MainActor
    static func readinessNote(_ readiness: ReloadReadiness) -> String {
        switch readiness {
        case .ready: return ""
        case .nothingRunning: return L("No supervised Claude sessions are available to reload")
        case .legacyOnly(let count): return reloadLegacyNotice(count, localize: L)
        }
    }

    /// The tooltip for a control that triggers a reload: the ordinary two-clause explanation, or the
    /// state note when there is something the click will not be able to do. Handed the state the
    /// roster's scan last published (`ReloadReadinessStore`) rather than reading it: a tooltip is
    /// evaluated on every render. Nil (no scan has landed yet) reads as the ordinary wording.
    @MainActor
    static func tooltip(_ readiness: ReloadReadiness?) -> String {
        let note = readiness.map(readinessNote) ?? ""
        guard note.isEmpty else { return note }
        return L("Reload running sessions") + " · " + L("Each restarts when it goes idle")
    }
}

/// A button that asks `ReloadAction`'s question on the window it is drawn in (the panel footer
/// lives in a popover, the pinned panel or the dashboard; the Settings row in Settings).
struct ReloadPressButton<Label: View>: View {
    @State private var host = HostWindowBox()
    @ViewBuilder let label: () -> Label

    var body: some View {
        Button { ReloadAction.presentConfirm(on: host.window) } label: { label() }
            .background(HostWindowReader(box: host))
    }
}
