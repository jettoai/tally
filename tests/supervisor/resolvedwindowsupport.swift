import Foundation

// A window the resolver can really choose (rust/crates/session-send/src/resolve.rs): a sidecar a
// supervisor published into a scratch state directory, and the roster row that lists it carrying the
// supervisor start and binding the resolver checks the sidecar against. Shared by the suites that
// exercise `--target` / `--project` so none of them hands the resolver a window with nothing behind it.

struct ResolverFixture {
    var row: SessionProjectCandidate
    var binding: SendAddressBinding
}

/// Publishes `supervisor`'s sidecar (supervisor start `S<pid>`, child start `S<child>`) into `dir` and
/// returns the roster row for it. `exact: false` rewrites the sidecar the way a build from before
/// pinned sends wrote it (no `exact` claim).
@discardableResult
func resolverFixture(dir: URL, supervisor: Int, child: Int, provider: String = "claude",
                     checkout: String = "/work/one", conversation: String? = "U1",
                     state: String = "idle", exact: Bool = true) -> ResolverFixture {
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    guard let binding = publishSendAddress(pid: String(supervisor), provider: provider, checkout: checkout,
                                           phase: state, childPid: child, conversationID: conversation,
                                           dir: dir, start: { "S\($0)" }) else {
        fatalError("the fixture window published no address")
    }
    // A sidecar as a build from before pinned sends wrote it: no `exact` key at all.
    if !exact { editSidecar(supervisor: supervisor, dir: dir, key: "exact", value: nil) }
    let row = SessionProjectCandidate(pid: child, directory: checkout, provider: provider, state: state,
                                      address: binding.address, supervisorPid: supervisor,
                                      supervisorStart: "S\(supervisor)", bindingId: binding.bindingID)
    return ResolverFixture(row: row, binding: binding)
}

/// Rewrites one key of `supervisor`'s sidecar, or removes it when `value` is nil: the window changing
/// under the same supervisor pid after the roster was read (A1: `t7/S1/B7` becomes `t8/S2/B8`).
func editSidecar(supervisor: Int, dir: URL, key: String, value: String?) {
    let file = dir.appendingPathComponent("\(supervisor)\(sendAddressSidecarSuffix)")
    guard let data = try? Data(contentsOf: file),
          var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
        fatalError("no sidecar to edit")
    }
    if let value { object[key] = value } else { object.removeValue(forKey: key) }
    try? JSONSerialization.data(withJSONObject: object).write(to: file)
}

/// The pin the resolver makes for the window `supervisorPid` published into `dir` (a fixture for the
/// suites that serve a pinned request): the same handle a send's pin comes from, nil for a window with
/// no sidecar of this start or none that claims pins.
func exactPin(supervisorPid: Int, dir: URL, now: Date = Date(), life: TimeInterval = sessionInputQueuedLife,
              start: (pid_t) -> String?) -> SessionInputPin? {
    guard let supervisor = pid_t(exactly: supervisorPid), let supervisorStart = start(supervisor),
          let published = readSendAddress(pid: String(supervisorPid), dir: dir, start: start) else { return nil }
    let row = SessionProjectCandidate(pid: nil, directory: nil, provider: nil, state: "idle",
                                      address: published.address, supervisorPid: supervisorPid,
                                      supervisorStart: supervisorStart, bindingId: published.bindingID)
    guard case .addressed(let spent, _) = resolveSessionTarget(
        SessionSendIntent(text: "", target: published.address), sessions: [row], dir: dir, now: now, life: life)
    else { return nil }
    return spent.pin
}

/// The addressed intent a `--target` or `--project` send resolves to against `fixture`, or the refusal.
func resolvedIntent(_ intent: SessionSendIntent, fixture: ResolverFixture, dir: URL)
    -> (intent: SessionSendIntent, target: SendTarget?)? {
    guard case .addressed(let spent, let target) = resolveSessionTarget(intent, sessions: [fixture.row], dir: dir)
    else { return nil }
    return (spent, target)
}

// MARK: - the spelling oracle

/// What a `--project` spelling and the roster turn into, as the suites that assert the spelling and
/// the refusal sentences read it: the same three production pieces `resolveSessionTarget` uses
/// (`projectDirectory`, `sessionProjectMatch`, `sessionProjectRefusal`), ending in the provider pid
/// the roster lists. No send path asks this any more (the window is chosen by the Rust resolver).
enum SessionProjectResolution: Equatable {
    case addressed(SessionSendIntent)
    case refused(String)
}

func resolveSessionProject(_ intent: SessionSendIntent, sessions: [SessionProjectCandidate],
                           cwd: String = FileManager.default.currentDirectoryPath)
    -> SessionProjectResolution {
    guard let project = intent.project else { return .addressed(intent) }
    switch projectDirectory(project, sessions: sessions, cwd: cwd) {
    case .refused(let refusal):
        return .refused(refusal.message)
    case .directory(let directory):
        let match = sessionProjectMatch(sessions, directory: directory, provider: intent.provider)
        guard case .one(let pid) = match else {
            return .refused(sessionProjectRefusal(match, directory: directory, provider: intent.provider)
                ?? "could not tell which session \(directory) names; nothing was queued")
        }
        return .addressed(SessionSendIntent(text: intent.text, session: pid, noQueue: intent.noQueue,
                                            composerOnly: intent.composerOnly, json: intent.json))
    }
}
