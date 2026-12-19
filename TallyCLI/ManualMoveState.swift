import Foundation

// What one supervised session REMEMBERS about the moves its user asked for by hand, and the
// bookkeeping a served request owes. Split from SessionSwitch.swift at its size cap; the division is
// the one the feature already had - SwitchDecision.swift decides what a request means, this holds
// what the session carries between ticks and across relaunches, and SessionSwitch.swift wires the
// two into the poll loop.
//
// Everything here is IN MEMORY and per session, with two deliberate exceptions that reach for disk
// because the session outlives this process: the served stamp is seeded from the request file, and a
// cancellation notice is picked back up off the status-line file after a self-update exec keeps the
// pid but replaces the image.

/// What the supervisor remembers about the moves its user has asked for by hand. Held across
/// relaunches, like the recovery fuse and the quarantine.
struct ManualMoveState: Codable {
    /// This session's address: the supervisor's own pid, the same key the request file is named for.
    let sessionKey: String
    /// The newest switch stamp this supervisor has served.
    var servedEpoch: Int
    /// The account a `tally switch` pinned THIS session to, for as long as the session lasts: the
    /// sticky half of the command (see the header). nil means automatic selection is in charge,
    /// which is where every session starts and where `tally switch --auto` puts it back.
    var sessionPin: String?
    /// LEGACY, and only ever handed in: the pin a session was moved off by a supervisor from a
    /// build before the pin above existed, carried across that build's self-update exec
    /// (`--pin-override`, SelfUpdate.swift). Nothing in this build writes it - a switch now records
    /// `sessionPin`, which outranks every pin rather than just the one it overrode - but a session
    /// upgrading mid-life arrives holding one, and dropping it would hand that session straight
    /// back to the pin its user had moved it off, minutes later, for no reason they can see.
    var overriddenPin: String?
    /// Why a request is being held rather than served, for the status line's badge; nil when nothing
    /// is being held for a reason worth showing. Re-derived every tick from live state, like every
    /// other badge (PendingNotice.swift), so it disappears the moment the reason does.
    var waiting: PendingBadge?
    /// A request this supervisor CANCELLED, which is news rather than a state: the thing it
    /// describes is gone by the time it is read, so nothing re-derives it and it has to be HELD.
    ///
    /// Which is exactly why it needs an end of its own. Every other badge on this track disappears
    /// when its condition does; this one has no condition left to watch, so until it was given the
    /// bound below it simply stayed - a "switch: account removed" was still on the status line long
    /// after the account was back, outliving even the app update that replaced the supervisor
    /// (2026-08-06; the file that carried it across that exec is PendingNotice.swift's half of the
    /// same report).
    var cancelled: PendingBadge?
    /// When that news was raised, so it can stop being news. nil whenever `cancelled` is.
    var cancelledAt: Date?
    /// A relaunch that had to START FRESH because another head held the conversation: news like
    /// `cancelled`, held until the user's next prompt, so the person who was promised a continuation
    /// sees what happened on the status line and not only in a terminal line that scrolls away.
    var freshStart: PendingBadge?
    var freshStartAt: Date?
    /// `tally account --handoff`, seen at `epoch` while the session was on `accountID`: if the
    /// session is on another account by the time the request can act (a cap moved it first), the
    /// request is answered already and nothing moves twice (AccountHandoff.swift). In memory only.
    var handoffBound: (epoch: Int, accountID: String)?
    /// While a handoff request has no account to go to, when to look at the fleet again, so the wait
    /// does not decode the snapshot every 2s tick.
    var handoffRetryAt: Date?

    private enum CodingKeys: String, CodingKey {
        case sessionKey, servedEpoch, sessionPin, overriddenPin, waiting, cancelled, cancelledAt
        case freshStart, freshStartAt, handoffEpoch, handoffAccountID, handoffRetryAt
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        sessionKey = try values.decode(String.self, forKey: .sessionKey)
        servedEpoch = try values.decode(Int.self, forKey: .servedEpoch)
        sessionPin = try values.decodeIfPresent(String.self, forKey: .sessionPin)
        overriddenPin = try values.decodeIfPresent(String.self, forKey: .overriddenPin)
        waiting = try values.decodeIfPresent(PendingBadge.self, forKey: .waiting)
        cancelled = try values.decodeIfPresent(PendingBadge.self, forKey: .cancelled)
        cancelledAt = try values.decodeIfPresent(Date.self, forKey: .cancelledAt)
        freshStart = try values.decodeIfPresent(PendingBadge.self, forKey: .freshStart)
        freshStartAt = try values.decodeIfPresent(Date.self, forKey: .freshStartAt)
        let epoch = try values.decodeIfPresent(Int.self, forKey: .handoffEpoch)
        let account = try values.decodeIfPresent(String.self, forKey: .handoffAccountID)
        switch (epoch, account) {
        case let (.some(epoch), .some(account)): handoffBound = (epoch, account)
        case (.none, .none): handoffBound = nil
        default:
            throw DecodingError.dataCorruptedError(forKey: .handoffAccountID, in: values,
                                                    debugDescription: "Incomplete handoff identity")
        }
        handoffRetryAt = try values.decodeIfPresent(Date.self, forKey: .handoffRetryAt)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(sessionKey, forKey: .sessionKey)
        try values.encode(servedEpoch, forKey: .servedEpoch)
        try values.encodeIfPresent(sessionPin, forKey: .sessionPin)
        try values.encodeIfPresent(overriddenPin, forKey: .overriddenPin)
        try values.encodeIfPresent(waiting, forKey: .waiting)
        try values.encodeIfPresent(cancelled, forKey: .cancelled)
        try values.encodeIfPresent(cancelledAt, forKey: .cancelledAt)
        try values.encodeIfPresent(freshStart, forKey: .freshStart)
        try values.encodeIfPresent(freshStartAt, forKey: .freshStartAt)
        try values.encodeIfPresent(handoffBound?.epoch, forKey: .handoffEpoch)
        try values.encodeIfPresent(handoffBound?.accountID, forKey: .handoffAccountID)
        try values.encodeIfPresent(handoffRetryAt, forKey: .handoffRetryAt)
    }

    /// The one badge the status line gets from this session's manual moves: a live wait outranks
    /// old news, because it is the thing that is still true.
    var badge: PendingBadge? { waiting ?? cancelled ?? freshStart }

    mutating func noteFreshStart(_ badge: PendingBadge, at: Date) {
        freshStart = badge
        freshStartAt = at
    }

    /// The cancellation notice has been READ, so it stops being shown: the user has said something
    /// themselves since it was raised.
    ///
    /// THE USER, not the session. The obvious signal is the one the cap recovery uses - an assistant
    /// event newer than the thing being cleared (CapDetection.swift) - and it is wrong here for a
    /// reason specific to this command: `tally switch` is normally run BY the agent, as a tool call,
    /// from inside a turn. A tool call is followed by its result and by more assistant events within
    /// that same turn, so "an assistant event happened since" is true a second or two after the
    /// notice is raised, and the notice would come down while the user is still reading the answer
    /// it belongs to - never seen, which is the whole thing it exists to be (caught in review,
    /// 2026-08-06). Their next prompt is the first moment they demonstrably have.
    ///
    /// A prompt rather than a timer for the same reason a timer was refused before: it would expire
    /// unread on a session nobody is watching, and linger on one being worked in.
    ///
    /// `lastUserTurnAt` is per CHILD, so a relaunch resets it to nil: a notice that outlives a
    /// restart then waits for the first prompt after it, which is the same promise measured from
    /// the same place.
    mutating func expireCancellation(lastUserTurnAt: Date?) {
        if let freshStartAt, let lastUserTurnAt, lastUserTurnAt > freshStartAt {
            freshStart = nil
            self.freshStartAt = nil
        }
        guard let cancelledAt, let lastUserTurnAt, lastUserTurnAt > cancelledAt else { return }
        cancelled = nil
        self.cancelledAt = nil
    }

    /// Pick a cancellation notice back up off disk, which is how it survives a self-update.
    ///
    /// The exec keeps the pid and starts this state from nothing, so the notice the replaced image
    /// had just raised exists only in `<pid>.notice` - and the seeded writer's first honest "nothing
    /// is pending" would unlink it (PendingNotice.swift). The file carries everything needed to put
    /// it back, including WHEN it was raised (`since`), so the expiry measures from the original
    /// moment rather than from the upgrade.
    ///
    /// Only a cancellation is adopted. Every other badge on this track is re-derived from live state
    /// within a tick or two of the new image starting, so adopting those would be picking up a value
    /// that is about to be recomputed anyway - and picking up a stale one if the condition has since
    /// cleared.
    ///
    /// TWO WAYS TO RECOGNISE ONE, and the second is a cross-version arm rather than a second rule.
    /// `kind` is what identifies a notice from here on, but the upgrade this has to survive FIRST is
    /// the one out of the build that introduced the notice and not the field (0.38.0 → 0.38.1, which
    /// is the path every session on this machine is about to take): those files carry no `kind`, the
    /// structural test alone would refuse them, and the very next sync would unlink exactly the
    /// notice this exists to keep. So a legacy notice is recognised by its badge text - the one
    /// string the cancellation has ever been written under (`switchCancelledBadge`, which is now
    /// where that string is spelled, so the two cannot drift). It stays a WHITELIST either way: a
    /// wait badge with no kind is still not news and is still not adopted.
    ///
    /// The writer only rewrites the file when the badge TEXT changes (PendingNotice.swift), so a
    /// notice adopted through the legacy arm keeps its kind-less file until it is replaced - which
    /// is why that arm is not a one-release measure and is documented rather than dated. What it
    /// does not cost is the stamp: leaving the file alone is what preserves `since`.
    mutating func adoptCancellation(_ notice: PendingNotice?) {
        guard let notice,
              notice.kind == cancellationNoticeKind || notice.badge == switchCancelledBadge
        else { return }
        // Always stamped with the kind, whichever arm let it through, so what this session writes
        // from here on is recognisable by the structural test alone.
        cancelled = PendingBadge(notice.badge, detail: notice.detail,
                                 kind: cancellationNoticeKind)
        cancelledAt = notice.since
    }

    /// `servedEpoch` defaults to whatever is pending right now, so a request written before this
    /// supervisor existed is never replayed (the file is addressed by pid, and pids come round
    /// again). A test supplies it directly, and so does the ONE caller for which that default is
    /// wrong: a self-update exec keeps the pid and IS the same session, so a request written
    /// moments before it was written for this conversation and would be swallowed by the seed
    /// (`resumed`, Supervisor.swift).
    ///
    /// `sessionPin` is likewise handed over across that exec (`--session-pin`, SelfUpdate.swift),
    /// and so is `overriddenPin` before it (`--pin-override`): both are promises about the user's
    /// SESSION rather than about this process, and a new image that started without them would undo
    /// by itself an instruction the user gave by hand.
    init(sessionKey: String, servedEpoch: Int? = nil, sessionPin: String? = nil,
         overriddenPin: String? = nil, dir: URL = switchRequestDir) {
        self.sessionKey = sessionKey
        self.servedEpoch = servedEpoch
            ?? (readSwitchRequest(sessionKey: sessionKey, dir: dir)?.epoch ?? 0)
        self.sessionPin = sessionPin
        self.overriddenPin = overriddenPin
    }

    func pinOverridden(_ pinnedAccountID: String) -> Bool { pinnedAccountID == overriddenPin }

    /// A relaunch is about to happen for `reason`: whether it is a move allowed past the session
    /// pin, which therefore ends it. True exactly once per pin, and the pin is gone by the time this
    /// returns - the caller's only job is to SAY so (`sessionPinClearedNotice`) and to name the
    /// audit line accordingly.
    ///
    /// TWO WAYS A MOVE GETS HERE, and they are one rule rather than two. A cap arrives holding a
    /// pin because a session that cannot answer is worse than one that moved. A preventive mover
    /// arrives holding one only when the account under the session was SPENT, because that is the
    /// only state in which the pin is released to it at all (DroughtWatch.swift): released, the
    /// policy every mover is judged by reads `auto`, and unreleased not one of them can plan
    /// anything while a pin stands (`sessionPolicy`). So membership of the list below is not what
    /// permits the move - the release is - and this only has to recognise the moves the release can
    /// produce.
    ///
    /// Clearing rather than remembering is what stops the pin from dragging the conversation back
    /// onto the account it was just carried off, on the next quiet tick.
    mutating func pinCleared(by reason: String) -> Bool {
        guard sessionPin != nil, pinPassingReasons.contains(reason) else { return false }
        sessionPin = nil
        return true
    }
}

/// The status-line badge a cancelled `tally switch` leaves behind. A constant because two places
/// have to agree on it exactly: the branch that raises it, and the cross-version arm that recognises
/// one written by a build that stamped no `kind` (`adoptCancellation`). It is also the string a user
/// has already seen on their status line, so it is not free to change casually.
let switchCancelledBadge = "switch: account removed"

/// What the user is told when a move takes a pinned session anyway: the one sentence tying the two
/// halves of that decision together (the move happened, the pin is gone), with the half that
/// differs between them said out loud.
///
/// A CAP AND A DROUGHT ARE NOT THE SAME NEWS, which is the whole reason this takes the reason. A cap
/// is a wall the session just hit and can be back from within the hour; a preventive move happens
/// because the account has nothing left at all, which is the thing a reader would otherwise go
/// looking for. The rest of the sentence is identical, including the way back, because the way back
/// is identical.
func sessionPinClearedNotice(reason: String) -> String {
    let why = reason == "cap" ? "cap hit" : "account out of quota"
    return "session pin cleared (\(why)); re-pin with `tally account <account>` once quota is back"
}

/// The cap's own wording, named because it is the sentence a user has already seen on their
/// terminal and the one a test pins. Derived rather than copied, so the two cannot drift.
let sessionPinClearedByCapNotice = sessionPinClearedNotice(reason: "cap")

/// The bookkeeping a PLANNED switch owes, carried from the decision to the execution point and
/// written only once the relaunch is certain.
///
/// Recording it while planning is what the unresolved-fork hold turns into a lost request: the tick
/// stands the relaunch down, and a stamp already marked served makes every later tick read the
/// request as one it has handled (StandDown.swift, where a `tally reload` proved it). Nothing here
/// is undone on a stand-down because nothing has been written yet.
struct PendingSwitchConsumption {
    let epoch: Int
    /// Where the session pin stands once this request has been served: the account it named, or nil
    /// for a `--auto` that released it. A branch that changes nothing about the pin passes what is
    /// already there.
    let sessionPin: String?
    let dir: URL
    /// Who wrote the request this serves (`SwitchOrigin`), read after the relaunch by the resume
    /// that may follow a move the conversation asked for itself (SelfSwitchResume.swift).
    var origin: SwitchOrigin? = nil
    /// A handoff request also drops the legacy `overriddenPin`: the session goes back to automatic
    /// selection whole, the same thing `--auto` does (`SessionSwitch.swift`, `.unpin`).
    var clearsOverride = false
    /// Where the pin this serves is kept on disk, so the same conversation returns to it after the
    /// session ends (ConversationPin.swift). nil for the consumptions that decide nothing about the
    /// pin (a cancelled request).
    var keeping: PinKeeping? = nil

    /// Make the pin durable (or remove it, for a released one). nil when done, else why not.
    func persistPin() -> String? { keeping?.persist(pin: sessionPin) }

    /// `persistPin` before a handoff, with the receipt that lets the move take the write back.
    func persistPinForHandoff() -> (write: FfiHandoffPinWrite?, error: String?) {
        keeping?.persistForHandoff(pin: sessionPin) ?? (nil, nil)
    }

    /// The file is unlinked only when it still holds the request that was SERVED. Between planning
    /// and here the child is terminated, and a second `tally switch` typed in that window overwrites
    /// the same path with a newer stamp: an unconditional unlink would delete an instruction nobody
    /// has carried out, and the millisecond stamps exist precisely so that two switches in quick
    /// succession are two switches. A newer stamp left on disk fires on the next tick, because
    /// `servedEpoch` records the epoch this consumption served rather than "whatever is pending".
    ///
    /// Not airtight, and knowingly so: a write landing between the read and the unlink is still
    /// lost. Closing that needs an atomic compare-and-unlink the filesystem does not offer for this
    /// shape, and the window shrinks from "the whole relaunch" (a child terminated, a transcript
    /// located and shared, a process spawned) to two syscalls.
    ///
    /// THE PIN IS MADE DURABLE FIRST, and a pin that cannot be written leaves the request pending
    /// (with a badge), because a request consumed before its pin is kept loses the pin to any crash
    /// in between. Returns whether the request was consumed.
    @discardableResult
    func commit(_ state: inout ManualMoveState) -> Bool {
        if let why = persistPin() {
            state.waiting = pinNotSavedBadge(why)
            return false
        }
        conversationPinBarrier(request: keeping?.request ?? "")
        state.servedEpoch = epoch
        state.sessionPin = sessionPin
        state.waiting = nil
        if clearsOverride { state.overriddenPin = nil }
        if readSwitchRequest(sessionKey: state.sessionKey, dir: dir)?.epoch == epoch {
            clearSwitchRequest(sessionKey: state.sessionKey, dir: dir)
        }
        return true
    }
}
