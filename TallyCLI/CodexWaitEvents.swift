import Foundation

// THE CODEX HALF OF THE WAIT-EVENT ADAPTER (plan §4.2): turns `CodexSessionObserver.pendingPermission`
// into the same `SessionWaitEvent` stream the Claude side publishes, through the shared
// `openWaitRequest` / `reconcileWaitRequests` pair (SessionWaitLogic.swift), so the two providers
// cannot drift in what an open or a resolved request looks like on the wire.
//
// IN-MEMORY ONLY. There is no `<pid>.waitopen` seed on this side (plan §9 blind spot 11): a
// supervisor killed while a permission is standing does not replay a `session-ended` after it comes
// back, and cannot replay a stale one either, because `session.key` folds in `supervisorStartedAt`
// and a restarted supervisor never computes the old key.
//
// Pure apart from the observer it reads: the supervisor appends whatever this returns
// (`appendSessionWaitEvent`), so a test can drive it with a fixture observer and never touch
// `~/.tally/events`.

/// The one sentence a Codex permission event carries. Neutral by rule (plan §14 revision 5): the
/// hook proves a `PermissionRequest` fired, never that a person is looking at it, so the summary
/// names the signal and nothing more.
let codexPermissionSummary = "Codex PermissionRequest hook fired"
/// Same rule for a structured question: the rollout proves the call is open, nothing more.
let codexQuestionSummary = "Codex request_user_input call is open"
/// Same rule for a launch stuck before its prompt: the screen's own title follows, nothing more.
let codexStartupSummaryPrefix = "Codex has not reached its prompt: "

struct CodexWaitTracker: Codable {
    private(set) var identity: SessionWaitIdentity
    /// What the last tick published as standing, or nil. The `previous` side of every reconcile.
    private(set) var open: SessionWaitRequest?
    /// The Codex turn `open` belongs to, kept beside it so a clearing outcome the observer reports
    /// can be matched to THIS request rather than to whichever permission cleared last.
    private var openTurnID: String?
    /// The question call `open` belongs to, when `open` is a question.
    private var openCallID: String?

    init(identity: SessionWaitIdentity) {
        self.identity = identity
    }

    /// One tick. `directory`/`project`/`worktree` are re-read every call because the supervisor
    /// only learns them once the Codex binding lands (CodexSupervisor.swift, the `observer == nil`
    /// branch), which can be several ticks after this tracker was built.
    ///
    /// Resolution when a standing request goes away (plan §4.2, §14 revision 6): the observer
    /// clearing it with reason `invalidated` (transcript replaced or truncated) is `session-ended`;
    /// every other clearing (`turn-ended`, `turn-moved`) is `unknown`, because Codex never says what
    /// the person did, only that the turn moved on.
    mutating func reconcile(observer: CodexSessionObserver?, directory: String?, project: String?,
                            worktree: String?, startupScreen: (since: Date, title: String?)? = nil,
                            approvals: FfiCodexApprovals? = nil, now: Date) -> [SessionWaitEvent] {
        identity.directory = directory
        identity.project = project
        identity.worktree = worktree
        identity.transcriptSessionId = observer?.binding.sessionID
        // Each dialog the terminal reported opening or closing since the last tick, in order, then what stands.
        var events = approvalEvents(approvals, now: now)
        // Both the permission and the question go in; which one stands, and under which turn or call,
        // comes back from Rust.
        let opened = openCodexWaitRequest(
            sessionKey: identity.key,
            approval: approvals?.standing.map { FfiWaitApproval(sinceMs: $0.sinceMs, ordinal: $0.ordinal, nonce: nonce) },
            approvalClosedMs: approvals?.closedMs,
            permission: observer?.pendingPermission.map {
                CodexWaitSource(since: $0.at, tool: $0.tool, summary: codexPermissionSummary, id: $0.turnID)
            },
            question: observer?.pendingQuestion.map {
                CodexWaitSource(since: $0.at, tool: codexQuestionTool, summary: codexQuestionSummary, id: $0.callID)
            },
            startup: startupScreen.map {
                (CodexWaitSource(since: $0.since, tool: nil,
                                 summary: codexStartupSummaryPrefix + ($0.title ?? "an unrecognized screen")), $0.title)
            })
        let current = opened?.request
        var resolution: SessionWaitResolution?
        if let standing = open, current == nil {
            let outcome = observer?.lastQuestionOutcome
            let permissionOutcome = observer?.lastPermissionOutcome
            resolution = SessionWaitResolution(rawValue: waitCodexClose(close: FfiCodexClose(
                standingTool: standing.tool, standingIsQuestion: standing.kind == SessionWaitKind.question.rawValue,
                openTurnId: openTurnID, openCallId: openCallID,
                questionCallId: outcome?.callID, questionReason: outcome?.reason,
                permissionTurnId: permissionOutcome?.turnID, permissionReason: permissionOutcome?.reason))) ?? .unknown
        }
        events += reconcileWaitRequests(previous: open, current: current, resolution: resolution,
                                        identity: identity, provider: "codex", now: now)
        open = current
        openTurnID = opened?.source == "permission" ? opened?.id : nil
        openCallID = opened?.source == "question" ? opened?.id : nil
        return events
    }

    private var nonce: String { identity.launchNonce ?? "" }

    /// The beliefs Rust says the terminal's dialog edges pass through, each handed to the shared reconcile
    /// (an open that replaces a hook's guess, or a close, is told apart there; the resolution of a close is `unknown`).
    private mutating func approvalEvents(_ approvals: FfiCodexApprovals?, now: Date) -> [SessionWaitEvent] {
        var events: [SessionWaitEvent] = []
        for step in waitApprovalSteps(sessionKey: identity.key, nonce: nonce, heldId: open?.id, edges: approvals?.edges ?? []) {
            let next = step.request.map { SessionWaitRequest($0, since: sessionWaitDate(ms: step.sinceMs)) }
            events += reconcileWaitRequests(previous: open, current: next, resolution: .unknown,
                                            identity: identity, provider: "codex", now: now)
            open = next
        }
        return events
    }

    /// The supervisor is shutting down (§4.1b's last rule, same shape for Codex): a standing request
    /// resolves as `session-ended` first, then `session.ended` closes the session itself.
    mutating func finish(now: Date, reason: SessionEndReason? = nil, approvals: FfiCodexApprovals? = nil) -> [SessionWaitEvent] {
        var events = approvalEvents(approvals, now: now)   // what the last drain of the terminal still held
        events += reconcileWaitRequests(previous: open, current: nil, resolution: .sessionEnded,
                                        identity: identity, provider: "codex", now: now)
        open = nil
        openTurnID = nil
        openCallID = nil
        events.append(makeSessionWaitEvent(.ended, request: nil, resolution: nil, identity: identity,
                                           provider: "codex", now: now, reason: reason))
        return events
    }
}
