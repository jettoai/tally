import Foundation

// The `tally hook-notify claude` subcommand: Claude Code's `Notification` hook, registered by the
// app's Integrations pane. Split from UserNotice.swift so the record and its file stay
// dependency-free (the suffix list in PendingNotice.swift needs them, and the test harnesses that
// compile that file must not have to bring a subcommand's whole world along) - the same split
// Statusline.swift and TranscriptIdentity.swift already keep one axis over.

// MARK: - Which of the nine this event is

/// The keys a `Notification` payload might carry its type under, in the order they are tried.
///
/// THE DOCUMENTATION NAMES THE NINE TYPES AND MATCHES ON THEM, BUT DOES NOT NAME THE FIELD THEY
/// ARRIVE IN, so this reads the plausible spellings rather than betting on one. `notification_type`
/// leads because every other field in a hook payload is snake_case (`session_id`,
/// `transcript_path`, `hook_event_name`); the camelCase twin and the bare `type` follow for a
/// payload that spells it either of the other ways.
///
/// GETTING THIS WRONG IS SAFE IN ONE DIRECTION ONLY, which is why it is a list and not a guess: a
/// field nobody finds reads as "no type", the filter fails open, and the board behaves exactly as
/// it did before this existed (every notification a wait). The registration's matcher is the layer
/// that does not depend on any of this - Claude Code never fires the hook for the settled four in
/// the first place, and this is the belt behind it.
let notificationTypeKeys = ["notification_type", "notificationType", "type"]

/// The type this event names, or nil when none of the spellings is present (or carries something
/// that is not a string, which reads the same way: this build cannot tell what kind of event it is).
func notificationTypeInEvent(_ event: [String: Any]?) -> String? {
    guard let event else { return nil }
    return notificationTypeKeys.lazy.compactMap { event[$0] as? String }
        .first { !$0.isEmpty }
}

// MARK: - The hook itself

/// `tally hook-notify claude` - Claude Code's `Notification` hook (registered by the app's
/// Integrations pane). Reads the event JSON on stdin and leaves it for this session's supervisor.
///
/// THE SAME HARD CONSTRAINTS AS THE STATUS LINE, and for a sharper reason: this runs inside
/// somebody's session on an event they did not ask for. It never throws, never prints, never
/// blocks on anything, and answers 0 whatever happens - a hook that failed loudly would put its
/// complaint on the terminal the child is drawing into (PendingNotice.swift states that rule) for
/// a feature nobody in that terminal is looking at.
///
/// A SESSION THIS TOOL DID NOT LAUNCH IS NOT OURS TO REPORT ON: without the supervisor marker in
/// the environment there is nobody to leave the event for, so it returns before reading anything.
func runHookNotify(args: [String]) -> Int32 {
    guard let supervisor = ProcessInfo.processInfo.environment["TALLY_SUPERVISOR_PID"],
          let pid = pid_t(supervisor), supervisorAlive(pid) else { return 0 }
    let input = FileHandle.standardInput.readDataToEndOfFile()
    let event = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any]
    return recordNotificationEvent(event, supervisor: supervisor)
}

/// What the hook does with one parsed event for supervisor `supervisor`. Split from the stdin read
/// so the decision can be driven by a harness; answers 0 whatever happens, as the hook does.
func recordNotificationEvent(_ event: [String: Any]?, supervisor: String, now: Date = Date(),
                             dir: URL = supervisorStateDir) -> Int32 {
    // WHAT TO DO WITH THE EVENT IS RUST'S CALL (claude-state/src/notice.rs `hook_action`): news is
    // dropped, an event of a nested session (the supervisor marker is inherited by every
    // descendant) is dropped before it can touch its parent's mark, a `/login` that succeeded
    // retires the "sign in again" mark (LoginRenewal.swift, B-4530), anything else is a wait. This
    // side only reads the event and the supervisor's published conversation, and does the write.
    let type = notificationTypeInEvent(event)
    let sessionID = (event?["session_id"] as? String).flatMap {
        isTranscriptSessionID($0) ? $0 : nil
    }
    let watching = sessionID.flatMap { _ in readSessionContext(pid: supervisor, dir: dir)?.transcriptSessionID }
    switch noticeHookAction(kind: type, eventSession: sessionID, watching: watching) {
    case "record": break
    case "loginRenewed":
        writeLoginRenewed(pid: supervisor, at: now, dir: dir)
        return 0
    default: return 0
    }
    // THE TYPE IS WRITTEN DOWN AS WELL AS FILTERED ON, which is the whole of what makes the two
    // kinds of wait separable one file over (`UserNotice.type` states what reading them alike
    // costs). Whatever the payload spelled it as, recorded as Claude Code's own word.
    //
    // RECORDED RATHER THAN WRITTEN, because the file is one slot and this is the only writer of it:
    // an `idle_prompt` arriving 60s into a fan-out must not overwrite a worker's permission request
    // that nobody has answered (`recordUserNotice` carries the mechanism and what the single slot
    // still costs). Nothing else about the write changes, and a declined one answers 0 like any
    // other outcome here.
    recordUserNotice(UserNotice(message: (event?["message"] as? String) ?? "", at: now,
                                type: type, sessionID: sessionID),
                     pid: supervisor, dir: dir)
    return 0
}
