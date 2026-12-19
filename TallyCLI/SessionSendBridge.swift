import Foundation

// THE SWIFT SIDE OF THE SHARED SEND RESOLUTION: reading the roster, calling the Rust crate
// (rust/crates/session-send) and acting on its answer. Every decision lives there: which window an
// address or a checkout names, whether two matches are ambiguous, what each refusal is called, which
// exit code it ends with, and the bytes of the `--json` result. This file only moves facts across.
// The address itself (what it is, who publishes it) is SendAddressPublish.swift.

// MARK: - The roster, as the Rust resolver reads it

extension SessionProjectCandidate {
    var ffi: FfiSendCandidate {
        FfiSendCandidate(address: address, pid: pid.flatMap { UInt32(exactly: $0) },
                         supervisorPid: supervisorPid.flatMap { UInt32(exactly: $0) },
                         directory: directory, provider: provider, state: state,
                         supervisorStart: supervisorStart, bindingId: bindingId)
    }
}

// MARK: - A refusal, and a resolution

/// A send that ended before anything was typed, queued or written, and the reason in the words the
/// Rust crate names it by.
struct SendRefusal: Equatable {
    var kind: FfiSendError
    var message: String
    /// The windows the refusal is about: every one of them when the target was ambiguous.
    var candidates: [SessionProjectCandidate] = []

    /// 8 for an ambiguous target, so a caller can tell "pick one of these" from "nobody there" (3).
    var exitCode: Int32 { Int32(sendErrorExitCode(kind: kind)) }

    /// A refusal the Rust crate worded (`FfiSendRefusal`), with the windows it is about.
    init(_ said: FfiSendRefusal, candidates: [SessionProjectCandidate] = []) {
        self.init(kind: said.kind, message: said.message, candidates: candidates)
    }

    init(kind: FfiSendError, message: String, candidates: [SessionProjectCandidate] = []) {
        self.kind = kind
        self.message = message
        self.candidates = candidates
    }
}

/// The window a send is addressed to, as the `--json` result reports it.
typealias SendTarget = FfiSendTarget

enum SessionTargetResolution: Equatable {
    /// `--target` and `--project` are spent: the intent now names the window by its supervisor pid and
    /// carries the handle (`window`) and the pin made from it.
    case addressed(SessionSendIntent, SendTarget?)
    case refused(SendRefusal)
}

/// The window a send is addressed to, chosen once by `sendResolveNamedTarget` / `sendResolveDirectory`
/// (rust/crates/session-send/src/resolve.rs). Everything about the window that a later step needs (the
/// supervisor to queue to and wait on, the pin, the conversation a native frame names, the target the
/// result reports) is read off this one handle; nothing finds the window again by pid.
struct ResolvedSendWindow: Equatable {
    let handle: FfiResolvedWindow

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.handle === rhs.handle }
}

/// A resolution as the Rust crate answered it: the chosen window, or the refusal it worded with the rows it is about.
private func resolution(_ answer: FfiResolveAnswer, sessions: [SessionProjectCandidate],
                        chosen: (FfiResolvedWindow) -> SessionTargetResolution) -> SessionTargetResolution {
    switch answer {
    case .window(let window): return chosen(window)
    case .refused(let said, let listed): return .refused(SendRefusal(said, candidates: listed.map { sessions[Int($0)] }))
    }
}

/// The intent with `--target` and `--project` spent into the window they chose: the supervisor key a
/// send queues to and a wait holds its slot on, the pin made from the same binding the roster listed,
/// and the target the `--json` result reports, all from the one handle. `pinned` false is a look
/// (attach, read), which needs no pin.
private func addressed(_ intent: SessionSendIntent, window: FfiResolvedWindow, pinned: Bool,
                       now: Date, life: TimeInterval) -> SessionTargetResolution {
    var spent = intent
    spent.target = nil
    spent.project = nil
    spent.provider = nil
    spent.session = String(window.supervisorPid())
    spent.window = ResolvedSendWindow(handle: window)
    if pinned {
        spent.pin = window.pin(nowMs: Int64(now.timeIntervalSince1970 * 1000), lifeMs: Int64(life * 1000))
            .map(SessionInputPin.init)
    }
    return .addressed(spent, window.target())
}

enum ProjectDirectory {
    case directory(String)
    case refused(SendRefusal)
}

/// What `--project` spells as a checkout: a path (tilde, cwd, realpath: the process facts kept here) or a
/// bare name the Rust crate matches against the roster's directories. Which of the two it is, which
/// directory a name means and why it means none are the crate's (`sendProjectKind`, `sendProjectDirectory`).
func projectDirectory(_ project: String, sessions: [SessionProjectCandidate], cwd: String,
                      surface: FfiSendSurface = .type) -> ProjectDirectory {
    switch sendProjectKind(typed: project) {
    case .path:
        guard let resolved = sessionProjectDirectory(project, cwd: cwd) else {
            return .refused(SendRefusal(sendProjectNeedsDirectory(surface: surface)))
        }
        return .directory(resolved)
    case .name:
        switch sendProjectDirectory(candidates: sessions.map(\.ffi), name: project, surface: surface) {
        case .directory(let path): return .directory(path)
        case .refused(let said, let indices):
            return .refused(SendRefusal(said, candidates: indices.map { sessions[Int($0)] }))
        }
    }
}

/// Turn `--target` or `--project` into the one window it names, or say why it cannot be.
///
/// THE ONE RESOLUTION EVERY SEND VERB SHARES. The decision is the Rust crate's (`sendResolveNamedTarget`,
/// `sendResolveDirectory`): which window, whether two matches are ambiguous, whether the sidecar still
/// says what the roster did. What stays here is turning the caller's spelling into the question it
/// asks (a path or a bare name into a checkout) and the answer into the sentence it is refused with.
/// `requiredProvider` is the kind of window the verb named (`tally message claude`), which an
/// address is checked against.
func resolveSessionTarget(_ intent: SessionSendIntent, sessions: [SessionProjectCandidate],
                          requiredProvider: String? = nil,
                          cwd: String = FileManager.default.currentDirectoryPath,
                          dir: URL = supervisorStateDir, pinned: Bool = true, now: Date = Date(),
                          life: TimeInterval = sessionInputQueuedLife,
                          acting: String? = nil, surface: FfiSendSurface = .type) -> SessionTargetResolution {
    let candidates = sessions.map(\.ffi)
    if let target = intent.target {
        let answer = sendResolveNamedTarget(candidates: candidates, text: target,
                                            provider: requiredProvider ?? intent.provider, observe: !pinned,
                                            stateDir: dir.path, surface: surface, acting: acting)
        return resolution(answer, sessions: sessions) { addressed(intent, window: $0, pinned: pinned, now: now, life: life) }
    }
    guard let project = intent.project else { return .addressed(intent, nil) }
    let directory: String
    switch projectDirectory(project, sessions: sessions, cwd: cwd, surface: surface) {
    case .directory(let found): directory = found
    case .refused(let why): return .refused(why)
    }
    let answer = sendResolveDirectory(candidates: candidates, directory: directory, provider: intent.provider,
                                      stateDir: dir.path, surface: surface, acting: acting)
    return resolution(answer, sessions: sessions) { addressed(intent, window: $0, pinned: true, now: now, life: life) }
}

/// How `session model` and `session clear` end a window refusal: 3 as they always have, except the two
/// answers the resolver adds (a window replaced since it was listed, 4; one that cannot check a pin, 7).
func namedWindowRefusalExit(_ refusal: SendRefusal, trace: SessionLineTrace? = nil) -> Int32 {
    refuseLine(trace, refusal.kind, refusal.message, exitCode: sendNamedWindowRefusalExit(kind: refusal.kind))
}

/// `--session <pid>`, or the session this process descends from, chosen the way `--target` is.
///
/// THE PID BECOMES A SUPERVISOR HERE, by the rules only this side can read off the process table
/// (`addressedSessionKey`: a numeric pid with or without leading zeros, a Codex supervisor that is
/// monitoring only, the trusted ancestor, a sleeping window); WHICH WINDOW that supervisor owns, and
/// whether it is still the window the roster listed, is the Rust resolver's (`sendResolveSession`).
/// What it hands back is the handle the send, its wait slot, its pin and its report all read. A
/// supervisor that cannot be checked (no sidecar, no pin claim) is `unsupported_transport`, never sent
/// to by its bare pid. Anything `addressedSessionKey` itself refuses is left for the send to refuse
/// in the same words: nothing has been written by then.
func resolveSessionWindow(_ intent: SessionSendIntent, marker: SessionMarkerTrust,
                          sessions: @autoclosure () -> [SessionProjectCandidate],
                          requiredProvider: String? = nil, dir: URL = supervisorStateDir,
                          now: Date = Date(), life: TimeInterval = sessionInputQueuedLife,
                          acting: String? = nil, surface: FfiSendSurface = .type) -> SessionTargetResolution {
    guard intent.window == nil, intent.target == nil, intent.project == nil,
          case .session(let key) = addressedSessionKey(intent, marker: marker, stateDir: dir),
          let supervisor = UInt32(key) else { return .addressed(intent, nil) }
    let rows = sessions()
    let answer = sendResolveSession(candidates: rows.map(\.ffi), supervisorPid: supervisor,
                                    provider: requiredProvider, stateDir: dir.path, surface: surface,
                                    acting: acting)
    return resolution(answer, sessions: rows) { addressed(intent, window: $0, pinned: true, now: now, life: life) }
}

// MARK: - `--json`

/// `tally type` / `tally send` under `--json`: the same queued line, reported as the document. `queue` is the
/// seam a suite replaces; nil queues the line for real.
func typedSendDocument(_ intent: SessionSendIntent, target: SendTarget?, requiredProvider: String?,
                       queue: ((SessionLineTrace) -> Int32)? = nil) -> (rc: Int32, document: String) {
    let trace = SessionLineTrace()
    return sendDocument(
        transport: "type", target: target, requestId: intent.pin?.requestId, trace: trace,
        provider: { trace.sessionKey.map { sessionProviderName(sessionKey: $0) } ?? requiredProvider ?? "claude" },
        // Codex confirms `submitted` only after its own native prompt was read back; Claude's is a
        // typed Return, which the document reports as unconfirmed whatever it says here.
        nativePromptSeen: { sendNativePromptSeen(outcome: trace.answered?.outcome) },
        run: { queue?(trace) ?? queueSessionLine(intent, requestIntent: nil, requiredProvider: requiredProvider, trace: trace) })
}

func runTypedSendAsJson(_ intent: SessionSendIntent, target: SendTarget?, requiredProvider: String?,
                        queue: ((SessionLineTrace) -> Int32)? = nil) -> Int32 {
    let sent = typedSendDocument(intent, target: target, requiredProvider: requiredProvider, queue: queue)
    print(sent.document)
    return sent.rc
}

/// The `--json` document of a send that was refused before anything left.
func printSendRefusal(_ refusal: SendRefusal, transport: String, target: SendTarget? = nil, requestId: String? = nil) {
    print(sendRefusedJson(kind: refusal.kind, message: refusal.message, transportKind: transport,
                          candidates: refusal.candidates.map(\.ffi), targetRow: target, requestId: requestId))
}

/// What a refusal reports, once: JSON on stdout under `--json`, the sentence on stderr otherwise.
/// Returns the exit code the command ends with.
func reportSendRefusal(_ refusal: SendRefusal, json: Bool, transport: String, requestId: String? = nil) -> Int32 {
    if json { printSendRefusal(refusal, transport: transport, requestId: requestId) } else { warn(refusal.message) }
    return refusal.exitCode
}

/// Run a send that was already addressed and give back the `--json` document of how it ended. Nothing
/// the run printed is read: every exit recorded its ending in `trace`, and RUST decides the state,
/// `written`, `error.kind` and receipt from it (`LineEnd::document`). An exit that recorded nothing is
/// `unrecorded`, which reads `unknown`: only an ending that confirms nothing was published reads `nothing`.
/// Stdout carries the document alone, so the sentences that would go to it are dropped; stderr is untouched.
func sendDocument(transport: String, target: SendTarget?, requestId: String? = nil, trace: SessionLineTrace,
                  provider: () -> String, nativePromptSeen: () -> Bool,
                  run: () -> Int32) -> (rc: Int32, document: String) {
    trace.stdout = .drop
    let rc = run()
    return (rc, sendLineEndJson(end: trace.end ?? .unrecorded(exitCode: rc), targetRow: target, transportKind: transport,
                                provider: provider(), nativePromptSeen: nativePromptSeen(), requestId: requestId))
}
