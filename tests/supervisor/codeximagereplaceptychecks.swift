import Darwin
import Foundation

// #34: the gate that reopens a Codex window after Codex was upgraded under it, asked through a real
// CodexInputRelay (the watch is taken by its own `spawn`), a real judge and the real evidence read.
// Driven by tally-ptycheck `codex-selfupdate <exe> image-replacement` (rust/crates/ptycheck/src/codex_selfupdate.rs),
// which owns the cask layout under `prefix`, swaps the release behind `<prefix>/bin/codex` between steps and
// holds the expected answers; this side only asks `codexSelfUpdateLaunch` three times per step (a clock that
// moves two seconds per ask) and prints what came back. The stand-in codex is a copy of this binary.
//
// NAMED BLIND SPOT: the launcher's prediction of the account and the machine's restart slot are stubbed
// true; TERM and the exec after the gate are the supervisor loop's (text-locked in codexselfupdatechecks.swift).

func runCodexImageReplacementFixture(prefix: String) -> Never {
    func say(_ text: String) { FileHandle.standardOutput.write(Data((text + "\r\n").utf8)) }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tally-selfupdate-image-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    guard let terminal = CodexInputRelay() else { exit(10) }
    guard let child = terminal.spawn([prefix + "/bin/codex", "--codex-selfupdate-pty-reader", "default"],
                                     environment: ProcessInfo.processInfo.environment) else { terminal.close(); exit(11) }
    func stop(_ code: Int32) -> Never {
        kill(child, SIGKILL)
        var status: Int32 = 0
        _ = waitpid(child, &status, 0)
        terminal.close()
        try? FileManager.default.removeItem(at: dir)
        exit(code)
    }
    guard let generation = SessionMonitoring.generation(child), let watch = terminal.imageWatch else { stop(12) }
    let judge = CodexWindowJudge(childPid: child, childStart: generation, launchedAt: Date(), args: [])
    final class Heard { var text = "" }
    let heard = Heard()
    terminal.onOutput = { judge.feedOutput($0); heard.text += String(decoding: $0, as: UTF8.self) }
    let drawn = Date().addingTimeInterval(10)
    while Date() < drawn, !heard.text.contains("DRAWN") { _ = terminal.pump(timeout: 0.02) }
    guard heard.text.contains("DRAWN") else { stop(13) }

    let key = String(getpid()), epoch = Date()
    let account = Snapshot.Account(id: "codex:fixture", provider: "codex", label: "fixture", launchHome: dir.path,
        sessionRemaining: 80, weeklyRemaining: 80, modelRemaining: 80, sessionResetsAt: epoch.addingTimeInterval(3600),
        weeklyResetsAt: epoch.addingTimeInterval(3600), modelResetsAt: epoch.addingTimeInterval(3600),
        modelWindowName: nil, resetCreditsAvailable: nil, isStale: false, error: nil, refreshedAt: epoch)
    var state = CodexSelfUpdateState()
    state.image = watch
    var ticks = 0
    func ask() -> CodexSelfUpdateLaunch? {
        ticks += 1
        // A clock far enough on that the keyboard bar and the uptime floor are met; the idle stretch is 130 s.
        let now = epoch.addingTimeInterval(300 + 2 * Double(ticks))
        _ = terminal.pump(timeout: 0.02)
        let card = judge.observe(rolloutCaughtUp: false, permissionHookPending: false).card
        return codexSelfUpdateLaunch(&state, now: now, captured: nil, pid: key, launchedAt: epoch.addingTimeInterval(-300),
            account: account, args: ["-m", "x"], spendReserve: false, cwd: dir.path, installed: (nil, nil), binary: "/bin/ls",
            evidence: { codexSelfUpdateEvidence(pid: key, home: dir.path, now: now, launchedAt: epoch.addingTimeInterval(-300),
                idleSince: now.addingTimeInterval(-130), observer: nil, terminal: terminal, judge: judge, card: card,
                draftSuspected: false, inputQueued: false, fallbackDirectory: nil, dir: dir) },
            launchable: { _ in true }, finalCheck: { true }, slot: { _, _, _, _ in true }, routine: ticks.isMultiple(of: 2) ? .off : .shadow,
            allowTallyRestart: { false })
    }
    var step = 0
    while true {
        say("STEP \(step) READY")
        let waitUntil = Date().addingTimeInterval(20)
        while Date() < waitUntil, !FileManager.default.fileExists(atPath: "\(prefix)/go-\(step)"),
              !FileManager.default.fileExists(atPath: prefix + "/done") { _ = terminal.pump(timeout: 0.05) }
        if FileManager.default.fileExists(atPath: prefix + "/done") { break }
        guard FileManager.default.fileExists(atPath: "\(prefix)/go-\(step)") else { stop(30) }
        for index in 0..<3 {
            if let launch = ask() {
                say("ASK \(step) \(index) yes target=\(launch.target) image=\(launch.codexImage) argv=\(launch.argv.joined(separator: "|"))")
            } else {
                say("ASK \(step) \(index) no")
            }
        }
        step += 1
    }
    say("END")
    stop(0)
}
