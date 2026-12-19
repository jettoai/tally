import Darwin
import Foundation

// THE SELF-UPDATE SLOT LEDGER UNDER REAL CONTENTION (TallyCLI/SelfUpdatePacing.swift, B-5850):
// separate processes racing one lock file in a temporary directory, some of them killed mid-race.
// Arguments: the claimer binary and how many of them to start.

var failures = 0
func check(_ name: String, _ condition: Bool) {
    print("\(condition ? "PASS" : "FAIL"): \(name)")
    if !condition { failures += 1 }
}

let claimer = URL(fileURLWithPath: CommandLine.arguments[1])
let count = Int(CommandLine.arguments[2])!
let dir = FileManager.default.temporaryDirectory
    .appendingPathComponent("tally-pacing-processes-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

func start(_ mode: String) -> (process: Process, output: Pipe) {
    let process = Process()
    let output = Pipe()
    process.executableURL = claimer
    process.arguments = [mode, dir.path]
    process.standardOutput = output
    try! process.run()
    return (process, output)
}

// A process killed while it holds the lock blocks nobody: the kernel drops the lock with it.
let holder = start("hold")
let said = String(decoding: holder.output.fileHandleForReading.availableData, as: UTF8.self)
let config = SelfUpdatePacingConfig(batch: 4, interval: 3)
check("processes: a lock another process holds is busy",
      said.hasPrefix("held")
          && claimSelfUpdateSlot(dir: dir, now: Date(), pid: "1", target: "2.0", config: config) == .busy)
kill(holder.process.processIdentifier, SIGKILL)
holder.process.waitUntilExit()
// An interval in the past, so this probe's own claim does not count against the race below.
check("processes: …and free the moment that process is killed",
      claimSelfUpdateSlot(dir: dir, now: Date().addingTimeInterval(-10), pid: "1", target: "2.0",
                          config: config) == .granted(1))

let began = Date()
let racers = (0 ..< count).map { _ in start("claim") }
var victims: [Int32] = []
if count > 20 {
    Thread.sleep(forTimeInterval: 1.5)
    for racer in racers.filter({ $0.process.isRunning }).suffix(3) {
        victims.append(racer.process.processIdentifier)
        kill(racer.process.processIdentifier, SIGKILL)
    }
}
var grants: [Double] = []
var survivorsGranted = 0
for racer in racers {
    racer.process.waitUntilExit()
    let output = String(decoding: racer.output.fileHandleForReading.readDataToEndOfFile(),
                        as: UTF8.self)
    guard let at = Double(output.trimmingCharacters(in: .whitespacesAndNewlines)) else { continue }
    grants.append(at)
    if !victims.contains(racer.process.processIdentifier),
       racer.process.terminationStatus == 0 { survivorsGranted += 1 }
}
let peak = grants.map { start in grants.filter { $0 >= start && $0 - start <= 3 }.count }.max() ?? 0
print("processes: \(count) started, \(victims.count) killed, \(grants.count) granted, "
    + "peak \(peak) in any closed 3 s, \(Int(Date().timeIntervalSince(began))) s")
if count > 20 { check("processes: three were killed mid-race", victims.count == 3) }
check("processes: every one left alive got a slot", survivorsGranted == count - victims.count)
check("processes: no closed 3 s span holds more than 4 grants", peak >= 1 && peak <= 4)

try? FileManager.default.removeItem(at: dir)
if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}
print("all self-update pacing process checks passed (\(count))")
