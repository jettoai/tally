import SwiftUI
import AppKit

/// What the panel remembers about its one-time nudge, the tally-command invite (PanelHints). Every
/// write goes through here, and demo-data launches (screenshots) keep their answers for that launch
/// only, the way `ErrorReportingNoticeStrip` does: a capture must not tell the real defaults it has
/// been read.
@MainActor
@Observable
final class PanelHintMemory {
    static let shared = PanelHintMemory()

    private(set) var opens: Int
    private(set) var inviteDismissed: Bool
    /// `-TallyPanelHintPreview invite|off`: Dev builds and demo data only, like every capture flag.
    static var preview: PanelHints.Preview? {
        guard BuildVariant.isDev || DemoUsage.isActive else { return nil }
        return PanelHints.preview(named: UserDefaults.standard.string(forKey: CaptureLaunch.panelHintPreview))
    }

    /// A demo launch and a held preview read and write nothing real.
    private let persists = !DemoUsage.isActive && PanelHintMemory.preview == nil
    private let defaults = UserDefaults.standard

    private init() {
        opens = persists ? defaults.integer(forKey: PanelHints.opensKey) : 0
        inviteDismissed = persists && defaults.bool(forKey: PanelHints.inviteDismissedKey)
    }

    /// One more opening with data; returns the new count.
    func countOpen() -> Int {
        opens += 1
        if persists { defaults.set(opens, forKey: PanelHints.opensKey) }
        return opens
    }

    func dismissInvite() {
        inviteDismissed = true
        if persists { defaults.set(true, forKey: PanelHints.inviteDismissedKey) }
    }
}

extension UsageStore {
    func hasAccount(of providerID: String) -> Bool { accounts.contains { $0.providerID == providerID } }

    /// The invite's words for this Mac's accounts (PanelHints.inviteCopy).
    var inviteCopy: PanelHints.InviteCopy? {
        PanelHints.inviteCopy(hasClaude: hasAccount(of: "claude"), hasCodex: hasAccount(of: "codex"))
    }
}

/// The invite, and the snapshot of what the panel looked like WHEN IT APPEARED that decides it (see
/// `PanelHints.showsInvite`). It is held under the scrolling region, at its own height: inside the
/// scroll view a panel capped to a short display scrolled it away.
struct PanelHintsSection: View {
    let store: UsageStore

    private let memory = PanelHintMemory.shared
    @State private var opensAtAppear = 0
    @State private var commandAbsentAtAppear = false
    @State private var countedThisAppearance = false
    private let integrations = IntegrationsStore.shared

    private var hasReading: Bool { store.accounts.contains { !$0.metrics.isEmpty } }

    private var inviteShows: Bool {
        if let held = PanelHintMemory.preview { return held == .invite && !memory.inviteDismissed }
        return PanelHints.showsInvite(
            opensAtAppear: opensAtAppear, dismissed: memory.inviteDismissed,
            commandAbsent: commandAbsentAtAppear && integrations.cliToolPresence == .absent,
            hasClaude: store.hasAccount(of: "claude"), hasCodex: store.hasAccount(of: "codex"))
    }

    var body: some View {
        VStack(spacing: 0) {
            // A held preview with no Claude or Codex account still draws the card, in the Claude words.
            if inviteShows {
                let copy = store.inviteCopy ?? .claude
                TallyCommandInviteCard(
                    copy: copy,
                    onSetUp: { TallyCommandWindowController.shared.show(copy: copy) },
                    onDismiss: { memory.dismissInvite() })
            }
            // Something to appear: a body that is empty draws nothing, and `onAppear` is not
            // reliably delivered for nothing.
            Color.clear.frame(height: 0)
        }
        .onAppear {
            countedThisAppearance = false
            commandAbsentAtAppear = IntegrationsStore.detectCLIToolPresence() == .absent
            countIfReadable()
        }
        // A first reading can land after the panel is already up; that opening still counts.
        .onChange(of: hasReading) { _, _ in countIfReadable() }
    }

    private func countIfReadable() {
        guard !countedThisAppearance else { return }
        guard PanelHints.countsAsOpen(hasAccounts: !store.accounts.isEmpty, anyReading: hasReading) else {
            opensAtAppear = memory.opens
            return
        }
        countedThisAppearance = true
        opensAtAppear = memory.countOpen()
    }
}

/// The mark on the invite card: a solid brand dot with an ink glyph inside it. Ink, not
/// brand-on-tint: green glyphs on a pale green dot measured 1.8:1.
struct PanelHintGlyph<Glyph: View>: View {
    let diameter: CGFloat
    @ViewBuilder let glyph: () -> Glyph

    /// The system's own near-black (#1D1D1F), held constant in both appearances because it sits on
    /// the brand green, not on the panel. A neutral, not a new brand colour.
    static var ink: Color { Color(red: 0.114, green: 0.114, blue: 0.122) }

    var body: some View {
        Circle().fill(TallyColor.brand)
            .frame(width: diameter, height: diameter)
            .overlay { glyph().foregroundStyle(Self.ink) }
            .accessibilityHidden(true)
    }
}

/// The neutral button the invite uses: grey fill, hairline edge, the callout radius.
struct PanelHintButtonStyle: ButtonStyle {
    var fontSize: CGFloat = 12.5

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: TallyMetrics.calloutRadius, style: .continuous)
        configuration.label
            .font(.system(size: fontSize, weight: .semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 12).padding(.vertical, 5)
            .background(shape.fill(Color.primary.opacity(configuration.isPressed ? 0.12 : 0.06)))
            .overlay(shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: TallyMetrics.hairline))
            .contentShape(shape)
    }
}

/// Copy with commands in it, in the one convention the catalog uses for them: a run between
/// backticks is set in the monospaced face, the rest keeps the font the caller gives the Text.
enum HintText {
    static func withCode(_ text: String, size: CGFloat) -> Text {
        var out = AttributedString()
        for (index, part) in text.split(separator: "`", omittingEmptySubsequences: false).enumerated() {
            var run = AttributedString(String(part))
            if index % 2 == 1 { run.font = .system(size: size, design: .monospaced) }
            out.append(run)
        }
        return Text(out)
    }
}
