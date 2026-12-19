import Foundation

// `tally message <claude|codex> …`: one message into a conversation's own native queue, addressed
// the way every other command addresses a session.
//
// THE SIBLING OF `tally type`, AND THE DIFFERENCE WORTH KNOWING. That one types into a terminal and
// presses Return, so it can answer a permission dialog and run a slash command; this one hands a
// message to the provider's native transport, so it touches no keyboard and can do neither. Neither
// of them is a receipt: a typed line may sit queued behind a turn, and a written frame is bytes on
// a socket rather than a message somebody read.
//
// TWO GRAMMARS, ONE OF THEM A SUBSET. The explicit form (`--socket`/`--session UUID`, or
// `--home`/`--thread`) is the address written out by hand; the addressed form names a session by
// pid, by directory or by being run inside it, and looks that same pair up in the roster
// (`nativeSessionAddress`). Which one was written is decided on the flags alone, before anything is
// looked up, so one command line means one thing wherever it is run.
//
// BOTH PROVIDERS TAKE A NAME. The roster proves a Claude session's socket and transcript UUID together
// (SessionInventory.swift guards that pair against a stale socket, a mismatched account sidecar and a
// transcript stamped by a dead child). A Codex window's pair is its home and the thread its own hook bound,
// proved by `codex_route` (CodexRoute.swift) from the binding, the rollout's first record and the launch;
// it needs no terminal. A window with no such thread is refused with the reason code's own sentence and
// nothing is typed in its place.

/// What `tally message <provider> …` asks for, when it named a session rather than an address.
struct MessageAddressRequest: Equatable {
    /// The provider named in the position after the verb, which the session that is found has to
    /// agree with.
    var provider: String
    /// The address, in the very type `tally type` builds for the same three ways of naming one.
    /// `text` is unused here: this verb carries its message in `body` instead, the address and the
    /// content being separate questions.
    var intent: SessionSendIntent
    var body: MessageBody
    var dryRun: Bool
}

/// What one addressed-form command line asks for, or nil when it asks for something this verb
/// cannot act on (a usage error rather than a refusal: nothing has been looked up yet).
///
/// THE ADDRESS GRAMMAR IS `tally type`'s, unchanged and from the same Rust scan
/// (rust/crates/session-send/src/grammar.rs), so a session named for a message is the session the same
/// words would have typed into. `--provider` is refused there for the reason it is refused for the
/// typing verb: the position has already answered that question, and a second answer is either a
/// repetition or a contradiction.
func messageAddressRequest(_ args: [String]) -> MessageAddressRequest? {
    guard let line = sendGrammarParse(verb: .message, args: args), let provider = line.lead,
          let body = messageBody(file: line.file, text: line.word) else { return nil }
    // The provider is folded in only where there is a directory for it to narrow, exactly as the
    // typing verb folds it (SessionSendVerb.swift): everywhere else it travels beside the request
    // and is checked once the address has become a session key.
    var intent = SessionSendIntent(text: "", session: line.session, project: line.project,
                                   target: line.target, json: line.json)
    if intent.project != nil { intent.provider = provider }
    return MessageAddressRequest(provider: provider, intent: intent, body: body, dryRun: line.dryRun)
}

/// The native address a supervised session publishes: the socket Claude Code is listening on,
/// paired with the transcript UUID of the conversation on it.
///
/// READ OFF THE INVENTORY rather than recomputed. The guards that make that pair honest live in
/// SessionInventory.swift - a socket that is really there, an account sidecar, a transcript stamped by
/// the live child, and a usage reading only when one exists (`claude_route`) - and a second reading of them here would be
/// free to disagree with the `tally status --json` every caller is told to look at.
///
/// THE GIT IDENTITY IS STUBBED OUT, which is a cost rather than a judgement: resolving it is
/// several subprocesses per directory and nothing here reads `directory` or `project`.
///
/// A POINT-IN-TIME ADDRESS, as the report's own documentation says: the conversation can end
/// between this lookup and the write, and the write is bytes on a socket rather than a receipt.
func nativeSessionAddress(sessionKey: String,
                          dir: URL = supervisorStateDir) -> FfiNativeObserved {
    let sessions = sessionReadings(identity: { _ in (nil, nil) }).sessions
    // Joined on the CHILD pid, because that is the only pid the report publishes: the session key
    // is the supervisor, and the roster entry is looked up through the same reader every other
    // supervisor-to-child question goes through.
    guard let child = readSupervisorChild(pid: sessionKey, dir: dir),
          let session = sessions.first(where: { $0.pid == child }),
          let socket = session.messagingSocket else { return .missing(missing: .socket) }
    guard let transcript = session.transcriptSessionID else { return .missing(missing: .conversation) }
    return .address(socket: socket, session: transcript)
}

let messageVerbUsage = """
usage: tally message claude [<text> | --file <absolute-file>]
                     [--project <dir-or-name> | --session <pid> | --target <address-or-name>] [--dry-run] [--json]
       tally message codex --home <absolute-home> --thread <UUID> (<text> | --file <absolute-file>) [--dry-run]
       \(claudeMessageForm)
       \(codexMessageForm)

Hands one message to a session's own native transport: it appears in that conversation as a user
message, and nothing is typed and no key is pressed. `tally type <claude|codex>` is the other
thing: that one types into the terminal and presses Return, which is what answers a permission
dialog or runs a slash command. NEITHER IS A RECEIPT BY ITSELF - a written frame is bytes on a socket,
and a queued line is a line behind somebody's turn. Only a Codex message is read back (below).

The word after `message` is required and says which kind of session is meant; one that turns out to
be the other kind is refused rather than written to. With neither address flag the target is the
session this command runs in. --session <pid> names another one by either of its pids, and --project
takes the directory a session was launched in or a bare PROJECT NAME, matched against the last
component of each directory on the roster exactly and with its case. The two flags are alternatives,
and there is no --provider flag here because the position already answered that question.
--target <address-or-name> is a third alternative: one window's short address (`t7`, the ADDR column
of `tally session list`), the way out of a --project that matched two windows.
\(targetNameUsage) --json prints the
result as one versioned document (target, transport, receipt, completion, error) instead of the
native metadata line; a native write is always `receipt.state: unconfirmed`.

For Claude the socket and transcript UUID are looked up in the same roster `tally status --json`
publishes them in, and a session that publishes neither is refused rather than guessed at. A Codex
window is reached the same way, by name or short address: its home and thread are the ones its own
hook bound (`tally status --json` shows them as sessions[].home and sessions[].transcriptSessionID),
and no terminal is needed. A window with no conversation yet, or whose thread is not its own, is
refused with the reason (no_thread_yet, root_rejected, binding_stale, child_gone, rollout_missing)
and nothing is typed instead. Codex's receipt is read back from its own rollout: `received` is true
(`receiptState: delivered`, with `turnId`) only once Codex has started a turn on exactly this text,
and `receiptState: pending` while it has not, which is not a failure and is not to be resent.

The message is one argument or --file <absolute-file>, never both: nonempty UTF-8 of at most 65536
bytes, and Codex rejects NUL bytes. Every message carries a trust prefix marking it as unverified
agent input rather than anything its recipient was authorised by. An addressed dry run writes nothing
and reports label, address, and isSelf using the same fields as `tally session list --json`. With
--json, read those fields under `target`.

Exit codes: 0 written or queued (which is not a receipt); 2 usage, or a message this transport
refused; 3 no session was addressed; 4 the target changed after it was resolved (stale_target); this
verb checks before it writes, so nothing was written; 8 the directory or name matched more than one window; 1 the transport failed.
"""

/// `tally message <claude|codex> …`: both grammars, one verb.
func runMessage(args: [String]) -> Int32 {
    // WHICH GRAMMAR WAS WRITTEN is the Rust grammar's (`message_route`), decided on the raw words before
    // the roster is asked anything; the order of the refusals after it (usage, then the message body,
    // then Codex's explicit-only rule) is this function's.
    let route = sendMessageRoute(args: args)
    if route == .usage {
        warn(messageVerbUsage)
        return 2
    }
    // The explicit grammar is answered by the half that owns it, unchanged: this is the same
    // command it has always been, now with a way to name a session instead (NativeMessage.swift).
    if route == .explicit {
        return runNativeMessage(args: args, rolloutFor: { codexRolloutFile(home: $0, thread: $1) })
    }
    guard let request = messageAddressRequest(args) else {
        return reportSendUsage(args, usage: messageVerbUsage, transport: "native_message", verb: .message)
    }
    let provider = request.provider
    // A DIRECTORY OR AN ADDRESS BECOMES A PID HERE, through the one lookup the typing verb uses, so
    // one that names no session or more than one is refused in the same words and nothing is sent
    // (ambiguity exits 8, apart from "nobody there", 3).
    var intent = request.intent
    var target: SendTarget?
    // The roster is read once, so the window the resolver chose and the name a dry run reports for it
    // come from one list (a row index is only meaningful against the list it was chosen from).
    var readings: [StatusReport.Session]?
    func roster() -> [StatusReport.Session] {
        if readings == nil { readings = sessionReadings().sessions }
        return readings ?? []
    }
    func candidates() -> [SessionProjectCandidate] {
        roster().map { sessionProjectCandidate($0, dir: supervisorStateDir) }
    }
    if intent.project != nil || intent.target != nil {
        switch resolveSessionTarget(intent, sessions: candidates(),
                                    requiredProvider: provider, surface: .message) {
        case .addressed(let addressed, let found):
            intent = addressed
            target = found
        case .refused(let refusal):
            return reportSendRefusal(refusal, json: intent.json, transport: "native_message")
        }
    } else {
        switch resolveSessionWindow(intent, marker: .trusted(liveSessionMarker()),
                                    sessions: candidates(), requiredProvider: provider,
                                    surface: .message) {
        case .addressed(let addressed, let found):
            intent = addressed
            target = found
        case .refused(let refusal):
            return reportSendRefusal(refusal, json: intent.json, transport: "native_message")
        }
    }
    // AN ADDRESSED DRY RUN SAYS WHICH WINDOW IT WOULD WRITE TO, in the words and values `tally session list
    // --json` gives that window (`windows[].label`, `.address`, `.isSelf`), read off the resolved row.
    var listed: SendTarget?
    if request.dryRun, let window = intent.window?.handle {
        let me = markedWindow(roster(), marker: liveSessionMarker())
        listed = window.listedTarget(candidates: candidates().map(\.ffi),
                                     selfSupervisor: sessionSelf(me, caller: getpid(), provider: me?.provider ?? ""))
        target = listed
    }
    guard intent.json else { return deliverAddressedMessage(request, intent: intent, provider: provider, listed: listed) }
    // A Codex message is `received` only when its own rollout read back this very text.
    var promptSeen = false
    return runNativeMessageAsJson(target: target, provider: provider, requestId: intent.pin?.requestId,
                                  promptSeen: { promptSeen }) {
        deliverAddressedMessage(request, intent: intent, provider: provider, trace: $0, listed: listed,
                                delivered: { promptSeen = $0 })
    }
}

/// `tally message claude --json`: the native write as the document. A write that ended non-zero after a byte
/// was accepted is reported as sent and unconfirmed, in the word a typed line in that state gets, never as a
/// send that never left; the exit code is the write's own.
func runNativeMessageAsJson(target: SendTarget?, provider: String, requestId: String? = nil,
                            promptSeen: () -> Bool = { false }, run: (NativeWriteTrace) -> Int32) -> Int32 {
    let trace = NativeWriteTrace()
    let sent = sendDocument(transport: "native_message", target: target, requestId: requestId, trace: trace,
                            provider: { provider },
                            nativePromptSeen: promptSeen, run: { run(trace) })
    print(sent.document)
    return sent.rc
}

/// A refusal said through `warn`: its sentence, its kind to a `--json` run, its exit code back.
private func warnRefusal(_ refusal: FfiSendRefusal, trace: SessionLineTrace?) -> Int32 {
    refuseLine(trace, refusal)
}

/// The rest of `tally message claude` once the address is a supervisor pid: the roster lookup of its
/// native socket and the one write.
func deliverAddressedMessage(_ request: MessageAddressRequest, intent: SessionSendIntent,
                             provider: String, trace: NativeWriteTrace? = nil,
                             listed: SendTarget? = nil, dir: URL = supervisorStateDir,
                             delivered: ((Bool) -> Void)? = nil) -> Int32 {
    let marker = SessionMarkerTrust.trusted(liveSessionMarker())
    let sessionKey: String
    switch addressedSessionKey(intent, marker: marker, stateDir: dir) {
    case .session(let key):
        sessionKey = key
    case .monitoringOnly(let key):
        // A monitored Codex supervisor with no verified terminal: a message needs its thread, not its
        // terminal, so `tally message codex` goes on to the route. Reached by `tally message claude`,
        // the provider check below is the answer it deserves, in the same sentence and kind
        // (provider_mismatch) as for a window named by its short address.
        sessionKey = key
    case .asleep(let why):
        return refuseLine(trace, .asleep, why)
    case .refused(let why):
        return refuseLine(trace, .targetUnavailable, why)
    }
    // WHICH KIND OF SESSION THIS TURNED OUT TO BE, asked where all three ways of naming one have
    // become the same key, and before anything is written.
    if let mismatch = sessionProviderMismatchRefusal(
        wanted: provider, found: sessionProviderName(sessionKey: sessionKey, dir: dir),
        sessionKey: sessionKey, verb: "message") {
        return warnRefusal(mismatch, trace: trace)
    }
    if provider == "codex" {
        return deliverCodexToChosenWindow(pin: intent.pin, sessionKey: sessionKey, body: request.body,
                                          dryRun: request.dryRun, trace: trace, listed: listed, dir: dir,
                                          delivered: delivered)
    }
    return deliverNativeToChosenWindow(
        pin: intent.pin, conversation: intent.window?.handle.conversationId(), sessionKey: sessionKey,
        body: request.body, dryRun: request.dryRun, trace: trace, listed: listed)
}

/// The native queue of `tally message codex` to a window the resolver chose: the pin is checked first (the
/// window is still the one that was named), then the window's own route decides the home and thread, and a
/// route that is not ready ends here with its reason, nothing sent and nothing typed.
func deliverCodexToChosenWindow(pin: SessionInputPin?, sessionKey: String, body: MessageBody, dryRun: Bool,
                                trace: NativeWriteTrace? = nil, listed: SendTarget? = nil,
                                dir: URL = supervisorStateDir,
                                stale: (SessionInputPin) -> String? = { exactPinStale($0) },
                                route: (String) -> FfiCodexRoute = { codexRoute(pid: $0) },
                                rollout: (String) -> URL? = { codexRolloutFile(pid: $0) },
                                receiptWait: TimeInterval = codexReceiptWaitSeconds,
                                receiptRest: () -> Void = { usleep(500_000) },
                                executable: () -> String = { resolveProviderExecutable("codex") },
                                delivered: ((Bool) -> Void)? = nil) -> Int32 {
    if let pin, let refusal = sendNativePinStale(why: stale(pin)) { return warnRefusal(refusal, trace: trace) }
    switch route(sessionKey) {
    case .notReady(_, let note):
        return refuseLine(trace, .targetUnavailable, note)
    case .ready(let home, let thread):
        return deliverCodexNativeMessage(home: home, thread: thread, body: body, dryRun: dryRun,
                                         rollout: rollout(sessionKey), trace: trace, listed: listed,
                                         receiptWait: receiptWait, receiptRest: receiptRest,
                                         executable: executable, delivered: delivered)
    }
}

/// The native write of `tally message claude` to a window the resolver chose.
///
/// THE FRAME NAMES THE CONVERSATION THE WINDOW HELD WHEN IT WAS CHOSEN (`conversation`, off the same
/// handle as the pin), never the one a second inventory happens to say now: a `/clear` keeps the child
/// pid and its start time, so the only thing that tells the old conversation from the new one is that
/// UUID. The inventory supplies the socket, and its UUID is only ever compared, before the connection
/// and again on the connected socket (with the peer's pid and start). Any difference ends with
/// nothing written (exit 4).
func deliverNativeToChosenWindow(pin: SessionInputPin?, conversation: String?, sessionKey: String,
                                 body: MessageBody, dryRun: Bool, trace: NativeWriteTrace? = nil,
                                 listed: SendTarget? = nil,
                                 address lookup: @escaping (String) -> FfiNativeObserved = {
                                     nativeSessionAddress(sessionKey: $0)
                                 },
                                 stale: @escaping (SessionInputPin) -> String? = { exactPinStale($0) },
                                 start: @escaping (pid_t) -> String? = sendAddressStart) -> Int32 {
    if let pin, let refusal = sendNativePinStale(why: stale(pin)) { return warnRefusal(refusal, trace: trace) }
    switch sendNativeConversation(sessionKey: sessionKey, pin: pin?.ffi, chosen: conversation,
                                  observed: lookup(sessionKey)) {
    case .refused(let refusal):
        return warnRefusal(refusal, trace: trace)
    case .named(let socket, let session):
        return deliverClaudeNativeMessage(
            socket: socket, session: session, body: body, dryRun: dryRun, listed: listed,
            peerAccepted: pin.map { nativePinnedPeerAccepted($0, conversation: session,
                                                             currentConversation: {
                                                                 if case .address(_, let session) = lookup(sessionKey) { return session }
                                                                 return nil
                                                             },
                                                             start: start, stale: stale) },
            trace: trace)
    }
}
