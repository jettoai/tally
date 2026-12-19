import SwiftUI
import AppKit

/// The popover's launch-control chrome, split out of PopoverRootView for file size: the launch
/// chip on each provider heading (what the next launch will do) and the "?" help popover (how to launch, live
/// shell-integration state). Both render from LaunchPolicyStore so they can never teach or
/// summarize a stale contract.
extension PopoverRootView {
    /// One chip-set per provider with NON-DEFAULT launch settings (continue, permission mode,
    /// model, effort) - "what will I get when I launch". Providers on all defaults contribute
    /// nothing, so an untouched install never shows a launch chip at all.
    private var launchSummaryItems: [(String, [String], String?)] {
        // Demo mode exists for screenshots and promo footage, and the chip reads this machine's
        // real ~/.tally/state.json, which no fixture covers: so in demo it draws nothing.
        guard !DemoUsage.isActive else { return [] }
        return ProviderCatalog.descriptors.compactMap(launchItem)
    }

    /// The chip set a heading shows. Debug captures can pass `-TallyDemoLaunchChip YES` with demo
    /// data to draw this machine's real chip anyway, so a capture shows the heading's trailing end;
    /// a shipped build ignores the flag.
    private var headingLaunchItems: [(String, [String], String?)] {
        guard BuildVariant.isDev, DemoUsage.isActive,
              UserDefaults.standard.bool(forKey: "TallyDemoLaunchChip") else { return launchSummaryItems }
        return ProviderCatalog.descriptors.compactMap(launchItem)
    }

    private func launchItem(_ descriptor: (id: String, name: String)) -> (String, [String], String?)? {
        guard settings.isEnabled(descriptor.id) else { return nil }
        let policy = LaunchPolicyStore.shared.policy(descriptor.id)
        var chips: [String] = []
        if policy.startMode == "continue" { chips.append("continue") }
        // In the provider's own words, the way Settings offers them (`PermissionMode.displayName`):
        // a chip over codex in claude's spelling would name a mode whose flag is spelled somewhere
        // else entirely. The default mode is not a setting, so it is not a chip.
        if let mode = policy.permissionMode, mode != .standard {
            chips.append(mode.displayName(descriptor.id))
        }
        if let model = policy.model { chips.append(launchModelText(descriptor.id, model)) }
        if let effort = policy.effort { chips.append(effort) }
        // Fallback is a conditional path, so it enriches the tooltip only - a chip here
        // would read as "the next launch uses opus", which it doesn't.
        let fallback = policy.fallbackModel.map { model in
            ([model] + [policy.fallbackEffort].compactMap { $0 }).joined(separator: " ")
        }
        return chips.isEmpty ? nil : (descriptor.id, chips, fallback)
    }

    /// A stored Codex family word reads as `Sol (<newest slug>)`, resolved from Codex's model list.
    private func launchModelText(_ providerID: String, _ model: String) -> String {
        providerID == "codex"
            ? codexModelChipLabel(model, catalog: ModelCatalog.codexCatalog() ?? .unavailable(.notFound)) : model
    }

    /// Whether this provider has a launch chip to show (its section heading needs one to exist).
    func hasLaunchChip(_ providerID: String) -> Bool {
        headingLaunchItems.contains { $0.0 == providerID }
    }

    private func launchSummaryTooltip(_ items: [(String, [String], String?)]) -> String {
        L("Next launch") + "\n" + items.map { providerID, chips, fallback in
            var line = ProviderCatalog.displayName(for: providerID) + ": "
                + chips.joined(separator: " · ")
            if let fallback { line += " · " + L("fallback") + " → " + fallback }
            return line
        }.joined(separator: "\n")
    }

    /// The provider's non-default launch settings at the trailing end of its section heading:
    /// model and effort only, in the tertiary grey of a footnote, so the heading stays about quota.
    /// The rest (continue, permission mode, fallback) is in the hover, and a click opens Settings,
    /// where the values are edited - the same entry the old strip above the gauges was. A provider
    /// whose only non-default is the start or permission mode shows the settings glyph instead.
    @ViewBuilder
    func launchChip(_ providerID: String) -> some View {
        if let item = headingLaunchItems.first(where: { $0.0 == providerID }) {
            let policy = LaunchPolicyStore.shared.policy(providerID)
            let shown = [policy.model.map { launchModelText(providerID, $0) }, policy.effort].compactMap { $0 }
            Button {
                StatusItemController.openSettingsWindow()
            } label: {
                Group {
                    if shown.isEmpty {
                        Image(systemName: "slider.horizontal.3")
                    } else {
                        Text(shown.joined(separator: " · "))
                    }
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .tallyTooltip(launchSummaryTooltip([item]))
        }
    }

    /// The "?" popover: every launch command with what it does, the LIVE shell-integration state
    /// (a claim like "bare commands follow the policy" is only true when the shims are actually
    /// installed, so say which), and what clicking a card does.
    var launchHelp: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("Help")).font(.subheadline.weight(.semibold))
            Text(L("Terminal commands")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                // The claude rows follow the configured start mode, so the help never teaches a
                // flag the user's own default already made redundant.
                if LaunchPolicyStore.shared.policy("claude").startMode == "continue" {
                    commandRow("tally claude", caption: L("Continue the latest session (your default)"))
                    commandRow("tally claude --new", caption: L("New session"))
                } else {
                    commandRow("tally claude", caption: L("New session"))
                    commandRow("tally claude --continue", caption: L("Continue the latest session"))
                }
                commandRow("tally claude -w", caption: L("Parallel session in a git worktree (bare -w lists existing)"))
                commandRow("tally worktree", caption: L("List worktrees; remove <name> cleans one up after merge"))
                commandRow("tally codex", caption: L("New session"))
                // The cross-account conversation mover is only taught where it has a job:
                // with every claude home sharing one projects tree (detected, not assumed),
                // conversations are visible everywhere and a bare launch already continues them.
                if !HarnessSharing.allShare(
                    item: "projects",
                    homes: UsageStore.shared.discoveredAccounts
                        .filter { $0.providerID == "claude" }
                        .compactMap(\.launchHome)) {
                    commandRow("tally resume", caption: L("Move this directory's latest conversation to another account and continue there"))
                }
                commandRow("tally reload", caption: L("Restart every supervised session once it goes idle, so edited hooks and skills take effect"))
                commandRow("tally add claude", caption: L("Log in one more Claude account"))
                commandRow("tally add codex", caption: L("Log in one more Codex account"))
                commandRow("tally update", caption: L("Check for app updates now"))
            }
            integrationStatusLine
            Text(L("Panel tips")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text(L("A ✦ in the status line means the session was launched by Tally."))
                Text(L("The ◯ on a card pins that account; clicking the ✓ releases it back to Smart."))
                Text(L("Click a fleet gauge to fold or unfold that provider's cards."))
            }
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(width: 340, alignment: .leading)
        .onAppear { IntegrationsStore.shared.refresh() }
    }

    private func commandRow(_ command: String, caption: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            CopyCommandChip(command: command)
            Text(caption)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    /// Live shim state: installed (both) / partial / none, with the none case pointing at where
    /// to fix it. Refreshed every time the popover opens.
    private var integrationStatusLine: some View {
        let integrations = IntegrationsStore.shared
        let installed = IntegrationsStore.Shim.allCases.filter {
            integrations.shimStatus($0) == .installed
        }
        let icon: String, color: Color, text: String
        if installed.count == IntegrationsStore.Shim.allCases.count {
            (icon, color) = ("checkmark.circle.fill", .green)
            text = L("Shell integration installed: plain claude and codex follow the policy.")
        } else if installed.isEmpty {
            (icon, color) = ("circle.dashed", .secondary)
            text = L("Shell integration not installed: enable it in Settings → Integrations so plain claude and codex follow the policy.")
        } else {
            (icon, color) = ("circle.lefthalf.filled", .orange)
            text = L("Shell integration partially installed: see Settings → Integrations.")
        }
        return HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: icon).font(.caption).foregroundStyle(color)
            Text(text)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
