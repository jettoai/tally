import Foundation

// A conversation moved to another account by hand stays there (jettoai/tally#29).
//
// `tally switch`, the prompt hook and the panel's picker pin a SESSION to an account, and the pin
// lived in the supervisor's memory: when the child ended, or the supervisor was killed or replaced,
// the next launch of the same conversation chose an account from quota and the pointer last written
// for the directory, which can be the account the person just moved away from. The pin is now also
// kept on disk, keyed by provider, canonical directory and the FULL transcript id, by the Rust store
// (rust/crates/core/src/accounts/conversation_pin.rs owns the file, the identity check and the
// verdict). This file is the Swift side: what the launcher and the supervisor hand to it.
//
// NOT the directory's last-conversation record: that one is written for every conversation by the
// account it was last WATCHED on and is judged by the quota rules on the way back, which is exactly
// how the pin was lost.

let conversationPinDir = supervisorStateDir.deletingLastPathComponent()
    .appendingPathComponent("conversation-pins", isDirectory: true)

/// The pin directory that sits beside a switch-request directory, so a test that points the
/// requests at a scratch folder keeps its pins there as well.
func conversationPinDir(besides requests: URL) -> URL {
    requests.deletingLastPathComponent().appendingPathComponent("conversation-pins", isDirectory: true)
}

/// The Claude state file of config home `home`, as the Rust stores take it (identity check).
private func claudeStatePath(_ home: String) -> String {
    claudeStateFile(forConfigDir: URL(fileURLWithPath: home, isDirectory: true)).path
}

/// Where a served request's pin is written, or cleared, and under which key.
struct PinKeeping {
    let provider: String
    let cwd: String
    /// The full transcript id the pin belongs to. nil until it is known, and then nothing is kept:
    /// the session's own pin still holds in memory.
    var conversation: String?
    /// The pinned account's launch home, for the identity digest stored beside the id.
    let accountHome: String?
    /// `<session key>:<request epoch>`, so a supervisor killed between the pin and the consumption
    /// can tell the request is already served.
    let request: String
    var dir: URL = conversationPinDir

    /// nil when the pin is kept or cleared (or there is nothing to key it by), else why not.
    func persist(pin account: String?) -> String? {
        guard let conversation else { return nil }
        let reason: String
        if let account {
            let stateFile = accountHome.map(claudeStatePath)
            reason = conversationPinSave(dir: dir.path, provider: provider, cwd: cwd, conversation: conversation,
                                         account: account, stateFile: stateFile, request: request)
        } else {
            reason = conversationPinClear(dir: dir.path, provider: provider, cwd: cwd, conversation: conversation)
        }
        return reason.isEmpty ? nil : reason
    }

    /// `persist` for the write a move may take back (`withdrawUncarriedPin`): the Rust receipt of what
    /// it replaced, or why not. No receipt when nothing was written that could be taken back.
    func persistForHandoff(pin account: String?) -> (write: FfiHandoffPinWrite?, error: String?) {
        guard let conversation, let account else { return (nil, persist(pin: account)) }
        let saved = conversationPinSaveForHandoff(dir: dir.path, provider: provider, cwd: cwd, conversation: conversation,
                                                  account: account, stateFile: accountHome.map(claudeStatePath),
                                                  request: request)
        return (saved.write, saved.error.isEmpty ? nil : saved.error)
    }
}

/// The badge a pin that could not be written leaves: the request stays pending and is tried again.
func pinNotSavedBadge(_ reason: String) -> PendingBadge {
    PendingBadge("switch: pin not saved", detail: "the account switch was held because its pin could not be written (\(reason))")
}

/// Drop the pin of a conversation a move has just carried off its account (a cap, a rebalance).
func clearConversationPin(provider: String, cwd: String, conversation: String?, dir: URL = conversationPinDir) {
    guard let conversation else { return }
    let reason = conversationPinClear(dir: dir.path, provider: provider, cwd: cwd, conversation: conversation)
    if !reason.isEmpty { warn("could not remove the saved account pin of this conversation: \(reason)") }
}

/// A switch request that was already served (its pin is on disk) is never replayed by the next
/// image of the same supervisor.
func pinServesRequest(provider: String, cwd: String, sessionKey: String, epoch: Int, dir: URL = conversationPinDir) -> Bool {
    conversationPinHasRequest(dir: dir.path, provider: provider, cwd: cwd,
                              request: pinRequestKey(sessionKey: sessionKey, epoch: epoch))
}

/// The one spelling of a served request inside a pin (`PinKeeping.request`), shared by the writer
/// and `pinServesRequest`.
func pinRequestKey(sessionKey: String, epoch: Int) -> String { "\(sessionKey):\(epoch)" }

extension PinKeeping {
    /// The keeping of switch request `epoch` of session `sessionKey`, run from this directory, with
    /// its pins beside the request directory `requests`.
    init(provider: String, conversation: String?, accountHome: String?, sessionKey: String, epoch: Int,
         requests: URL) {
        self.init(provider: provider, cwd: FileManager.default.currentDirectoryPath, conversation: conversation,
                  accountHome: accountHome, request: pinRequestKey(sessionKey: sessionKey, epoch: epoch),
                  dir: conversationPinDir(besides: requests))
    }
}

/// TEST SEAM, inert unless `TALLY_TEST_PIN_BARRIER` names a file: the supervisor writes the
/// request it just made durable there and waits (at most 30 s) for `<file>.release`, which is how a
/// check kills it between "the pin is kept" and "the request is consumed".
func conversationPinBarrier(request: String, environment: [String: String] = ProcessInfo.processInfo.environment) {
    guard let path = environment["TALLY_TEST_PIN_BARRIER"], !path.isEmpty else { return }
    try? request.write(toFile: path, atomically: true, encoding: .utf8)
    for _ in 0..<300 {
        if FileManager.default.fileExists(atPath: path + ".release") { return }
        usleep(100_000)
    }
}

// MARK: - Restoring a pin at launch

/// The pin of `conversation` in `cwd`, judged against the fleet and the disk: only the account the
/// person chose, only the same login, and only when it can take the launch. `nil` when there is no
/// pin, no snapshot to judge it by, or the launch names an account itself (the caller's job).
///
/// A MISSING SNAPSHOT JUDGES NOTHING: the pin is neither used nor dropped, because "no list" says
/// nothing about the account.
func conversationPinChoice(provider: Provider, conversation: String, cwd: String, snapshot: Snapshot?,
                           primaryModel: String?, quarantined: Set<String>, reserves: AccountReserves,
                           spendReserve: Bool, now: Date, dir: URL = conversationPinDir,
                           homeOnDisk: (String, String) -> Bool = { accountHomeExists($0, provider: $1) }) -> ConversationPinChoice? {
    guard provider.id == "claude", isTranscriptSessionID(conversation), let snapshot else { return nil }
    let pin = conversationPinLoad(dir: dir.path, provider: provider.id, cwd: cwd, conversation: conversation)
    if pin.status == "unreadable" {
        return .dropped("The saved account pin for this conversation could not be read; choosing an account as usual.")
    }
    guard pin.status == "found" else { return nil }
    let row = snapshot.accounts.first(where: { $0.id == pin.account && $0.provider == provider.id })
    let stateFile = row?.launchHome.map(claudeStatePath)
    let verdict = conversationPinJudge(
        dir: dir.path, provider: provider.id, cwd: cwd, conversation: conversation, inSnapshot: row != nil,
        homeOnDisk: row != nil || homeOnDisk(pin.account, provider.id),
        signedOut: row != nil && row?.launchHome == nil, stateFile: stateFile)
    let label = row?.label ?? pin.account
    let keep = "Your pin is saved."
    switch verdict {
    case "use":
        guard let row, row.launchHome != nil else { return nil }
        if quarantined.contains(row.id) {
            return .refusal("\(label) hit its limit a moment ago. \(keep) Try again shortly or choose an account explicitly.")
        }
        if !spendReserve, let text = namedReserveRefusal(row, primaryModel: primaryModel, reserves: reserves, now: now) {
            return .refusal("\(text) (your pin is saved)")
        }
        return .account(row)
    case "signed_out":
        return .refusal("\(label) is signed out. \(keep) Renew its login or choose an account explicitly.")
    case "unlisted":
        return .refusal("\(label) is not in Tally's account list right now. \(keep) Open Tally or choose an account explicitly.")
    case "gone", "displaced":
        return .dropped("The account this conversation was pinned to is no longer there, so its pin was dropped.")
    default:
        return nil
    }
}

/// The pin written before a move for the conversation the window then held is taken back when the move
/// carried another one (a fork, an empty window, a `/clear`): the original must not stay pinned to an
/// account it never went to. Rust decides (`withdraw_if_not_carried`): it puts back the pin that stood
/// before `write` and leaves a pin somebody wrote since; an unknown `after` keeps it.
func withdrawUncarriedPin(_ keeping: PinKeeping?, write: FfiHandoffPinWrite?, after: String?, openedOther: Bool) {
    guard let keeping, let write else { return }
    let reason = conversationPinWithdrawIfNotCarried(dir: keeping.dir.path, write: write, after: after,
                                                     openedOther: openedOther)
    if !reason.isEmpty { warn("could not withdraw the account pin of the conversation this move left behind: \(reason)") }
}

// A conversation relaunched goes back to the account it last RAN on (jettoai/tally#29, package C1).
//
// The relaunch used to rank the fleet first and only then look for the account a conversation had
// been on, through a pointer with ONE slot per directory: a second conversation in the same
// directory overwrote it, and the ranking's pick (the roomiest account) won (a restarted supervisor
// put a conversation that had been on FP on GM). The Rust store (rust/crates/core/src/accounts/
// conversation_last_ran.rs) keeps one record per conversation and owns the order of the layers; this
// file is what the launcher and the supervisor hand to it.
//
// WRITTEN ONLY BY EVIDENCE. The supervisor records a conversation when the status line of the child
// it runs (checked against that child's pid and start time, `adoptReportedTranscript`) says it is
// writing it. A spawn that succeeded and a transcript picked by modification time are not evidence.
// The record carries the child's kernel start time as its generation, so a report from an older child
// that arrives late cannot take the conversation back.
//
// NOT A PIN. A pin is the person's choice and outranks the quota rules; this is where the
// conversation was seen, so a cap, a project pin and a hand pin all outrank it.

/// Where a resumed conversation last ran, as the launch decision takes it: the account, a refusal
/// that stops the launch (the conversation's own account cannot take it now), or a note that the
/// record does not apply and the pick goes on. nil: nothing kept, or a layer above decided.
func lastRanChoice(provider: Provider, conversation: String?, cwd: String, higher: String, snapshot: Snapshot?,
                   primaryModel: String?, quarantined: Set<String>, reserves: AccountReserves,
                   spendReserve: Bool, now: Date, dir: URL = conversationPinDir,
                   homeOnDisk: (String, String) -> Bool = { accountHomeExists($0, provider: $1) }) -> ConversationPinChoice? {
    guard provider.id == "claude", let conversation, isTranscriptSessionID(conversation), let snapshot else { return nil }
    let kept = conversationLastRanLoad(dir: dir.path, provider: provider.id, cwd: cwd, conversation: conversation)
    if kept.status == "unreadable" {
        return .dropped("The record of where this conversation last ran could not be read; choosing an account as usual.")
    }
    guard kept.status == "found" else { return nil }
    let row = snapshot.accounts.first(where: { $0.id == kept.account && $0.provider == provider.id })
    let label = row?.label ?? kept.account
    let eligibility = row.map { rowEligibility($0, in: snapshot) }
        ?? revokedReason(id: kept.account, home: nil, in: snapshot) ?? .eligible
    // Out of room for this launch, by the same measure the pick applies to its own field.
    let capped = row.map { row in
        !(pickField(providerID: provider.id, in: snapshot, primaryModel: primaryModel, excluding: quarantined)
            .contains(where: { $0.id == row.id })
            && !accountIsSpent(row, primaryModel: primaryModel, reserves: reserves, now: now)
            && (spendReserve || aboveReserve(row, primaryModel: primaryModel, reserves: reserves, now: now)))
    } ?? false
    let choice = conversationLastRanChoose(
        dir: dir.path, provider: provider.id, cwd: cwd, conversation: conversation, higher: higher,
        inSnapshot: row != nil, homeOnDisk: row != nil || homeOnDisk(kept.account, provider.id),
        signedOut: row != nil && row?.launchHome == nil, eligibility: eligibility, capped: capped,
        stateFile: row?.launchHome.map(claudeStatePath))
    let hint = "Name an account with --account to start it somewhere else."
    switch choice.kind {
    case "account":
        guard let row, row.launchHome != nil else { return nil }
        return .account(row)
    case "refused":
        let text = choice.reason == "unlisted"
            ? "\(label) is not in Tally's account list right now"
            : revocationText(label: label, reason: accountEligibilityParse(word: choice.reason))
        return .refusal("This conversation last ran on \(label), and it cannot start there: \(text). \(hint)")
    case "dropped":
        return .dropped("The account this conversation last ran on is no longer there; choosing an account as usual.")
    case "capped":
        return .dropped("\(label), where this conversation last ran, is out of room right now; choosing an account as usual.")
    default:
        return nil
    }
}

/// Keeps the record of the conversation a supervisor's child is writing, writing only when the
/// evidence is new: the same child on the same account re-announcing itself every tick costs nothing.
struct LastRanWriter: Codable {
    private var done: String?

    mutating func sync(provider: String, conversation: String?, account: Snapshot.Account, child: ProcessStamp?,
                       cwd: String, dir: URL = conversationPinDir) {
        guard provider == "claude", let conversation, let child, child.startedAt > 0 else { return }
        let key = "\(conversation)|\(account.id)|\(child.startedAt)"
        guard key != done else { return }
        done = key
        let stateFile = account.launchHome.map(claudeStatePath)
        let result = conversationLastRanRecord(dir: dir.path, provider: provider, cwd: cwd, conversation: conversation,
                                               account: account.id, stateFile: stateFile, generation: UInt64(child.startedAt))
        if result.hasPrefix("error") { warn("could not remember which account this conversation runs on (\(result))") }
    }
}

// MARK: - Taking over what a dead supervisor left (jettoai/tally#29, package C2)

/// A `tally switch` or `tally model` request is a file named for the supervisor that should read it.
/// When that supervisor is gone before it did, the window that resumes the same full conversation
/// takes it over, before its first child, so the child already runs on the requested account and
/// model. The rules and the store are Rust (terminal-host `restart_request.rs`); this applies what
/// comes back and tells the store around the first spawn.
let restartTallyDir = supervisorStateDir.deletingLastPathComponent().path
nonisolated(unsafe) var heldRestartClaims: [String] = []

/// The first child is about to be spawned: from here a claimant that dies leaves an outcome nobody can judge.
func beginRestartSpawn() {
    guard !heldRestartClaims.isEmpty, let start = restartClaimantStart() else { return }
    for id in heldRestartClaims { _ = restartRequestBegin(tallyDir: restartTallyDir, id: id, pid: UInt32(getpid()), start: start) }
}

/// The first child started (or could not): record it, then the source files go.
func finishRestartSpawn(spawned: Bool) {
    guard !heldRestartClaims.isEmpty, let start = restartClaimantStart() else { return }
    for id in heldRestartClaims { _ = restartRequestFinish(tallyDir: restartTallyDir, id: id, pid: UInt32(getpid()), start: start, spawned: spawned) }
    heldRestartClaims = []
}

/// The sweep of requests of dead supervisors leaves one that names a conversation and is under seven days old.
func restartSlotKept(_ file: URL, kind: String?) -> Bool {
    guard let kind, let body = try? String(contentsOf: file, encoding: .utf8) else { return false }
    return restartRequestKeeps(kind: kind, body: body, nowMs: UInt64(Date().timeIntervalSince1970 * 1000))
}

/// This process's kernel start time as the store spells it (the same value as `sendAddressStart`).
func restartClaimantStart() -> String? {
    processIdentity(getpid()).map { String($0.startedAt) }
}

extension TranscriptWatcher {
    /// The conversation a switch request's pin is keyed by: the one this watcher is on, else the one
    /// the request names. A child still on the bare picker has chosen nothing, so a name the watcher
    /// did not verify is not a key (jettoai/tally#30), and neither is a file the watcher only guessed
    /// by its mtime (`sessionID(for:)`). The raw request is NOT a fallback: a name the watcher has not
    /// adopted (`adoptRequestedTranscript` checked it against its file and the other holders) is no key.
    func pinConversation(requested: String?) -> String? {
        sessionID(for: "pin")
    }
}
