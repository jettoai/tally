import SwiftUI

/// A single setup for both assistants, with individual controls for existing installations.
struct SettingsCodexHarness: View {
    var active = true
    @State private var harness = CodexHarnessStore.shared
    @State private var confirmingRemoval = false
    @State private var expanded = false

    private var disabled: Bool { !harness.mayWrite || harness.busy || harness.removingApp || harness.state == "not-inspected" }

    private var summary: String {
        if harness.ready && harness.needsFullPath {
            return L("Your terminal may use a different command. Run ~/.local/bin/ty ls to list Tally windows.")
        }
        if harness.ready { return L("Open a new conversation and ask your assistant to list your Tally windows.") }
        return L("Set up ty, the agent guide and inbox reminders for detected accounts. Project rules stay unchanged.")
    }

    @ViewBuilder private var quickSetup: some View {
        SettingsRow(title: "Claude Code + Codex", subtitle: summary,
                    icon: "bubble.left.and.bubble.right", info: info) {
            HStack(spacing: 10) {
                if harness.busy { ProgressView().controlSize(.small) }
                if harness.ready {
                    SettingsStatusBadge(text: L("Installed"), tone: .good)
                    Button(L("Remove")) { confirmingRemoval = true }
                        .buttonStyle(InlineButtonStyle())
                        .accessibilityIdentifier("agent-disconnect")
                } else {
                    Button(harness.hasInstallation ? L("Repair") : L("Set Up")) { harness.setup() }
                        .buttonStyle(.borderedProminent)
                        .disabled(harness.shortcutBlocked)
                        .accessibilityIdentifier("agent-setup")
                }
            }
            .disabled(disabled)
        }
        .confirmationDialog(L("Remove agent setup?"), isPresented: $confirmingRemoval, titleVisibility: .visible) {
            Button(L("Remove"), role: .destructive) { harness.disconnect() }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("Removes the app shortcut, guide and reminders. Keeps conversations, project rules and separately installed commands."))
        }
        if harness.shortcut == .conflict {
            SettingsSubRow(title: L("Another file uses ~/.local/bin/ty and will be kept. You can still install the guide separately."), tint: TallyColor.warning)
        } else if harness.otherCommand {
            SettingsSubRow(title: L("Your terminal already has another ty command. It will be kept. You can still install the guide separately."), tint: TallyColor.warning)
        } else if harness.shortcut == .legacy {
            SettingsSubRow(title: L("Your separately installed ty stays under your control."))
        }
        if harness.retainedAdaptations > 0 {
            SettingsSubRow(title: L("Separate project or user rules are kept. Manage them with ty harness status."))
        }
        if harness.hasInstallation && harness.needsReview {
            SettingsSubRow(title: L("For Codex inbox reminders, review the new hooks in each account's /hooks menu."),
                           tint: TallyColor.warning)
        }
        if harness.hasInstallation && (harness.requiresUpdate || !harness.changes.isEmpty) {
            SettingsSubRow(title: L("Setup needs attention. Choose Manage for details."), tint: TallyColor.warning)
        }
        if let error = IntegrationsCapture.harnessChangesPreview ?? harness.error {
            SettingsSubRow(title: error, tint: TallyColor.warning).textSelection(.enabled)
        }
        SettingsSubRow(title: harness.shortcutReady ? "~/.local/bin/ty" : L("Individual components")) {
            Button { expanded.toggle() } label: {
                Label(L("Manage"), systemImage: expanded ? "chevron.up" : "chevron.down")
            }
            .buttonStyle(InlineButtonStyle())
            .accessibilityIdentifier("agent-components")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            quickSetup
            if expanded || harness.previewRoot != nil || harness.shortcutBlocked || IntegrationsCapture.showNotInInstallAll {
                components
            }
        }
        .disabled(harness.removingApp)
        .task { if active { harness.inspect() } }
        .onChange(of: active) { if active { harness.inspect() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if active { harness.inspect() }
        }
    }

    @ViewBuilder private var components: some View {
        if !harness.changes.isEmpty {
            Text(verbatim: harness.changes.joined(separator: "\n"))
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                .padding(.horizontal, 16).padding(.bottom, 8)
        }
        SettingsDivider()
        SettingsRow(title: "ty + tally", subtitle: "~/.local/bin", icon: "terminal") {
            if harness.shortcut == .managed {
                Button(L("Remove agent setup?")) { confirmingRemoval = true }
                    .buttonStyle(InlineButtonStyle()).disabled(disabled)
            } else if harness.shortcut == .absent && !harness.otherCommand {
                Button(L("Set Up")) { harness.setup() }
                    .buttonStyle(InlineButtonStyle()).disabled(disabled)
            } else {
                SettingsStatusBadge(text: harness.shortcut == .legacy ? L("Installed") : L("Needs attention"),
                                    tone: harness.shortcut == .legacy ? .good : .attention)
            }
        }
        SettingsDivider()
        SettingsRow(title: L("Harness tools"), subtitle: L("Skill and inbox reminders for Claude Code and Codex together."),
                    icon: "wrench.and.screwdriver", info: info) {
            HStack(spacing: 10) {
                if harness.busy { ProgressView().controlSize(.small) }
                SettingsStatusBadge(text: statusTitle, tone: statusTone)
                if !harness.hasInstallation {
                    Button(L("Install")) { harness.install() }
                        .disabled(!harness.mayWrite || harness.busy || harness.state == "not-inspected")
                        .accessibilityIdentifier("harness-install")
                } else {
                    if harness.shortcutBlocked && (harness.state == "incomplete" || harness.requiresUpdate) {
                        Button(L("Repair")) { harness.install() }.disabled(disabled)
                    }
                    Button(L("Remove")) { harness.remove() }
                        .foregroundStyle(.secondary)
                        .disabled(!harness.mayWrite || harness.busy).accessibilityIdentifier("harness-remove")
                }
            }
            .buttonStyle(InlineButtonStyle())
        }
        if !harness.hasInstallation || IntegrationsCapture.showNotInInstallAll {
            SettingsSubRow(title: L("Not part of Install all. Use this row's Install button."))
        }
        if harness.previewRoot != nil {
            SettingsSubRow(title: L("Isolated preview: changes stay in the temporary fixture."))
        }
    }

    private var info: String {
        let what = L("Installs the Tally harness skill and inbox reminders for Claude Code and Codex together. Ask either assistant to adapt your harness or handle messages in the current project.")
        guard harness.hasInstallation else { return what }
        return what + " " + L("The skill works across projects and determines the relevant harness from your current directory and request. Existing project adaptations are removed separately.")
    }

    private var statusTitle: String {
        if harness.requiresUpdate { return L("Needs attention") }
        switch harness.state {
        case "installed": return L("Installed")
        case "incomplete": return L("Needs attention")
        case "not-installed": return L("Not installed")
        default: return L("Checking…")
        }
    }

    private var statusTone: SettingsStatusBadge.Tone {
        if harness.requiresUpdate { return .attention }
        switch harness.state {
        case "installed": return .good
        case "incomplete": return .attention
        default: return .neutral
        }
    }
}
