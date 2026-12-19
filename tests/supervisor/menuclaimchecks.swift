import Foundation

// Claiming our own `/model` record when the switch back drove the menu (B-4761). A menu pick leaves a
// record with no argument, so the argument cannot say whose it is; the time of the pick does.

func runMenuClaimChecks() {
    let began = launch.addingTimeInterval(605)

    func ledger(viaMenu: Bool) -> ModelGapLedger {
        var ledger = ModelGapLedger()
        ledger.observeOverloadRevert(typedAt: began, typedModel: "sonnet", confirmedAt: nil, viaMenu: viaMenu)
        return ledger
    }

    check("the claim window is the longest a pick runs plus its receipt wait",
          modelGapMenuPickWindow == sessionModelPickLimit + sessionModelReceiptWait)
    var inside = ledger(viaMenu: true)
    check("an argument-less record inside the pick's window is ours",
          inside.claimOwnCommand(commandAt: began.addingTimeInterval(12), args: nil,
                                 now: began.addingTimeInterval(13)) == began.addingTimeInterval(12)
              && inside.ownClaimedAt == began.addingTimeInterval(12) && inside.ownCommandSince == nil)
    var edge = ledger(viaMenu: true)
    check("...up to the end of the window", edge.claimOwnCommand(
        commandAt: began.addingTimeInterval(modelGapMenuPickWindow), args: "",
        now: began.addingTimeInterval(30)) == began.addingTimeInterval(modelGapMenuPickWindow))
    var late = ledger(viaMenu: true)
    check("one past the window is a person's: not claimed, and the claim stays open for the next record",
          late.claimOwnCommand(commandAt: began.addingTimeInterval(modelGapMenuPickWindow + 1), args: nil,
                               now: began.addingTimeInterval(40)) == nil
              && late.ownClaimedAt == nil && late.ownCommandSince == began)
    var before = ledger(viaMenu: true)
    check("a record older than the pick is not ours either",
          before.claimOwnCommand(commandAt: began.addingTimeInterval(-1), args: nil,
                                 now: began.addingTimeInterval(5)) == nil)
    var typedLine = ledger(viaMenu: false)
    check("B-4551 stays: after a typed line an argument-less record is a person's",
          typedLine.claimOwnCommand(commandAt: began.addingTimeInterval(5), args: nil,
                                    now: began.addingTimeInterval(6)) == nil
              && typedLine.ownCommandSince == began)
    var named = ledger(viaMenu: false)
    check("a record naming the model we typed is still ours",
          named.claimOwnCommand(commandAt: began.addingTimeInterval(5), args: "Sonnet",
                                now: began.addingTimeInterval(6)) == began.addingTimeInterval(5))
    var other = ledger(viaMenu: true)
    check("a record naming another model is a person's, menu pick or not",
          other.claimOwnCommand(commandAt: began.addingTimeInterval(5), args: "opus",
                                now: began.addingTimeInterval(6)) == nil)

    // The adoption, in the order the tick runs it: our menu pick's record is not pinned as a person's
    // choice, and the same record out of the window is.
    func records(at offset: TimeInterval) -> [String] {
        [#"{"type":"user","isSidechain":false,"timestamp":"\#(stamp(offset))","message":{"role":"user","content":"<command-name>/model</command-name>\n<command-message>model</command-message>\n<command-args></command-args>"}}"#,
         #"{"type":"user","isSidechain":false,"timestamp":"\#(stamp(offset))","message":{"role":"user","content":"<local-command-stdout>Set model to `Sonnet 5.5` for this session only</local-command-stdout>"}}"#,
         userLine(offset + 1, uuid: "u-menu", text: "go on"),
         #"{"parentUuid":"u-menu","type":"assistant","isSidechain":false,"uuid":"a-menu","timestamp":"\#(stamp(offset + 2))","message":{"model":"claude-opus-5-5"}}"#,
         userLine(offset + 3, uuid: "u-menu2", text: "and then?")]
    }
    func adopted(recordAt offset: TimeInterval) -> (adopted: Bool, pinned: String?) {
        let watcher = watcherAfterScanning(records(at: offset))
        var state = SessionModelState(sessionKey: "4250")
        var follow = FollowState(launchArgs: ["--model", "sonnet"])
        state.gap.settleOwnCommand(typedAt: began, typedModel: "sonnet", confirmedAt: nil,
                                   commandAt: watcher.lastModelCommandAt,
                                   args: watcher.lastModelCommandArgs,
                                   now: launch.addingTimeInterval(offset + 5), viaMenu: true)
        let did = adoptNativeModelChoice(state: &state, follow: &follow, watcher: watcher,
                                         primaryModel: "sonnet", launchArgs: ["--model", "sonnet"],
                                         now: launch.addingTimeInterval(offset + 5), log: testAuditLog)
        return (did, state.pin.model)
    }
    let ours = adopted(recordAt: 610)
    check("our own menu pick is not adopted as a person's choice",
          !ours.adopted && ours.pinned == nil)
    let theirs = adopted(recordAt: 640)
    check("the same record a minute later is a person's, and the adoption pins it",
          theirs.adopted && theirs.pinned == "claude-opus-5-5")
}
