import Foundation

// WHAT A TICK BELIEVES IS STANDING, WHAT CHANGED SINCE THE LAST TICK, AND WHY A REQUEST CLOSED are all
// decided in Rust (session-send/src/wait_event.rs, the plan's section 3.4 table row by row). This file
// only turns Swift readings into the Rust input and the Rust answer back into the wire types, so the
// same observations publish the same event bytes they always did.

/// The `tool` a Codex wait carries when Codex has not reached its prompt (CodexWaitEvents.swift).
let codexStartupScreenTool = "startup-screen"

extension SessionWaitRequest {
    /// `since` is the instant the Rust side was given as `clock`; it is not re-parsed from it.
    init(_ r: FfiWaitRequest, since: Date) {
        self.init(id: r.id, kind: r.kind, confidence: r.confidence, since: since, noticeType: r.noticeType,
                  tool: r.tool, summary: r.summary)
    }

    var ffi: FfiWaitRequest {
        FfiWaitRequest(id: id, kind: kind, confidence: confidence, clock: sessionWaitClockString(since),
                       noticeType: noticeType, tool: tool, summary: summary)
    }
}

/// The Claude request this tick believes is standing, or nil. `dialogWaitingFor` is Claude Code's own
/// name for the dialog on top (its registry's `waitingFor`), read only while a `permission_prompt` stands.
/// `provider` is kept for the callers that name it; Codex goes through `openCodexWaitRequest`.
func openWaitRequest(provider: String, sessionKey: String, notice: UserNotice?, waiting: Bool,
                     question: String?, questionSince: Date?,
                     permissionTool: String?, dialogWaitingFor: String? = nil,
                     confirmedDialog: Bool = false) -> SessionWaitRequest? {
    let facts = FfiWaitEventFacts(
        sessionKey: sessionKey,
        notice: notice.map {
            FfiWaitNotice(kind: $0.type, clock: sessionWaitClockString($0.at),
                          summary: sessionWaitSummary($0.message.isEmpty ? nil : $0.message))
        },
        waiting: waiting, question: question, questionClock: questionSince.map(sessionWaitClockString),
        questionSummary: sessionWaitSummary(question.flatMap { userQuestionTools[$0] }),
        askSummary: sessionWaitSummary(userQuestionTools["AskUserQuestion"]),
        permissionTool: permissionTool, dialogWaitingFor: dialogWaitingFor,
        confirmedDialog: confirmedDialog)
    return waitOpenRequest(facts: facts).flatMap { r in
        [questionSince, notice?.at].compactMap { $0 }.first { sessionWaitClockString($0) == r.clock }
            .map { SessionWaitRequest(r, since: $0) }
    }
}

/// What Codex reported standing, each with the instant it began, the one sentence it carries and the
/// id a later outcome is matched against (a permission's turn, a question's call).
struct CodexWaitSource {
    var since: Date
    var tool: String?
    var summary: String?
    var id: String?
    /// `since` also goes over in epoch milliseconds, for Rust to compare a hook against an approval dialog's close.
    var ffi: FfiWaitSource {
        FfiWaitSource(clock: sessionWaitClockString(since), tool: tool, summary: sessionWaitSummary(summary), id: id,
                      atMs: Int64(since.timeIntervalSince1970 * 1000))
    }
}

/// An instant Rust handed over in epoch milliseconds, as the Date a `SessionWaitRequest` carries.
func sessionWaitDate(ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }

/// The Codex request this tick believes is standing, the source Rust chose it from and that source's
/// id. The ranking of the three sources is Rust's, and so is which one answered: `since` is read off
/// the chosen source, never recovered by comparing clocks two sources could tie.
func openCodexWaitRequest(sessionKey: String, approval: FfiWaitApproval? = nil, approvalClosedMs: Int64? = nil,
                          permission: CodexWaitSource?, question: CodexWaitSource?,
                          startup: (source: CodexWaitSource, title: String?)?)
    -> (request: SessionWaitRequest, source: String, id: String?)? {
    guard let open = waitOpenCodexRequest(sessionKey: sessionKey, approval: approval, approvalClosedMs: approvalClosedMs,
                                          permission: permission?.ffi,
                                          question: question?.ffi,
                                          startup: startup.map { FfiWaitStartup(source: $0.source.ffi, title: $0.title) })
    else { return nil }
    let chosen: CodexWaitSource?
    switch open.source {
    case "approval": chosen = approval.map { CodexWaitSource(since: sessionWaitDate(ms: $0.sinceMs)) }
    case "permission": chosen = permission
    case "question": chosen = question
    default: chosen = startup?.source
    }
    guard let chosen else { return nil }
    return (SessionWaitRequest(open.request, since: chosen.since), open.source, open.id)
}

/// One event with its idempotency key already stamped: the only way this feature builds a
/// `SessionWaitEvent`, so every kind (including a tracker's closing `session.ended`) is keyed alike.
func makeSessionWaitEvent(_ kind: SessionWaitEventKind, request: SessionWaitRequest?,
                          resolution: SessionWaitResolution?, identity: SessionWaitIdentity,
                          provider: String, now: Date,
                          reason: SessionEndReason? = nil) -> SessionWaitEvent {
    var built = SessionWaitEvent(at: now, kind: kind.rawValue, provider: provider,
                                 session: identity, request: request,
                                 resolution: resolution?.rawValue, reason: reason)
    built.idempotencyKey = sessionWaitIdempotencyKey(requestID: request?.id, sessionKey: identity.key,
                                                      kind: kind.rawValue,
                                                      resolution: resolution?.rawValue)
    return built
}

/// The events between the belief the LAST tick published and the one this tick just computed.
/// `resolution` is an INPUT: the caller worked out what explains `current` going away
/// (`claudeCloseResolution`, `codexCloseResolution`, or session-ended on shutdown).
func reconcileWaitRequests(previous: SessionWaitRequest?, current: SessionWaitRequest?,
                           resolution: SessionWaitResolution?, identity: SessionWaitIdentity,
                           provider: String, now: Date) -> [SessionWaitEvent] {
    waitReconcile(previous: previous?.ffi, current: current?.ffi, resolution: resolution?.rawValue)
        .compactMap { step in
            guard let kind = SessionWaitEventKind(rawValue: step.kind) else { return nil }
            return makeSessionWaitEvent(kind, request: step.current ? current : previous,
                                        resolution: step.resolution.flatMap(SessionWaitResolution.init(rawValue:)),
                                        identity: identity, provider: provider, now: now)
        }
}

/// Why a Claude request that stopped standing is closed: answered, unless its window was replaced.
func claudeCloseResolution(openGeneration: UInt64?, generation: UInt64) -> SessionWaitResolution {
    SessionWaitResolution(rawValue: waitClaudeClose(openGeneration: openGeneration, generation: generation)) ?? .unknown
}
