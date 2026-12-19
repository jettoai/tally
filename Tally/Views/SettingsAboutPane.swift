import SwiftUI

/// The Settings window's About pane, in three sections: an identity card (who this build is, its
/// version, when it last looked for an update), the update switches, and the privacy switches.
/// Split out of SettingsView.swift at the repo's 500-line cap, along the one-file-per-pane seam.
extension SettingsView {
    /// Not private: the pane switch that renders it (`SettingsView.paneContent`) is in the other
    /// file, and `private` in Swift is file-scoped.
    var aboutPane: some View {
        SettingsPage(title: L("About"), subtitle: L("Version, updates and what Tally sends.")) {
            // A development build says so once, here, rather than in a hover on the DEV tag.
            SettingsDevBanner(message: L("Runs beside the installed app and never updates itself."))
            SettingsIdentityCard()

            // The Sparkle rows live in their own file (SettingsUpdateRows): the two switches carry a
            // hidden Sparkle-side dependency that needs truthful local state, not computed bindings.
            SettingsSection(L("Updates"), symbol: "arrow.triangle.2.circlepath") {
                SettingsUpdateRows()
            }

            SettingsSection(L("Privacy"), symbol: "hand.raised") {
                SettingsErrorReportingRow()
                SettingsDivider()
                SettingsUsagePingRow()
            }

            // The window's way out: the status item's secondary-click menu was the only Quit.
            HStack(spacing: 12) {
                PageActionButton(title: L("Quit Tally")) { NSApp.terminate(nil) }
                Spacer()
                UninstallTallyButton { try await removeOptionalIntegrations() }
            }
        }
    }
}

extension SettingsView {
    /// Refresh after Harness cleanup. Some of the optional rows share a settings file.
    @MainActor
    private func removeOptionalIntegrations() async throws {
        let store = IntegrationsStore.shared
        func removals() -> [() -> Void] {
            store.refresh()
            return managedRemovalActions(store)
        }
        // Keep /usr/local/bin/tally available until all its dependants are detached.
        store.runKeepingErrors(Array(removals().reversed()))
        if let task = store.cliElevationTask { await task.value }
        if let problem = store.lastError { throw HarnessError(problem) }
        guard removals().isEmpty else { throw HarnessError(L("Some integrations still need attention. Review Settings > Integrations.")) }
    }
}

/// Only this explicit, confirmed action may move the running bundle. A quit,
/// a Sparkle replacement or another copy moving in Finder never triggers it.
private struct UninstallTallyButton: View {
    let removeOptional: @MainActor () async throws -> Void
    @State private var confirming = false
    @State private var failure: String?
    private var harness: CodexHarnessStore { .shared }

    var body: some View {
        if harness.removingApp { ProgressView().controlSize(.small) }
        PageActionButton(title: L("Uninstall Tally"), symbol: "trash", destructive: true) {
            confirming = true
        }
        .disabled(BuildVariant.isUnshipped || harness.busy || harness.removingApp)
        .confirmationDialog(L("Uninstall Tally?"), isPresented: $confirming, titleVisibility: .visible) {
            Button(L("Uninstall Tally"), role: .destructive) { Task { await uninstall() } }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("Remove Tally commands, guides, hooks, login item and Tally additions to user and project rules. Move this app to the Trash. Keep your accounts, conversations and your own rules."))
        }
        .alert(L("Tally was not moved to the Trash"), isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) {
            Button(L("OK")) {}
        } message: { Text(verbatim: failure ?? "") }
    }

    @MainActor
    private func uninstall() async {
        guard !BuildVariant.isUnshipped, !harness.busy, !harness.removingApp else { return }
        harness.removingApp = true
        defer { harness.removingApp = false }
        do {
            let app = Bundle.main.bundleURL
            let manager = FileManager.default
            let unavailable = HarnessError(L("Some integrations still need attention. Review Settings > Integrations."))
            let identity = try app.resourceValues(forKeys: [.fileResourceIdentifierKey, .isSymbolicLinkKey])
            guard app.pathExtension == "app", identity.isSymbolicLink == false,
                  let original = identity.fileResourceIdentifier, IntegrationsStore.shared.cliElevationTask == nil else {
                throw unavailable
            }
            let report = try await Task.detached {
                try CodexHarnessStore.lifecycle("uninstall", includeAdaptations: true)
            }.value
            let result = try HarnessIO.object(report)
            guard result["shortcut"] as? String != "managed", result["alias"] as? String != "managed",
                  result["retainedAdaptations"] as? Int == 0 else { throw unavailable }
            try await removeOptional()
            if LaunchAtLoginService.current.isRegistered { try LaunchAtLoginService.setRegistered(false) }
            var live = app
            live.removeAllCachedResourceValues()
            let current = try live.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
            guard let current, original.isEqual(current) else { throw unavailable }
            try manager.trashItem(at: app, resultingItemURL: nil)
            NSApp.terminate(nil)
        } catch {
            failure = error.localizedDescription
            harness.removingApp = false
            harness.inspect()
        }
    }
}

/// The About pane's top card: card B spanning all four columns (700 x 96), with the build's identity
/// on the left and its version on the right.
struct SettingsIdentityCard: View {
    var body: some View {
        TileGrid {
            TileCard(span: 4) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .center, spacing: 0) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .center, spacing: 8) {
                                TallyWordmarkView(glyphHeight: 20)
                                buildTag
                            }
                            TallyBatonView(segments: 3, carrying: 1, width: 40, thickness: 4)
                            HStack(spacing: 6) {
                                Text(L("by")).foregroundStyle(.secondary)
                                ProviderIconShape(pathData: ProviderMarks.jettoWordmark, inset: 0)
                                    .fill(Color.secondary, style: FillStyle(eoFill: true))
                                    .frame(width: 44, height: 10)
                                Text(verbatim: "\u{00B7}").foregroundStyle(.tertiary)
                                Link("jetto.ai", destination: URL(string: "https://jetto.ai")!)
                            }
                            .font(.system(size: PageType.note))
                        }
                        Spacer(minLength: 16)
                        versionColumn
                    }
                    .padding(.horizontal, PageSkeleton.rowInsetH)
                    .padding(.vertical, 16)
                }
                .frame(maxWidth: .infinity, minHeight: PageSkeleton.tileHeight)
            }
        }
    }

    /// Which of the look-alike builds is this? DEV for the Debug flavour, "Local build" for a
    /// source-built release (dormant updater, stuck on its version forever); the installed stable
    /// shows nothing extra, its update rows below are the tell.
    @ViewBuilder
    private var buildTag: some View {
        if BuildVariant.isDev {
            capsuleTag(Text(verbatim: TallyDevTagView.label))
        } else if !UpdateAvailability.shared.updaterActive {
            capsuleTag(Text(L("Local build")))
                .tallyTooltip(L("Built from source without an update feed - it cannot update itself"))
        }
    }

    private func capsuleTag(_ text: Text) -> some View {
        text
            .font(.caption2)
            .foregroundStyle(TallyColor.warning)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Capsule().fill(TallyColor.warning.opacity(0.15)))
    }

    private var versionColumn: some View {
        VStack(alignment: .trailing, spacing: 6) {
            Text("v\(BuildVariant.version ?? "\u{2014}")")
                .font(.system(size: 18, weight: .semibold).monospacedDigit())
            if !UpdateAvailability.shared.updaterActive, OverlayApp.noUpdateNote == nil {
                Link("GitHub Releases", destination: URL(string: "https://github.com/jettoai/tally/releases")!)
                    .font(.system(size: PageType.note))
            }
        }
    }
}
