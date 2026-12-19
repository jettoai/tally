import Foundation

func checkWaitReminders() throws {
    do {
        var queue = EdgeWaitQueue()
        let a = EdgeWaitQueue.Seat(id: "1", pid: 11, directory: "/repo", provider: "claude", title: "repo")
        let b = EdgeWaitQueue.Seat(id: "2", pid: 12, directory: "/repo", provider: "codex", title: "repo")
        let question = FfiNotifyAction.post(id: "q", kind: "question", project: "repo", directory: "/repo", childPid: 11)
        let prompt = FfiNotifyAction.post(id: "p", kind: "permission", project: "repo", directory: "/repo", childPid: 12)
        queue.accept([.post(id: "other", kind: "idle", project: nil, directory: nil, childPid: 11),
                      .post(id: "wrong", kind: "question", project: nil, directory: "/other", childPid: 11),
                      .post(id: "no-pid", kind: "permission", project: nil, directory: "/repo", childPid: nil)], now: 1)
        check("idle, missing child and mismatched directories never trigger a preview",
              !queue.reconcile(waiting: [a, b], now: 1, available: true) && queue.banner == nil)
        queue.accept([question], now: 2)
        check("a second agent in the same project cannot receive the shortcut",
              !queue.reconcile(waiting: [b], now: 2, available: true))
        check("a delayed roster match opens the right question",
              queue.reconcile(waiting: [a, b], now: 3, available: true) &&
              queue.banner == .init(seats: [a], requests: ["q"], permission: false))
        queue.accept([question], now: 4)
        check("a repeated post does not extend the preview", !queue.reconcile(waiting: [a], now: 4, available: true))
        queue.accept([prompt], now: 5)
        check("overlapping providers share one banner",
              queue.reconcile(waiting: [a, b], now: 5, available: true) && queue.banner?.seats == [a, b])
        queue.accept([.withdraw(id: "q")], now: 6)
        check("resolution updates a group without restarting the timer",
              !queue.reconcile(waiting: [a, b], now: 6, available: true) &&
              queue.banner == .init(seats: [b], requests: ["p"], permission: true))
        check("a vanished child removes the shortcut", !queue.reconcile(waiting: [a], now: 7, available: true) && queue.banner == nil)
        check("dismissed waits stay quiet", !queue.reconcile(waiting: [a, b], now: 8, available: true) && queue.banner == nil)
        queue.accept([question], now: 9)
        check("an open detail is not displaced or interrupted later",
              !queue.reconcile(waiting: [a], now: 9, available: false) && !queue.reconcile(waiting: [a], now: 10, available: true))
        queue.accept([.withdraw(id: "q"), .withdraw(id: "p"), prompt], now: 11)
        check("a stale unmatched event cannot pop up much later",
              !queue.reconcile(waiting: [b], now: 24, available: true) && queue.banner == nil)
    }

    do {
        typealias Preferences = WaitReminderPreferences
        let suite = "tally.tests.wait." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        Preferences.migrate(in: defaults)
        check("both wait channels default on", Preferences.enabled(Preferences.systemKey, in: defaults) &&
              Preferences.enabled(Preferences.previewKey, in: defaults))
        for system in [false, true] {
            for preview in [true, false] {
                defaults.set(system, forKey: Preferences.systemKey)
                Preferences.migrate(in: defaults)
                if !system && preview {
                    check("turning off system alerts alone leaves previews on after launch",
                          Preferences.enabled(Preferences.previewKey, in: defaults))
                }
                defaults.set(preview, forKey: Preferences.previewKey)
                Preferences.migrate(in: defaults)
                check("independent reminder choices survive launch: system \(system), preview \(preview)",
                      Preferences.enabled(Preferences.systemKey, in: defaults) == system &&
                      Preferences.enabled(Preferences.previewKey, in: defaults) == preview)
            }
        }
        defaults.removeObject(forKey: Preferences.previewKey)
        defaults.set(false, forKey: Preferences.systemKey)
        Preferences.migrate(in: defaults)
        check("legacy explicit silence is preserved", !Preferences.enabled(Preferences.previewKey, in: defaults))
    }
    try checkWaitDelivery()
}

private func checkWaitDelivery() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    let now: Int64 = 1_735_689_600_000
    let preview = SessionWaitNotifier(nowMs: now)
    let system = SessionWaitNotifier(nowMs: now)
    let opening = #"{"at":"2025-01-01T00:00:00Z","kind":"wait.opened","provider":"codex","session":{"key":"a","directory":"/repo","childPid":11},"request":{"kind":"question","confidence":"confirmed","id":"ask","since":"2025-01-01T00:00:00Z"}}"# + "\n"
    try opening.write(to: path, atomically: true, encoding: .utf8)
    let early = preview.poll(spoolPath: path.path, nowMs: now, holdMs: 0)
    var queue = EdgeWaitQueue()
    queue.accept(early, now: 0)
    let seat = EdgeWaitQueue.Seat(id: "1", pid: 11, directory: "/repo", provider: "codex", title: "repo")
    check("confirmed Rust events open a preview without a system notification",
          queue.reconcile(waiting: [seat], now: 0, available: true) && queue.banner?.requests == ["ask"] &&
          system.poll(spoolPath: path.path, nowMs: now + 29_999, holdMs: notifyDefaultHoldMs()).isEmpty)
    check("only the system delivery cursor posts at 30 seconds",
          !early.isEmpty &&
          system.poll(spoolPath: path.path, nowMs: now + 30_000, holdMs: notifyDefaultHoldMs()) == early &&
          preview.poll(spoolPath: path.path, nowMs: now + 30_000, holdMs: 0).isEmpty)
    let resolved = opening.replacingOccurrences(of: "wait.opened", with: "wait.resolved")
    let file = try FileHandle(forWritingTo: path)
    try file.seekToEnd()
    try file.write(contentsOf: Data(resolved.utf8))
    try file.close()
    queue.accept(preview.poll(spoolPath: path.path, nowMs: now + 31_000, holdMs: 0), now: 31)
    check("a resolution withdraws both even before the roster catches up",
          !queue.reconcile(waiting: [seat], now: 31, available: true) && queue.banner == nil &&
          system.poll(spoolPath: path.path, nowMs: now + 31_000, holdMs: notifyDefaultHoldMs()) == [.withdraw(id: "ask")])
}
