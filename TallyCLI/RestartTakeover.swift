import Foundation

// Taking over what a dead supervisor left for a conversation (jettoai/tally#29, package C2): the claim and
// what is applied from it. The state and the begin/finish calls around the first spawn are in ConversationPin.swift.

/// Claim the requests left for the full conversation `args` resumes (never a fork, never a window
/// another supervisor holds) and apply them: a named switch becomes the conversation's pin, `--auto`
/// drops it, a model request becomes the launch's model pin.
func takeOverRestartRequests(provider: Provider, args: [String], snapshot: Snapshot?, intent: inout LaunchIntent) {
    let cwd = FileManager.default.currentDirectoryPath
    guard let id = terminalHostLockConversation(provider: provider.id, handoff: true, args: args),
          conversationHolders(in: cwd)[id] == nil, let start = restartClaimantStart() else { return }
    let claimed = restartRequestClaim(tallyDir: restartTallyDir, pinsDir: conversationPinDir.path, provider: provider.id,
                                      conversation: id, cwd: cwd, pid: UInt32(getpid()), start: start,
                                      nowMs: UInt64(Date().timeIntervalSince1970 * 1000))
    for item in claimed {
        heldRestartClaims.append(item.id)
        if item.kind == "switch", let request = parseSwitchRequest(item.body) {
            let owner = item.id.split(separator: "-").dropFirst().first.map(String.init) ?? ""
            let row = snapshot?.accounts.first { $0.id == request.accountID && $0.provider == provider.id }
            if request.isUnpin {
                clearConversationPin(provider: provider.id, cwd: cwd, conversation: id)
            } else if let row {
                let keeping = PinKeeping(provider: provider.id, cwd: cwd, conversation: id, accountHome: row.launchHome,
                                         request: pinRequestKey(sessionKey: owner, epoch: request.epoch))
                if let why = keeping.persist(pin: row.id) { warn("could not apply the account switch left for this conversation: \(why)") }
            } else {
                warn("the account switch left for this conversation names an account that is not listed (\(request.accountID))")
            }
        } else if item.kind == "model", let request = parseModelRequest(item.body) {
            intent.restoredPin = request.isRelease ? nil : request.pin
        }
    }
}
