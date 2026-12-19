import SwiftUI

/// The first-run welcome window: one screen at a time, each with one job (WelcomeScreen). The
/// store derives which; this only draws it. Width is fixed at 560; the height follows the screen
/// and is reported up so the window can fit it (WelcomeWindowController, through its SurfaceSizer).
struct WelcomeView: View {
    @Bindable var store: WelcomeStore
    let onContentSize: (CGSize) -> Void

    var body: some View {
        let screen = store.screen
        VStack(spacing: 0) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable().interpolation(.high)
                .frame(width: 68, height: 68)
                .padding(.top, 44)   // the sizer drops the title bar's safe area, so this is the distance from the window's top
            Text(title(screen))
                .font(.system(size: 22, weight: .semibold))
                .multilineTextAlignment(.center)
                .padding(.top, 22)
            if let sub = subtitle(screen) {
                Text(sub)
                    .font(.system(size: 13.5)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
            }
            content(screen)
            footer(screen)
        }
        .padding(.horizontal, 36)
        .padding(.bottom, 28)
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
        // `onChange(initial:)` like the dashboard's reporter (PopoverRootView.sizeReporter): a preference
        // key reported 0x0 once and never again inside the sizer's hosting view (B-4829).
        .background(GeometryReader { proxy in
            Color.clear.onChange(of: proxy.size, initial: true) { _, size in onContentSize(size) }
        })
    }

    // MARK: Words

    private func title(_ screen: WelcomeScreen) -> String {
        switch screen {
        case .detecting: return L("Tally is in your menu bar")
        case .found:
            let n = store.rows.count
            return n == 1 ? L("Found 1 account") : String(format: L("Found %lld accounts"), n)
        case .needsCLI(let p): return WelcomeCopy.installTitle(p)
        case .installing: return L("Installing Claude Code")
        case .installFailed: return L("Install didn't finish")
        case .waiting(let p): return WelcomeCopy.waitingTitle(p)
        case .waitingStalled(let p): return WelcomeCopy.stalledTitle(p)
        case .signIn(let p): return WelcomeCopy.signInTitle(p)
        case .signingIn: return L("Finish in your browser")
        case .success: return L("You're all set")
        case .failed: return L("Sign-in didn't finish")
        }
    }

    private func subtitle(_ screen: WelcomeScreen) -> String? {
        switch screen {
        case .detecting:
            return OverlayApp.welcomeSubtitle ?? L("It shows every Claude and Codex account you pay for, side by side. Click it any time.")
        case .found:
            let from = WelcomeCopy.readFrom(store.foundProviders)
            return store.rows.count == 1
                ? String(format: L("Tally reads its usage from %@. Nothing to set up."), from)
                : String(format: L("Tally reads their usage from %@. Nothing to set up."), from)
        case .needsCLI(let p): return WelcomeCopy.installBlurb(p)
        case .installing: return WelcomeCopy.installingBody
        case .installFailed: return store.installReport.map { WelcomeCopy.installFailureBody($0.failure) }
        case .waiting: return L("Keep this window open. It moves on by itself when the install finishes.")
        case .waitingStalled: return WelcomeCopy.stalledBody
        case .signIn(let p): return WelcomeCopy.signInBlurb(p)
        case .signingIn(let p): return WelcomeCopy.signingInBody(p)
        case .success: return WelcomeCopy.successBody
        case .failed(_, let reason): return WelcomeCopy.failureBody(reason)
        }
    }

    // MARK: Middle

    @ViewBuilder
    private func content(_ screen: WelcomeScreen) -> some View {
        switch screen {
        case .detecting:
            menuBarHint.padding(.top, 26)
            statusCard {
                ProgressView().controlSize(.small)
            } title: {
                L("Looking for Claude Code and Codex on this Mac")
            } detail: {
                L("This takes a second.")
            }
            .padding(.top, 16)
        case .found:
            rowsCard.padding(.top, 26)
            note(L("Tally only reads usage. It never sees your password or sign-in token."))
            assistantRow
            loginRow
        case .needsCLI(let p):
            let rechecked = store.recheckedMissing == p
            if rechecked { notFoundCard(p).padding(.top, 26) }
            if ClaudeInstall.supports(p) {
                // The sign-in step carries no line of its own: the subtitle of the next page says the browser opens.
                steps([(.todo, L("Install Claude Code")), (.todo, WelcomeCopy.signInTitle(p))],
                      details: [0: WelcomeCopy.officialScript])
                commandBox(p).padding(.top, 18)
                HStack(spacing: 18) {
                    link(L("Anthropic's install guide")) { store.openInstallGuide() }
                    link(L("Install in Terminal instead")) { store.installInTerminal() }
                    Spacer(minLength: 0)
                }
                .padding(.top, 12)
            } else {
                commandBox(p).padding(.top, rechecked ? 18 : 26)
                note(L("Tally opens Terminal with this line already running. Nothing to copy or paste. When Terminal says it's installed, come back here."))
            }
        case .installing(let p):
            steps([(.active, L("Installing Claude Code")), (.todo, WelcomeCopy.signInTitle(p))],
                  details: [0: WelcomeCopy.installProgress(store.installStage)])
            detailsToggle.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 14)
            if store.showInstallDetails { detailsBox.padding(.top, 8) }
        case .installFailed:
            if let line = store.installReport?.lastLine, !line.isEmpty {
                warningCard {
                    Text(L("The install script said:")).font(.system(size: 13)).foregroundStyle(.secondary)
                    Text(verbatim: line).font(.system(size: 12.5, design: .monospaced)).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 22)
            }
            statusCard {
                Image(systemName: "terminal").font(.system(size: 17)).foregroundStyle(.secondary)
            } title: { L("Rather use Terminal?") } detail: { L("Tally can open it with the same line already running. Nothing to paste.") }
            .padding(.top, 12)
            if store.showInstallDetails { detailsBox.padding(.top, 12) }
        case .waiting(let p):
            let start = store.terminalInstall
            steps([(start == .opening ? .active : .done, WelcomeCopy.terminalFirstStep(start)),
                   (start == .opening ? .todo : .active, WelcomeCopy.terminalSecondStep(start)),
                   (.todo, String(format: L("Tally finds %@"), WelcomeCopy.cliName(p)))],
                  details: [0: store.terminalOpenSlow ? L("If macOS asks whether to open it, choose Open.") : nil,
                            1: start == .copied ? nil : WelcomeCopy.terminalSecondDetail(p)].compactMapValues { $0 })
        case .waitingStalled(let p):
            note(WelcomeCopy.stalledNote(p)).padding(.top, 14)
        case .signIn(let p):
            // Asked once per render: each answer resolves the CLI and walks the login PATH.
            let advice = store.pathAdvice(p)
            statusCard {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 20)).foregroundStyle(TallyColor.normal)
            } title: {
                String(format: L("%@ is ready"), WelcomeCopy.cliName(p))
            } detail: {
                if case .foundIn(let location) = CLIPathAdvice.installedDetail(
                    location: store.installedLocation(p), terminalFinds: advice == nil) {
                    String(format: L("Found in %@"), location)
                } else { "" }
            }
            .padding(.top, 26)
        case .signingIn:
            // The tick is the CLI's own word that the browser opened, not the click that asked for it.
            let login: [(StepState, String)] = [
                (store.browserOpened ? .done : .active, L(store.browserOpened ? "Browser opened" : "Opening your browser…")),
                (store.browserOpened ? .active : .todo, L("Waiting for you to approve")),
            ]
            if store.installedThisRun {
                steps([(.done, L("Claude Code installed"))] + login)
            } else {
                steps(login + [(.todo, L("Your usage appears here"))])
            }
        case .success:
            rowsCard.padding(.top, 26)
            if let email = store.rows.first?.email { note(email) }
            // Asked once per render, like the sign-in page's answer was.
            if let advice = store.pathAdvice(store.finishedProviderID) {
                PathFixBlock(advice: advice, copy: store.copyText).padding(.top, 18)
            }
            assistantRow
            loginRow
        case .failed:
            EmptyView()
        }
    }

    // MARK: Bottom

    @ViewBuilder
    private func footer(_ screen: WelcomeScreen) -> some View {
        HStack(spacing: 12) {
            switch screen {
            case .detecting:
                EmptyView()
            case .found:
                link(L("Add another account")) { store.secondary() }
                Spacer()
                prominent(store.installAssistant ? L("Finish and Set Up") : L("Show My Usage")) { store.primary() }
            case .needsCLI(let p):
                link(L("Check again")) { store.checkAgain(p) }
                    .padding(.trailing, 6)
                link(WelcomeCopy.useOtherProvider(p)) { store.secondary() }
                Spacer()
                prominent(ClaudeInstall.supports(p) ? L("Install and Sign In") : L("Install in Terminal")) { store.primary() }
            case .installing:
                link(L("Anthropic's install guide")) { store.openInstallGuide() }
                Spacer()
                plain(L("Cancel")) { store.secondary() }.keyboardShortcut(.cancelAction)
            case .installFailed:
                detailsToggle
                Spacer()
                plain(L("Install in Terminal")) { store.installInTerminal() }
                prominent(L("Try Again")) { store.primary() }
            case .waiting, .waitingStalled:
                link(L("Back")) { store.secondary() }
                Spacer()
                plain(L("Open Terminal Again")) { store.installInTerminal() }
            case .signIn(let p):
                link(WelcomeCopy.useOtherProvider(p)) { store.secondary() }
                Spacer()
                prominent(L("Sign In with Browser")) { store.primary() }
            case .signingIn:
                link(L("Browser didn't open? Open it again")) { store.openBrowserAgain() }
                Spacer()
                plain(L("Cancel")) { store.secondary() }.keyboardShortcut(.cancelAction)
            case .success:
                Spacer()
                plain(L("Add Another Account")) { store.secondary() }
                prominent(store.installAssistant ? L("Finish and Set Up") : L("Show My Usage")) { store.primary() }
            case .failed:
                Spacer()
                plain(L("Cancel")) { store.secondary() }.keyboardShortcut(.cancelAction)
                prominent(L("Try Again")) { store.primary() }
            }
        }
        .padding(.top, screen == .detecting ? 0 : 30)
    }

    // MARK: Pieces

    private var menuBarHint: some View {
        HStack(spacing: 14) {
            Text(L("Top right of your screen")).font(.system(size: 13.5))
            Spacer()
            Image(systemName: "switch.2").font(.system(size: 13)).foregroundStyle(.secondary)
            // The symbol the real status item wears until it has accounts to draw.
            Image(systemName: StatusItemController.fallbackSymbolName)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 30, height: 24)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.15)))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: 1.5))
            Image(systemName: "wifi").font(.system(size: 13)).foregroundStyle(.secondary)
            Text(Date.now.formatted(date: .omitted, time: .shortened))
                .font(.system(size: 13.5)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .modifier(CardStyle())
    }

    private func statusCard<Icon: View>(@ViewBuilder icon: () -> Icon, title: () -> String,
                                        detail: () -> String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            icon().frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title()).font(.system(size: 14, weight: .semibold))
                let text = detail()
                if !text.isEmpty { Text(text).font(.system(size: 13)).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .modifier(CardStyle())
    }

    private var rowsCard: some View {
        VStack(spacing: 0) {
            ForEach(Array(store.rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 { Divider().padding(.horizontal, 14) }
                WelcomeAccountRow(row: row)
            }
        }
        .modifier(CardStyle())
    }

    /// The yellow card for what the user should know but has not done wrong.
    private func warningCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "info.circle.fill").font(.system(size: 18)).foregroundStyle(TallyColor.warning)
                .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 8) { content() }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .background(RoundedRectangle(cornerRadius: 12).fill(TallyColor.warning.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(TallyColor.warning.opacity(0.35), lineWidth: 1))
    }

    /// needsCLI after "Check again" found nothing: where Tally looked.
    private func notFoundCard(_ providerID: String) -> some View {
        let home = CLISearchPath.shared.home
        let places = CLISearchPath.shared.fixedDirectories.map { CLIPathAdvice.display($0, home: home) }
        return warningCard {
            Text(String(format: L("Tally still can't find %1$@. It looked in %2$@ and your shell's PATH. If you installed it somewhere else, installing once more with the official command puts it where Tally looks."),
                        WelcomeCopy.cliName(providerID), places.joined(separator: ", ")))
                .font(.system(size: 13)).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func commandBox(_ providerID: String) -> some View {
        HStack(spacing: 12) {
            Text(verbatim: WelcomeFlow.installCommand(providerID: providerID))
                .font(.system(size: 13, design: .monospaced))
                .lineLimit(1).minimumScaleFactor(0.8)
            Spacer(minLength: 0)
            Button(L("Copy")) { store.copyCommand(providerID) }
                .controlSize(.regular)
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .modifier(CardStyle())
    }

    private var detailsToggle: some View {
        link(store.showInstallDetails ? L("Hide Details") : L("Show Details")) { store.toggleInstallDetails() }
    }

    /// The install's own output, control codes removed (the same text the log file holds).
    private var detailsBox: some View {
        ScrollView {
            Text(verbatim: store.installLines.joined(separator: "\n"))
                .font(.system(size: 11.5, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14).padding(.vertical, 10)
        }
        .frame(height: 110)
        .modifier(CardStyle())
    }

    private enum StepState { case done, active, todo }

    private func steps(_ items: [(StepState, String)], details: [Int: String] = [:]) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .top, spacing: 12) {
                    Group {
                        switch item.0 {
                        case .done:
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 21)).foregroundStyle(TallyColor.normal)
                        case .active: ProgressView().controlSize(.small)
                        case .todo:
                            Circle().stroke(Color.secondary.opacity(0.6), lineWidth: 1.5).frame(width: 19, height: 19)
                        }
                    }
                    .frame(width: 22, height: 22)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.1)
                            .font(.system(size: 14, weight: item.0 == .active ? .semibold : .regular))
                            .foregroundStyle(item.0 == .todo ? Color.secondary : Color.primary)
                        if let detail = details[index] {
                            Text(detail).font(.system(size: 12.5)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.top, 2)
                    Spacer(minLength: 0)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 28)
    }

    /// The box a finishing button reads (WelcomeStore.commitLoginChoice): no card around it, so it
    /// reads as a setting rather than as information.
    private var assistantRow: some View {
        Toggle(isOn: $store.installAssistant) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("Set up AI assistant integration")).font(.system(size: 13.5))
                Text(L("Install ty, the assistant guide, and inbox hooks when you finish. Project rules are not changed. Manage this later in Settings > Integrations."))
                    .font(.system(size: 12.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(.checkbox)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 18)
    }

    private var loginRow: some View {
        Toggle(isOn: $store.openAtLogin) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("Open Tally when you log in")).font(.system(size: 13.5))
                Text(L("macOS will let you know once. You can turn this off in Settings."))
                    .font(.system(size: 12.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(.checkbox)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 18)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12.5)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 12)
    }

    private func prominent(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(label).font(.system(size: 14)).padding(.horizontal, 6) }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .keyboardShortcut(.defaultAction)
    }

    private func plain(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(label).font(.system(size: 14)).padding(.horizontal, 6) }
            .buttonStyle(.bordered).controlSize(.large)
    }

    private func link(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(label).font(.system(size: 14)).foregroundStyle(Color.accentColor) }
            .buttonStyle(.plain)
    }
}

/// The soft rounded box every block on these screens sits in.
private struct CardStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.09), lineWidth: 1))
    }
}

/// One account line: mark, name, plan chip, then the 5-hour and weekly meters.
private struct WelcomeAccountRow: View {
    let row: WelcomeRow

    var body: some View {
        HStack(spacing: 10) {
            ProviderIconView(providerID: row.providerID, size: 17, usesProviderColor: true)
            Text(row.name).font(.system(size: 15, weight: .semibold))
                .lineLimit(1).minimumScaleFactor(0.8)
            if let plan = row.plan {
                Text(plan)
                    .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.08)))
            }
            Spacer(minLength: 8)
            if row.isLoading {
                ProgressView().controlSize(.mini)
                Text(L("Loading…")).font(.system(size: 12.5)).foregroundStyle(.secondary)
            } else {
                meter(row.session)
                meter(row.weekly)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
    }

    @ViewBuilder
    private func meter(_ meter: WelcomeRow.Meter?) -> some View {
        if let meter {
            HStack(spacing: 7) {
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.1))
                    Capsule().fill(color(meter.severity))
                        .frame(width: 52 * CGFloat(max(0, min(100, meter.leftPercent))) / 100)
                }
                .frame(width: 52, height: 5)
                Text(verbatim: "\(meter.leftPercent)%")
                    .font(.system(size: 14.5, weight: .semibold)).monospacedDigit().fixedSize()
                Text(verbatim: meter.resetText).font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize()
            }
        }
    }

    private func color(_ severity: MetricSeverity) -> Color {
        severity == .unknown ? TallyColor.normal : severity.color
    }
}
