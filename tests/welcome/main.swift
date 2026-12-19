import Foundation

// The welcome window's rules: which screen detection picks, when the window may open by itself,
// what the preview flag walks. Pure checks against WelcomeFlow.swift, plus three source locks for
// the orderings a type check cannot see.

/// WelcomeCopy.swift asks the app's localizer; here the key is its own English text.
func L(_ key: String) -> String { key }

var failures = 0
func expect(_ condition: Bool, _ name: String) {
    if condition { print("PASS \(name)") } else { failures += 1; print("FAIL \(name)") }
}

// MARK: detection

let none: (String) -> Bool = { _ in false }
let both: (String) -> Bool = { _ in true }
expect(WelcomeFlow.verdict(signedInAccounts: 2, installed: none) == .found,
       "a signed-in account is found even with no CLI on the PATH")
expect(WelcomeFlow.verdict(signedInAccounts: 1, installed: both) == .found,
       "found wins over an installed CLI")
expect(WelcomeFlow.verdict(signedInAccounts: 0, installed: both) == .signIn(providerID: "claude"),
       "both CLIs installed and nobody signed in goes to Claude's sign-in first")
expect(WelcomeFlow.verdict(signedInAccounts: 0, installed: { $0 == "codex" }) == .signIn(providerID: "codex"),
       "only Codex installed goes to Codex's sign-in")
expect(WelcomeFlow.verdict(signedInAccounts: 0, installed: none) == .needsCLI(providerID: "claude"),
       "neither CLI installed offers Claude Code's install")

// "I use X instead" on the sign-in screen (G7): the other provider's sign-in when its CLI is there,
// else its install. Both providers, the other one installed and not.
for p in ["claude", "codex"] {
    let other = WelcomeFlow.otherProvider(p)
    expect(WelcomeFlow.screen(forChoice: other, installed: { $0 == other }) == .signIn(providerID: other),
           "\(p) sign-in, switching to \(other) with its CLI installed, lands on its sign-in")
    expect(WelcomeFlow.screen(forChoice: other, installed: { $0 == p }) == .needsCLI(providerID: other),
           "\(p) sign-in, switching to \(other) without its CLI, lands on its install")
}

// MARK: install commands

expect(WelcomeFlow.installCommand(providerID: "claude") == "curl -fsSL https://claude.ai/install.sh | bash",
       "Claude Code's official installer line")
expect(WelcomeFlow.installCommand(providerID: "codex") == "curl -fsSL https://chatgpt.com/codex/install.sh | sh",
       "Codex's official installer line")
expect(WelcomeFlow.otherProvider("claude") == "codex" && WelcomeFlow.otherProvider("codex") == "claude",
       "the other provider flips both ways")

// MARK: when the window opens by itself

func show(seen: Bool = false, before: Bool = false, restored: Bool = false, record: Bool = true,
          forced: Bool = false, preview: Bool = false) -> Bool {
    WelcomeFlow.shouldShow(seen: seen, hadLaunchedBefore: before, restoredWindow: restored,
                           mayRecordWindowState: record, forced: forced, preview: preview)
}
expect(show(), "a first launch of a fresh Mac opens it")
expect(!show(seen: true), "a Mac that has shown it does not show it again")
expect(!show(before: true), "an update of an app that ran before does not welcome the user")
expect(!show(restored: true), "a launch that restored a window does not add another")
expect(!show(record: false), "a capture launch, which may not write window state, does not open it")
expect(show(seen: true, forced: true), "the force flag opens it on a Mac that has seen it")
expect(show(seen: true, before: true, restored: true, record: false, preview: true),
       "a held preview opens it whatever else is true")
expect(WelcomeFlow.shouldRecordSeen(forced: false, preview: false, mayRecordWindowState: true),
       "a real first run is remembered")
expect(!WelcomeFlow.shouldRecordSeen(forced: true, preview: false, mayRecordWindowState: true)
        && !WelcomeFlow.shouldRecordSeen(forced: false, preview: true, mayRecordWindowState: true)
        && !WelcomeFlow.shouldRecordSeen(forced: false, preview: false, mayRecordWindowState: false),
       "a forced open, a preview and a capture launch are never remembered as the first run")

// MARK: a stalled install wait (G2)

let stall = WelcomeFlow.installStallSeconds
expect(stall == 180, "the install wait stalls at three minutes")
expect(!WelcomeFlow.isInstallStalled(waited: 179, installed: false), "179 seconds without the CLI is still waiting")
expect(WelcomeFlow.isInstallStalled(waited: 180, installed: false), "180 seconds without the CLI has stalled")
expect(WelcomeFlow.isInstallStalled(waited: 181, installed: false), "181 seconds without the CLI has stalled")
expect(!WelcomeFlow.isInstallStalled(waited: 181, installed: true), "an installed CLI beats the clock")
expect(!WelcomeFlow.isInstallStalled(waited: 0, installed: true), "an installed CLI is never stalled")
expect(WelcomeFlow.previewScreen(named: "waiting-stalled") == .waitingStalled(providerID: "claude"),
       "the stalled wait can be held as a preview")
expect(WelcomeFlow.previewNext(after: .waitingStalled(providerID: "claude")) == .signIn(providerID: "claude"),
       "a held stalled wait walks on to sign-in like the plain wait")
expect(WelcomeCopy.stalledBody.contains("Terminal") && WelcomeCopy.stalledBody.contains("online")
        && WelcomeCopy.stalledBody.contains("Open Terminal Again") && !WelcomeCopy.stalledBody.contains("paste"),
       "the stalled screen names the Terminal window, the network and opening Terminal again, never pasting")

// MARK: success copy (G3)

expect(["ty claude", "ty codex", "Settings > Integrations", "menu bar", "now or later"].allSatisfy { WelcomeCopy.successBody.contains($0) },
       "the success page names the menu bar and how to start sessions with the command line tool")

// MARK: failure copy (G8)

let oddReason = "Tally could not prepare a zzz-reason for the new account."
let shown = WelcomeCopy.failureBody(.other(oddReason))
expect(!shown.contains("zzz-reason") && !shown.lowercased().contains("config home"),
       "an unclassified failure never shows the flow's own sentence")
expect(shown.contains("Nothing was changed, so trying again is safe."),
       "an unclassified failure says trying again is safe, like the other three")
expect([WelcomeFailure.timedOut, .reported, .couldNotStart, .other("x")]
        .allSatisfy { WelcomeCopy.failureBody($0).contains("Nothing was changed, so trying again is safe.") },
       "all four failure pages end on the same safe-to-retry sentence")

// MARK: the dev preview

let names = ["detecting", "found", "needs-claude", "waiting", "waiting-stalled", "signin", "signing-in", "success", "failed",
             "signin-offpath", "needs-claude-notfound", "waiting-opening", "waiting-copied",
             "installing", "installing-details", "install-failed", "signing-in-installed", "success-offpath"]
expect(names.allSatisfy { WelcomeFlow.previewScreen(named: $0) != nil }, "all eighteen held screens can be held")
expect(WelcomeFlow.previewScreen(named: "NEEDS-CODEX") == .needsCLI(providerID: "codex"),
       "the Codex install screen can be held, and names are not case sensitive")
expect(WelcomeFlow.previewScreen(named: nil) == nil && WelcomeFlow.previewScreen(named: "YES") == nil
        && WelcomeFlow.previewScreen(named: "") == nil,
       "no value, or one that names no screen, means a real detection from the start")
var walked: [WelcomeScreen] = [.needsCLI(providerID: "claude")]
while let next = WelcomeFlow.previewNext(after: walked.last!), walked.count < 12 { walked.append(next) }
expect(walked == [.needsCLI(providerID: "claude"), .installing(providerID: "claude"),
                  .signingIn(providerID: "claude"), .success],
       "a held Claude install screen walks install, signing in, success and stops")
var walkedCodex: [WelcomeScreen] = [.needsCLI(providerID: "codex")]
while let next = WelcomeFlow.previewNext(after: walkedCodex.last!), walkedCodex.count < 12 { walkedCodex.append(next) }
expect(walkedCodex == [.needsCLI(providerID: "codex"), .waiting(providerID: "codex"),
                       .signIn(providerID: "codex"), .signingIn(providerID: "codex"), .success],
       "a held Codex install screen walks install, wait, sign in, signing in, success and stops")
expect(WelcomeFlow.previewNext(after: .failed(providerID: "claude", reason: .timedOut))
        == .signingIn(providerID: "claude"),
       "Try Again on a held failure runs the sign-in again")

// MARK: Terminal PATH advice (B-3745)

let home = "/h"
func finds(_ path: [String]?, exe: String = "/h/.local/bin/claude",
           runnable: @escaping (String) -> Bool = { _ in false }) -> Bool? {
    CLIPathAdvice.terminalFinds(cli: "claude", executable: exe, loginPATH: path, isRunnable: runnable)
}
expect(finds(["/usr/bin", "/bin"]) == false, "a login PATH without the CLI's directory: Terminal cannot find it")
expect(finds(["/usr/bin", "/h/.local/bin"]) == true, "a login PATH with the CLI's directory: Terminal finds it")
expect(finds(["/h/.local/bin/"]) == true, "a trailing slash on the PATH entry does not hide the directory")
expect(finds(["/usr/bin", "/opt/x"], runnable: { $0 == "/opt/x/claude" }) == true,
       "another install of the same name on the login PATH counts")
expect(finds(nil) == nil, "an unread login PATH is unknown, not a no")

expect(CLIPathAdvice.installedDetail(location: "~/.local/bin", terminalFinds: false) == .none,
       "no 'Found in' line when Terminal is known not to find the CLI")
expect(CLIPathAdvice.installedDetail(location: "~/.local/bin", terminalFinds: true) == .foundIn("~/.local/bin")
        && CLIPathAdvice.installedDetail(location: "~/.local/bin", terminalFinds: nil) == .foundIn("~/.local/bin"),
       "'Found in' stays when Terminal finds it or Tally cannot tell")
expect(CLIPathAdvice.installedDetail(location: nil, terminalFinds: true) == .none, "no location, no line")

func fix(_ dir: String, _ shell: String, existing: Set<String> = []) -> String? {
    CLIPathAdvice.fixCommand(directory: dir, home: home, shell: shell, isReadable: { existing.contains($0) })
}
expect(fix("/h/.local/bin", "zsh") == #"echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc"#, "zsh fix line")
expect(fix("/h/.local/bin", "bash") == #"echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.bash_profile"#, "bash fix line")
let bashFix = { (files: Set<String>) in fix("/h/.local/bin", "bash", existing: files) }
func bashLine(_ rc: String) -> String { #"echo 'export PATH="$HOME/.local/bin:$PATH"' >> "# + rc }
expect(bashFix(["/h/.profile"]) == bashLine("~/.profile"), "bash with only ~/.profile appends there, not a new ~/.bash_profile")
expect(bashFix(["/h/.bash_login"]) == bashLine("~/.bash_login"), "bash with only ~/.bash_login appends there")
expect(bashFix(["/h/.bash_login", "/h/.profile"]) == bashLine("~/.bash_login"),
       "bash reads ~/.bash_login before ~/.profile, so that is the one to append to")
expect(bashFix(["/h/.bash_profile", "/h/.bash_login", "/h/.profile"]) == bashLine("~/.bash_profile"),
       "bash reads ~/.bash_profile first when it exists")
expect(fix("/h/.local/bin", "zsh", existing: ["/h/.profile", "/h/.bash_login"]) == fix("/h/.local/bin", "zsh"),
       "zsh does not depend on which bash files exist")
expect(fix("/h/.local/bin", "dash") == #"echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.profile"#, "sh family fix line")
expect(fix("/h/.local/bin", "fish") == #"fish_add_path "$HOME/.local/bin""#, "fish fix line")
expect(fix("/opt/x/bin", "zsh") == #"echo 'export PATH="/opt/x/bin:$PATH"' >> ~/.zshrc"#,
       "a directory outside home keeps its absolute path")
expect(fix("/h/My Tools", "zsh") == nil && fix("/opt/it's", "zsh") == nil && fix("/opt/$x", "zsh") == nil,
       "a directory that would need quoting gets no line")
expect(fix("/h/.local/bin", "tcsh") == nil, "an unknown shell gets no line")

func word(_ exe: String?, _ finds: Bool?) -> String {
    CLIPathAdvice.commandWord(cli: "claude", executable: exe, terminalFinds: finds, home: home)
}
expect(word("/h/.local/bin/claude", true) == "claude", "the bare name when Terminal finds it")
expect(word("/h/.local/bin/claude", false) == "~/.local/bin/claude", "the full path when it does not")
expect(word("/h/.local/bin/claude", nil) == "~/.local/bin/claude", "the full path when unknown: it works either way")
expect(word(nil, false) == "claude", "nothing found keeps the bare name")
expect(word("/h/My Tools/claude", false) == "'/h/My Tools/claude'", "an unplain path is single-quoted absolute")

func command(_ provider: String, _ homes: [String], word: String, tally: Bool = false) -> String {
    CLIPathAdvice.addAccountCommand(providerID: provider, homes: homes, tallyInstalled: tally, cliWord: word)
}
expect(command("claude", [], word: "claude", tally: true) == "tally add claude", "the tally CLI wins when installed")
expect(command("claude", [], word: "claude") == "claude", "first Claude account, bare name (as before)")
expect(command("claude", [], word: "~/.local/bin/claude") == "~/.local/bin/claude",
       "first Claude account, full path when Terminal cannot find the bare name")
expect(command("claude", ["/h/.claude"], word: "claude") == "CLAUDE_CONFIG_DIR=~/.claude2 claude",
       "second Claude account, bare name (as before)")
expect(command("claude", ["/h/.claude"], word: "~/.local/bin/claude")
        == "CLAUDE_CONFIG_DIR=~/.claude2 ~/.local/bin/claude", "second Claude account, full path")
expect(command("claude", ["/h/.claude", "/h/.claude2"], word: "claude") == "CLAUDE_CONFIG_DIR=~/.claude3 claude",
       "the first unused numbered sibling")
expect(command("codex", [], word: "codex") == "codex login", "first Codex account (as before)")
expect(command("codex", [], word: "~/.local/bin/codex") == "~/.local/bin/codex login", "first Codex account, full path")
expect(command("codex", ["/h/.codex"], word: "codex")
        == "mkdir -p ~/.codex2 && CODEX_HOME=~/.codex2 codex login", "second Codex account (as before)")
expect(command("codex", ["/h/.codex"], word: "~/.local/bin/codex")
        == "mkdir -p ~/.codex2 && CODEX_HOME=~/.codex2 ~/.local/bin/codex login", "second Codex account, full path")

expect(WelcomeFlow.previewPathState(named: "signin-offpath") == (true, false)
        && WelcomeFlow.previewPathState(named: "success-offpath") == (true, false)
        && WelcomeFlow.previewPathState(named: "success") == (false, false)
        && WelcomeFlow.previewPathState(named: "NEEDS-CLAUDE-NOTFOUND") == (false, true)
        && WelcomeFlow.previewPathState(named: "signin") == (false, false)
        && WelcomeFlow.previewPathState(named: nil) == (false, false),
       "only the three path fixtures show path guidance")
expect(WelcomeFlow.previewScreen(named: "success-offpath") == .success,
       "success-offpath holds the success page (B-4829)")

// MARK: orderings a type check cannot see

func source(_ path: String) -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }
/// Both texts are present and `first` comes before `second`.
func precedes(_ first: String, _ second: String, in text: String) -> Bool {
    guard let a = text.range(of: first), let b = text.range(of: second) else { return false }
    return a.lowerBound < b.lowerBound
}
/// The body of the four-space-indented member that starts with `header`, up to its closing brace.
func memberBody(_ header: String, in text: String) -> String {
    text.components(separatedBy: header).dropFirst().first?.components(separatedBy: "\n    }").first ?? ""
}
let delegate = source("Tally/App/AppDelegate.swift")
expect(precedes("LaunchAtLoginDefault.hasLaunchedBefore()", "LaunchAtLoginDefault.recordLaunch()", in: delegate),
       "the launch reads whether this app ran before BEFORE it records this launch")
expect(!delegate.contains("applyIfNeeded") && !delegate.contains("setRegistered")
        && !delegate.contains("registerFromWelcome") && !delegate.contains("SMAppService"),
       "launch registers no login item (B-3747: the welcome window's box is the only way in)")

let store = source("Tally/Stores/AddAccountStore.swift")
if let resolve = store.range(of: "guard let executable = ProviderCLI.resolved("),
   let prepare = store.range(of: "prepareAddedAccountHome(providerID: providerID, share: share,") {
    expect(resolve.lowerBound < prepare.lowerBound,
           "an add looks for the CLI before it creates a config home")
} else { expect(false, "an add looks for the CLI before it creates a config home") }

let welcomeView = source("Tally/Views/WelcomeView.swift")
if let detail = welcomeView.range(of: ".foundIn(let"),
   let line = welcomeView.range(of: "L(\"Found in %@\")") {
    expect(welcomeView.components(separatedBy: "L(\"Found in %@\")").count == 2
            && detail.lowerBound < line.lowerBound
            && welcomeView.distance(from: detail.lowerBound, to: line.lowerBound) < 200,
           "'Found in' is drawn only from the .foundIn case")
} else { expect(false, "'Found in' is drawn only from the .foundIn case") }

let welcomeStore = source("Tally/Stores/WelcomeStore.swift")
if let again = welcomeStore.range(of: "func checkAgain("),
   let end = welcomeStore.range(of: "private static func signedInAccounts", range: again.upperBound..<welcomeStore.endIndex),
   let read = welcomeStore.range(of: "readLoginPATH()", range: again.upperBound..<end.lowerBound),
   let verdict = welcomeStore.range(of: "WelcomeFlow.verdict(", range: again.upperBound..<end.lowerBound) {
    expect(read.lowerBound < verdict.lowerBound, "Check again reads the login PATH BEFORE it decides")
} else { expect(false, "Check again reads the login PATH BEFORE it decides") }
if let again = welcomeStore.range(of: "func checkAgain("),
   let end = welcomeStore.range(of: "private static func signedInAccounts", range: again.upperBound..<welcomeStore.endIndex),
   let installed = welcomeStore.range(of: "if cliInstalled(providerID), case .needsCLI = flow.phase { flow.reset() }",
                                      range: again.upperBound..<end.lowerBound),
   let verdict = welcomeStore.range(of: "WelcomeFlow.verdict(", range: again.upperBound..<end.lowerBound) {
    expect(installed.lowerBound < verdict.lowerBound,
           "Check again lets go of a held install screen (reset) once the CLI is found, before it decides")
} else { expect(false, "Check again lets go of a held install screen (reset) once the CLI is found, before it decides") }
if let detect = welcomeStore.range(of: "private func detect("),
   let read = welcomeStore.range(of: "Self.readLoginPATH()", range: detect.upperBound..<welcomeStore.endIndex),
   let verdict = welcomeStore.range(of: "WelcomeFlow.verdict(", range: detect.upperBound..<welcomeStore.endIndex) {
    expect(read.lowerBound < verdict.lowerBound, "detection reads the login PATH BEFORE it decides")
} else { expect(false, "detection reads the login PATH BEFORE it decides") }
expect(welcomeStore.contains("loginPATH(waitIfCold: true)"), "the login PATH read waits for the shell (off the main thread)")

let settingsPane = source("Tally/Views/SettingsAccountsView.swift")
expect(settingsPane.contains("CLIPathAdvice.addAccountCommand(") && !settingsPane.contains("CLAUDE_CONFIG_DIR=~/"),
       "Settings builds its fallback command in one place")

// B-3745 capture fixtures: each is read only inside a Debug block that also asks for demo data, and
// Settings reaches the off-PATH answer through its one command builder and its one note closure.
func readOnlyInDebugDemo(_ text: String, _ flag: String) -> Bool {
    guard let at = text.range(of: "\"\(flag)\""),
          let debug = text.range(of: "#if DEBUG", options: .backwards,
                                 range: text.startIndex ..< at.lowerBound) else { return false }
    let between = debug.upperBound ..< at.lowerBound
    return text.range(of: "#endif", range: between) == nil
        && text.range(of: "DemoUsage.isActive", range: between) != nil
}
expect(readOnlyInDebugDemo(source("Tally/Core/CLIPathAdvice+System.swift"), "TallyDemoCLIOffPath")
        && readOnlyInDebugDemo(source("Tally/Stores/AddAccountStore.swift"), "TallyDemoAddAccountSheet"),
       "both capture fixtures are read only in a Debug build with demo data")
expect(settingsPane.components(separatedBy: "CLIPathAdvice.demoOffPath(").count == 3
        && settingsPane.contains("tallyInstalled: demo == nil &&"),
       "the off-PATH fixture reaches both the command and its note, with the tally CLI counted absent")
expect(settingsPane.contains("addingAccount = AddAccountStore.demoOpensSheet"),
       "the add-account sheet opens by itself only through the capture flag")

let controller = source("Tally/MenuBar/WelcomeWindowController.swift")
expect(controller.contains("BuildVariant.isDev || DemoUsage.isActive")
        && controller.components(separatedBy: "flagsHonoured").count >= 4,
       "both welcome flags are read only through the Dev-or-demo gate")

expect(!welcomeStore.contains("case .detecting, .signIn: break")
        && welcomeStore.contains("case .needsCLI(let p), .signIn(let p):\n            flow.reset()"),
       "the sign-in screen's secondary button switches provider like the install screen's")
expect(!welcomeView.contains("Text(verbatim: \"T\")")
        && welcomeView.contains("StatusItemController.fallbackSymbolName"),
       "the welcome menu bar hint draws the status item's own glyph, not a letter")
expect(welcomeView.contains("case .signIn(let p):\n                link("),
       "the sign-in screen carries the 'I use X instead' link")
let emptyState = source("Tally/Views/EmptyStateView.swift")
expect(emptyState.contains("Add a Claude or Codex account to get started.")
        && !emptyState.contains("supported CLI"),
       "the empty state asks for a Claude or Codex account in plain words")
let userFacing = ["Tally/Views", "Tally/Stores/AddAccountStore.swift", "Tally/Stores/WelcomeStore.swift",
                  "Tally/Core/WelcomeCopy.swift"]
var configHomeLiterals: [String] = []
for root in userFacing {
    var paths = [root]
    if let found = FileManager.default.enumerator(atPath: root)?.allObjects as? [String] {
        paths = found.filter { $0.hasSuffix(".swift") }.map { root + "/" + $0 }
    }
    for path in paths {
        for line in source(path).split(separator: "\n") where line.contains("L(\"") && line.contains("config home") {
            configHomeLiterals.append(path)
        }
    }
}
expect(configHomeLiterals.isEmpty, "no user-facing string says 'config home' (it is 'account folder')")

expect(WelcomeFlow.previewScreen(named: "signing-in-waiting") == .signingIn(providerID: "claude")
        && WelcomeFlow.previewBrowserWaiting(named: "signing-in-waiting")
        && WelcomeFlow.previewBrowserWaiting(named: "SIGNING-IN-WAITING")
        && !WelcomeFlow.previewBrowserWaiting(named: "signing-in")
        && !WelcomeFlow.previewBrowserWaiting(named: nil),
       "signing-in-waiting holds the sign-in page in its waiting state; signing-in stays ticked")
let welcomeStoreSource = source("Tally/Stores/WelcomeStore.swift")
expect(welcomeStoreSource.contains("preview != nil ? !previewBrowserWaiting : flow.browserOpened")
        && welcomeStoreSource.contains("previewBrowserWaiting = WelcomeFlow.previewBrowserWaiting(named: previewName)"),
       "the store reads the preview's waiting flag, set from the preview name on every begin")

// The sign-in page ticks "Browser opened" only on the CLI's own signal, never unconditionally (B-4392).
expect(welcomeView.contains("store.browserOpened ? .done : .active")
        && !welcomeView.contains("(.done, L(\"Browser opened\"))"),
       "the first sign-in step is drawn done only once the browser-up signal arrived")
expect(store.contains("onBrowserUp:") && store.contains("browserOpened = plan.progressMarkers.isEmpty"),
       "an add resets the signal per run, and wires the runner's browser-up callback to it")

// The sign-in page shows the green card and nothing yellow under it, and the two Cancel buttons
// answer Escape (B-3747).
let signInBlock = welcomeView.components(separatedBy: "let advice = store.pathAdvice(p)").dropFirst().first?
    .components(separatedBy: "case .signingIn:").first ?? ""
expect(!signInBlock.isEmpty && signInBlock.contains("checkmark.circle.fill") && !signInBlock.contains("pathCard("),
       "the sign-in page's body carries no path card under the green check")
expect(!welcomeView.contains("pathCard(") && !signInBlock.contains("is installed"),
       "no path card is left in the view, and the sign-in title is always 'is ready'")
let signingInFooter = welcomeView.components(separatedBy: "Browser didn't open? Open it again").dropFirst().first?
    .components(separatedBy: "case .success:").first ?? ""
let failedFooter = welcomeView.components(separatedBy: "case .failed:\n                Spacer()").dropFirst().first?
    .components(separatedBy: "prominent(L(\"Try Again\"))").first ?? ""
expect(signingInFooter.contains("plain(L(\"Cancel\"))") && signingInFooter.contains(".keyboardShortcut(.cancelAction)"),
       "the signing-in page's Cancel answers Escape")
expect(failedFooter.contains("plain(L(\"Cancel\"))") && failedFooter.contains(".keyboardShortcut(.cancelAction)"),
       "the failed page's Cancel answers Escape")

// Albert chose to keep (B-3747): closing the window does not cancel an in-flight sign-in, because
// people close it to approve in the browser. windowClosed() stops only the CLI watch.
let windowClosedBody = welcomeStore.components(separatedBy: "func windowClosed() {").dropFirst().first?
    .components(separatedBy: "\n    }").first ?? ""
expect(windowClosedBody.contains("flow.stopWatchingForCLI()") && !windowClosedBody.contains("cancelSignIn"),
       "closing the welcome window leaves an in-flight sign-in running (no cancelSignIn in windowClosed)")
expect(windowClosedBody.contains("flow.signInAfterInstall = false") && !windowClosedBody.contains("cancelInstall"),
       "closing the welcome window lets an install finish but drops the sign-in after it")

// MARK: "Open Tally when you log in" (B-3747, option A)

/// The text of one `case` branch of a switch, up to the next `case` at the same indent or a `}`.
func branch(_ header: String, in text: String, after marker: String) -> String {
    let tail = text.components(separatedBy: marker).dropFirst().first ?? ""
    return tail.components(separatedBy: header).dropFirst().first?
        .components(separatedBy: "\n        case ").first ?? ""
}
let primaryFound = branch("case .found, .success:", in: welcomeStore, after: "func primary() {")
let secondaryFound = branch("case .found, .success:", in: welcomeStore, after: "func secondary() {")
expect(precedes("commitLoginChoice()", "showUsage()", in: primaryFound),
       "Show My Usage registers (when ticked) before it closes the window")
expect(precedes("commitLoginChoice()", "addAnotherAccount()", in: secondaryFound),
       "Add Another Account registers (when ticked) before it opens Settings")
expect(!windowClosedBody.contains("commitLoginChoice") && !windowClosedBody.contains("LaunchAtLoginDefault"),
       "closing the welcome window registers nothing")
let showUsageBody = memberBody("func showUsage() {", in: welcomeStore)
expect(!showUsageBody.isEmpty && !showUsageBody.contains("LaunchAtLoginDefault")
        && !showUsageBody.contains("commitLoginChoice"),
       "showUsage() itself registers nothing: only the two finishing buttons do")
let commitBody = memberBody("private func commitLoginChoice() {", in: welcomeStore)
expect(commitBody.contains("guard preview == nil")
        && commitBody.contains("LaunchAtLoginDefault.registerFromWelcome(wanted: openAtLogin)"),
       "a held preview registers nothing; otherwise the box decides")
expect(primaryFound.contains("installAssistant && !BuildVariant.isUnshipped")
        && primaryFound.contains("setupAssistant()") && primaryFound.contains("showUsage()"),
       "the finishing choice installs only when selected in a shipped build")
let assistantAction = memberBody("func setupAssistant()", in: welcomeStore)
expect(assistantAction.contains("guard preview == nil, !BuildVariant.isUnshipped")
        && assistantAction.contains("DispatchQueue.main.async")
        && assistantAction.contains("showIntegrations(setupAssistant: true)"),
       "assistant setup opens the installation asynchronously and protects previews and unshipped builds")
expect(welcomeStore.contains("var installAssistant = true")
        && memberBody("func begin(", in: welcomeStore).contains("installAssistant = true"),
       "assistant setup starts selected each visit")
expect(welcomeStore.contains("var openAtLogin = true")
        && memberBody("func begin(", in: welcomeStore).contains("openAtLogin = true"),
       "the box starts ticked, and every visit to the window starts it ticked again")
let found2 = welcomeView.components(separatedBy: "case .found:\n            rowsCard").dropFirst().first?
    .components(separatedBy: "case .needsCLI").first ?? ""
let success2 = welcomeView.components(separatedBy: "case .success:\n            rowsCard").dropFirst().first?
    .components(separatedBy: "case .failed:").first ?? ""
expect(found2.contains("assistantRow") && success2.contains("assistantRow")
        && welcomeView.contains("Toggle(isOn: $store.installAssistant)"),
       "assistant choice is shown on both finishing screens")
expect(found2.contains("loginRow") && success2.contains("loginRow"),
       "the box is on the found page and on the success page")
expect(welcomeView.components(separatedBy: "loginRow").count - 1 == 3,
       "and on no other page (two uses plus the definition)")
expect(welcomeView.contains("Toggle(isOn: $store.openAtLogin)") && welcomeView.contains(".toggleStyle(.checkbox)")
        && welcomeView.contains("L(\"Open Tally when you log in\")")
        && welcomeView.contains("L(\"macOS will let you know once. You can turn this off in Settings.\")"),
       "the row is a checkbox bound to the store, with the designed words")

runInstallChecks()

print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
