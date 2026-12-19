import Darwin
import Foundation

// One real process competing for a self-update slot, started by tests/selfupdatepacing/main.swift.
// It never starts another process.
//   claimer claim <dir>   ask every 50 ms (4 slots every 3 s), print the grant's time, exit 0
//   claimer hold <dir>    take the ledger's lock, print "held", and sit on it until killed

let arguments = CommandLine.arguments
guard arguments.count == 3 else { exit(64) }
let dir = URL(fileURLWithPath: arguments[2])
if arguments[1] == "hold" {
    let lock = open(dir.appendingPathComponent("self-update-slots.lock").path, O_CREAT | O_RDWR, 0o600)
    guard lock >= 0, flock(lock, LOCK_EX) == 0 else { exit(2) }
    print("held")
    fflush(stdout)
    sleep(60)
    exit(1)
}
let config = SelfUpdatePacingConfig(batch: 4, interval: 3)
let deadline = Date().addingTimeInterval(90)
while Date() < deadline {
    var stamp = Date.distantPast
    let outcome = claimSelfUpdateSlot(dir: dir, now: { stamp = Date(); return stamp }(),
                                      pid: String(getpid()), target: "2.0", config: config)
    if case .granted = outcome {
        print(stamp.timeIntervalSince1970)
        exit(0)
    }
    if outcome == .unavailable { exit(2) }
    usleep(50_000)
}
exit(1)
