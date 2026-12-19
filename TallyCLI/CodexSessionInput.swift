import Darwin
import Foundation

func codexSessionInputProblem(_ text: String) -> String? {
    sendCodexPromptProblem(text: text)
}

/// A single input stamp can be a pasted draft. Hold it until a user turn accounts for it.
/// Unlike the Claude stash, this does not remove or expire a possibly unsent Codex draft.
func codexInputDraftSuspected(lastInput: Date?, userTurnAt: Date?, launchedAt: Date) -> Bool {
    guard let lastInput else { return true }
    return lastInput > max(userTurnAt ?? launchedAt, launchedAt)
}

@discardableResult
func applyCodexSessionInput(_ input: inout SessionInputState, observer: CodexSessionObserver?,
                           keyboard: KeyboardActivity, launchedAt: Date,
                           terminalReady: Bool, startupDraftSuspected: Bool = false, dir: URL = sessionInputDir,
                           log: URL = sessionInputLog, now: Date = Date(), clock: (() -> Date)? = nil,
                           reopen: () -> String? = { nil },
                           exact: ((SessionInputPin) -> String?)? = nil,
                           gate: SessionWritePermitBox = SessionWritePermitBox(),
                           injectExact: ((String, () -> Bool) -> SessionInputInjection)? = nil,
                           inject: @escaping (String) -> SessionInputInjection,
                           confirm: () -> Bool,
                           // The native turn `confirm` saw the prompt in: a `--wait` line's receipt needs it.
                           confirmedTurn: () -> String? = { nil }) -> SessionInputAction {
    let ready = observer?.canAcceptInput == true && observer?.inputReceiptsAvailable == true
    let suspected = startupDraftSuspected || codexInputDraftSuspected(lastInput: keyboard.lastStamp,
        userTurnAt: observer?.lastUserTurnAt, launchedAt: launchedAt)
    // Asked once per tick, and only while a `tally session clear` is pending on a ready session, so
    // the refusal below and the landing read one answer (a slash line let through by one reading
    // and then typed by another would reach the composer).
    let pending = ready && !suspected ? readSessionInputRequest(sessionKey: input.sessionKey, dir: dir) : nil
    let reopenTarget = pending.map(isSessionClear) == true ? reopen() : nil
    // Reuse the existing queue, expiry, keyboard gate, receipt and audit writer. Unknown and
    // permission-wait readings stay closed; no Claude-specific account or draft action runs.
    // A composer-only line needs nothing extra here: this relay only types once the observer says
    // the composer accepts input, and a permission wait never reads as ready.
    return applySessionInput(&input, session: ready ? .idle : (observer?.state == .working ? .working : .unknown),
        quiet: ready ? .quiet : .busy, turnEnded: { false },
        keyboardIdle: terminalReady && keyboard.lastStamp != nil
            && keyboard.idle(sessionInputKeyboardQuietSeconds, now: now),
        relaunchPlanned: false, draftSuspected: suspected, waitingOnPerson: false,
        stashComposer: false,
        inputRefusal: { request in
            // A `tally session clear` with somewhere to reopen is not typed at all, so the slash
            // rule (which guards what reaches the composer) does not apply to it.
            if isSessionClear(request), reopenTarget != nil { return nil }
            return codexSessionInputProblem(request.text)
            ?? (suspected ? "Cannot verify that the Codex composer has no unsent input. "
            + "Submit an actual prompt in that "
            + "Codex session, wait for its turn to finish, then retry." : nil) },
        composerOnlyDialog: false,
        confirmInput: confirm, codex: true, confirmedTurn: confirmedTurn, exact: exact,
        injectExact: injectExact.map { send in { text, _, current in send(text, current) } },
        gate: gate, dir: dir, log: log, now: now, clock: clock, agents: { _ in nil },
        reopen: { reopenTarget }, inject: { text, _ in inject(text) })
}

/// A tty write is not a native prompt receipt. Bound the wait and never repeat the injection.
func awaitCodexInputConfirmation(timeout: TimeInterval = 3,
                                 poll: () -> Bool, sleep: (TimeInterval) -> Void = {
                                     usleep(useconds_t($0 * 1_000_000))
                                 }, clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) -> Bool {
    let deadline = clock() + timeout
    repeat {
        if poll() { return true }
        sleep(0.05)
    } while clock() < deadline
    return false
}
