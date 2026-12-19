import Foundation

// The install sections of the welcome suite (main.swift): the Terminal install script, the in-app
// install and the window sizing locks. Split out when that file went past the 500-line limit; they
// share main.swift's globals (`expect`, `source`, `precedes`, the app sources read as text), and
// main.swift calls this where the sections used to sit, so the output order is unchanged.
func runInstallChecks() {
// MARK: install in Terminal (B-3747)

/// Runs a script file with /bin/bash and returns its stdout.
func runScript(_ file: URL) -> (out: String, rc: Int32) {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/bash")
    task.arguments = [file.path]
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = pipe
    try? task.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    return (String(decoding: data, as: UTF8.self), task.terminationStatus)
}

let scriptDir = FileManager.default.temporaryDirectory.appendingPathComponent("tally-welcome-test-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: scriptDir, withIntermediateDirectories: true)
let words = TerminalInstallScript.Words(intro: "Installing:", done: "DONE-LINE", failed: "FAILED-LINE", pathNote: "PATH-NOTE")
func scriptFile(_ command: String, _ w: TerminalInstallScript.Words = words, name: String = "s.sh") -> URL {
    let url = scriptDir.appendingPathComponent(name)
    let text = TerminalInstallScript.text(command: command, receipt: scriptDir.appendingPathComponent("r").path, words: w)
    try? text.write(to: url, atomically: true, encoding: .utf8)
    return url
}

let okRun = runScript(scriptFile("true", name: "ok.sh"))
expect(okRun.out.contains("DONE-LINE") && okRun.out.contains("PATH-NOTE") && !okRun.out.contains("FAILED-LINE"),
       "a script whose command succeeds prints the done line and the PATH note")
let failRun = runScript(scriptFile("false | true", name: "fail.sh"))
expect(failRun.out.contains("FAILED-LINE") && !failRun.out.contains("DONE-LINE"),
       "a failed download is a failed install, not an empty success (pipefail)")
let receiptRun = runScript(scriptFile("test -e '\(scriptDir.path)/r'", name: "receipt.sh"))
expect(receiptRun.out.contains("DONE-LINE"), "the script touches its receipt before the install command runs")
expect(!FileManager.default.fileExists(atPath: scriptDir.appendingPathComponent("ok.sh").path),
       "the script deletes itself")
var odd = words
odd.intro = "Terminal'i açar"
let oddFile = scriptFile("true", odd, name: "odd.sh")
let syntax = Process()
syntax.executableURL = URL(fileURLWithPath: "/bin/bash")
syntax.arguments = ["-n", oddFile.path]
try? syntax.run()
syntax.waitUntilExit()
expect(syntax.terminationStatus == 0 && runScript(oddFile).out.contains("Terminal'i açar"),
       "a translation with an apostrophe keeps the script valid")
expect(TerminalInstallScript.text(command: WelcomeFlow.installCommand(providerID: "claude"), receipt: "/r", words: words)
        .contains("\nif curl -fsSL https://claude.ai/install.sh | bash; then\n"),
       "the vendor command appears verbatim as the line that runs")
expect(WelcomeCopy.terminalScriptWords("codex").pathNote == nil && WelcomeCopy.terminalScriptWords("claude").pathNote != nil,
       "a Codex script carries no PATH note")
if let written = try? TerminalInstallScript.write(command: "true", words: words, in: scriptDir) {
    let mode = (try? FileManager.default.attributesOfItem(atPath: written.script.path))?[.posixPermissions] as? Int
    expect(mode == 0o755 && getxattr(written.script.path, "com.apple.quarantine", nil, 0, 0, 0) == -1,
           "the written script is executable and carries no quarantine mark")
    expect(!TerminalInstallScript.hasStarted(written.receipt), "a receipt does not exist before the script runs")
} else {
    expect(false, "the written script is executable and carries no quarantine mark")
}
try? FileManager.default.removeItem(at: scriptDir)

expect(WelcomeCopy.terminalFirstStep(.opening) == "Opening Terminal…"
        && WelcomeCopy.terminalFirstStep(.running) == "Terminal opened and started the install"
        && WelcomeCopy.terminalFirstStep(.copied) == "Install command copied"
        && WelcomeCopy.terminalSecondStep(.copied) == "Paste it in Terminal and press Return"
        && WelcomeCopy.terminalSecondStep(.opening) == "Installing in Terminal"
        && WelcomeCopy.terminalSecondStep(.running) == "Installing in Terminal",
       "the waiting page's first step ticks only once the script is running")
expect(WelcomeFlow.previewTerminalStart(named: "WAITING-OPENING") == .opening
        && WelcomeFlow.previewTerminalStart(named: "waiting-copied") == .copied
        && WelcomeFlow.previewTerminalStart(named: "waiting") == .running
        && WelcomeFlow.previewTerminalStart(named: nil) == .running,
       "the Terminal fixtures map from their preview names")

let installBody = store.components(separatedBy: "func installInTerminal()").dropFirst().first?
    .components(separatedBy: "\n    func ").first ?? ""
expect(store.contains("withApplicationAt: terminal") && !installBody.isEmpty
        && !installBody.contains("osascript") && !installBody.contains("do script"),
       "Install in Terminal opens the script with Terminal, not by driving it")
expect(welcomeView.contains("start == .opening ? .active : .done") && !welcomeView.contains("(.done, L(\"Install command copied\"))"),
       "the waiting step is ticked from the store's Terminal state, never unconditionally")
expect(!welcomeStore.contains("copyInstallCommandAndWait") && !source("Tally/Views/SettingsAddAccountView.swift").contains("copyInstallCommandAndWait"),
       "no surface still calls the copy-and-open install")

// MARK: install in the app (B-3747 C)

let installSource = source("Tally/Core/ClaudeInstall.swift")
let failureBody = installSource.components(separatedBy: "static func failure(").dropFirst().first?
    .components(separatedBy: "\n    }").first ?? ""
expect(failureBody.contains("exitCode == 0 && cliFound"),
       "success is the exit code and a findable CLI, never the script's words")
let runnerSource = source("Tally/Core/ClaudeInstallRunner.swift")
expect(runnerSource.contains("\"-o\", \"pipefail\", \"-c\"") && runnerSource.contains("POSIX_SPAWN_SETPGROUP")
        && runnerSource.contains("kill(-pid"),
       "the install runs the vendor line under pipefail in its own process group")
if let guardAt = store.range(of: "guard signInAfterInstall else { return }"),
   let beginAt = store.range(of: "beginEntry(providerID: providerID)", range: guardAt.upperBound ..< store.endIndex) {
    expect(guardAt.lowerBound < beginAt.lowerBound, "an install hands to the login only while its window is open")
} else {
    expect(false, "an install hands to the login only while its window is open")
}
expect(ClaudeInstall.supports("claude") && !ClaudeInstall.supports("codex"),
       "the in-app install is Claude only; Codex keeps Install in Terminal")
expect(WelcomeFlow.installCommand(providerID: "claude") == "curl -fsSL https://claude.ai/install.sh | bash"
        && WelcomeCopy.officialScript.contains("the same line their docs give")
        && WelcomeCopy.officialScript.contains("never asks for your password")
        && !WelcomeCopy.officialScript.contains("home folder"),
       "the ready page claims only what was checked: the vendor's own line, no password, no unverified scope")
expect(welcomeView.contains("store.openInstallGuide()") && welcomeStoreSource.contains("https://code.claude.com/docs/en/setup")
        && !welcomeStoreSource.contains("claude.ai/install.sh"),
       "the guide link opens the docs page, never the script URL a browser would download")
expect(WelcomeCopy.installFailureBody(.stalled).contains("90 seconds")
        && WelcomeCopy.installFailureBody(.tooLong).contains("10 minutes")
        && WelcomeCopy.installFailureBody(.unreachable).hasSuffix("Trying again is safe.")
        && !WelcomeCopy.installFailureBody(.other).contains("Nothing was installed"),
       "failure pages say why in plain words and only that trying again is safe")
expect(WelcomeCopy.installProgress(.downloading(bytes: 52_000_000)).contains("52 MB")
        && WelcomeCopy.installProgress(.downloading(bytes: nil)).hasPrefix("Downloading.")
        && WelcomeCopy.installTitle("claude") == "Set up Claude Code",
       "the progress line shows the download size when it is readable")
let settingsInstall = source("Tally/Views/SettingsAddAccountView.swift")
expect(welcomeStoreSource.contains("flow.installAndSignIn()") && settingsInstall.contains("flow.installAndSignIn()")
        && welcomeStoreSource.contains("case .installing: flow.cancelInstall()"),
       "both surfaces start the in-app install, and Cancel on the installing page ends it")

// The store needs AppKit, so it is not compiled here: lock the order as source text.
// First run shows .needsCLI from the base screen while the flow is idle; flow.installInTerminal()
// guards on .needsCLI, so "Install in Terminal instead" did nothing until showNeedsCLI ran first (B-3747).
if let fn = welcomeStoreSource.range(of: "func installInTerminal() {"),
   let show = welcomeStoreSource.range(of: "flow.showNeedsCLI(providerID: p)", range: fn.upperBound..<welcomeStoreSource.endIndex),
   let open = welcomeStoreSource.range(of: "flow.installInTerminal()", range: fn.upperBound..<welcomeStoreSource.endIndex) {
    let body = welcomeStoreSource[fn.upperBound..<open.lowerBound]
    // Entry 1: flow idle, page .needsCLI: showNeedsCLI runs first, taking the page's providerID.
    expect(show.lowerBound < open.lowerBound && body.contains("if case .needsCLI(let p) = screen"),
           "Install in Terminal moves an idle flow to .needsCLI BEFORE it opens Terminal")
    // Entries 2 and 3 (Open Terminal Again, after a failed install): flow already at .needsCLI, so no showNeedsCLI.
    expect(body.contains("if case .needsCLI = flow.phase {} else { flow.showNeedsCLI(providerID: p) }"),
           "Install in Terminal never re-runs showNeedsCLI on a flow already at .needsCLI (it would end the wait)")
    // Those two pages come from a flow at .needsCLI: waiting -> .waiting, failed report -> .installFailed.
    expect(welcomeStoreSource.contains("flow.installReport != nil ? .installFailed(providerID: p) : .needsCLI(providerID: p)")
            && welcomeStoreSource.contains("flow.cliWaitStalled ? .waitingStalled(providerID: p) : .waiting(providerID: p)"),
           "the waiting and failed pages are derived from phase .needsCLI, so the guard above covers them")
} else { expect(false, "Install in Terminal moves an idle flow to .needsCLI BEFORE it opens Terminal") }

// B-4829: every welcome screen's height is the content's height, and a Terminal that cannot find claude
// gets a pasteable line on the pages that say "all set".
let sizerSource = source("Tally/MenuBar/SurfaceSizer.swift")
expect(controller.contains("SurfaceSizer(window: window, host: .window, autosaveName: nil)")
        && sizerSource.contains("autosaveName: String?") && sizerSource.contains("if let autosaveName {"),
       "the welcome window is sized by the SurfaceSizer, with no remembered frame")
expect(!controller.contains("NSHostingController") && !controller.contains("contentViewController")
        && !controller.contains(".setFrame(") && !controller.contains("sizingOptions")
        && !controller.contains("apply(height:") && !controller.contains("setContentSize"),
       "the welcome controller keeps no second size authority (no hosting controller, no frame write)")
expect(welcomeView.contains("let onContentSize: (CGSize) -> Void") && !welcomeView.contains("onHeight")
        && welcomeView.contains(".padding(.top, 44)")
        && welcomeView.contains("onChange(of: proxy.size, initial: true)") && !welcomeView.contains("PreferenceKey"),
       "the welcome view reports its size to the sizer and clears the title bar itself")
let successBlock = welcomeView.components(separatedBy: "case .success:\n            rowsCard").dropFirst().first?
    .components(separatedBy: "case .failed:").first ?? ""
expect(successBlock.contains("PathFixBlock(advice: advice, copy: store.copyText")
        && precedes("PathFixBlock(", "loginRow", in: successBlock),
       "the success page shows the path block above the login-item box (B-4829)")
let addAccountSheet = source("Tally/Views/SettingsAddAccountView.swift")
let addedBlock = addAccountSheet.components(separatedBy: "private func finished(").dropFirst().first?
    .components(separatedBy: "private func unfinished(").first ?? ""
expect(addedBlock.contains("CLIPathAdvice.advice(flow.runProviderID)") && addedBlock.contains("PathFixBlock("),
       "Settings' 'Account added' state shows the path block for the provider that was added")
expect(!welcomeView.contains("pathCard(") && !welcomeStore.contains("struct PathAdvice")
        && source("Tally/Core/CLIPathAdvice.swift").contains("struct PathAdvice"),
       "PathAdvice lives in the Foundation-only core; the sign-in page keeps no path card")
}
