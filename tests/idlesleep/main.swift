import Foundation

// Assertion harness for what the Launch page reads from and writes to ~/.tally/idle-sleep.json
// (IdleSleepConfig, IdleSleepStore) over the real Rust swap (rust/crates/core/src/shared_file.rs,
// linked as libtally_ffi). The key names and the defaults are the contract with the supervisors'
// reader (TallyCLI/IdleSleepSettings.swift), so they are asserted as literals here. An outside write
// is made inside `IdleSleepFile.swap`, after the store's read and before the real swap runs.

var failures = 0
func expect(_ condition: Bool, _ name: String) {
    if condition { print("PASS \(name)") } else { failures += 1; print("FAIL \(name)") }
}

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("idlesleep-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let file = dir.appendingPathComponent("idle-sleep.json")
func put(_ text: String) { try? text.write(to: file, atomically: true, encoding: .utf8) }
/// A file of the four keys, written the way a hand edit or another program would (replace, atomic).
func fixture(_ c: IdleSleepConfig, at url: URL) {
    let object: [String: Any] = ["enabled": c.enabled, "lineHours": c.lineHours, "mainHours": c.mainHours, "excludePM": c.excludePM]
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted]) else { return }
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? data.write(to: url, options: .atomic)
}
func json(_ url: URL) -> [String: Any] {
    ((try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] ?? [:]
}
let defaults = IdleSleepConfig(enabled: false, lineHours: 12, mainHours: 24, excludePM: true)

// MARK: what a missing or unreadable file means

expect(IdleSleepConfig().enabled == false && IdleSleepConfig().lineHours == 12
       && IdleSleepConfig().mainHours == 24 && IdleSleepConfig().excludePM == true,
       "the defaults are shadow mode, 12 and 24 hours, PM window excluded")
expect(IdleSleepConfig.read(from: file) == defaults, "a missing file reads as the defaults")
put("not json at all")
expect(IdleSleepConfig.read(from: file) == defaults, "a file that is not JSON reads as the defaults")
put("[1, 2, 3]")
expect(IdleSleepConfig.read(from: file) == defaults, "JSON that is not an object reads as the defaults")
put("{}")
expect(IdleSleepConfig.read(from: file) == defaults, "an empty object reads as the defaults")

// MARK: a bad key is the default for that key, and the good keys around it still count

put(#"{"enabled": 1, "lineHours": "6", "mainHours": 48, "excludePM": "no"}"#)
let mixed = IdleSleepConfig.read(from: file)
expect(mixed.enabled == false && mixed.lineHours == 12 && mixed.excludePM == true,
       "a number is not a bool and a string is not hours: each bad key falls back alone")
expect(mixed.mainHours == 48, "…and the valid key beside them is kept")
put(#"{"enabled": true, "lineHours": true, "mainHours": null}"#)
let flags = IdleSleepConfig.read(from: file)
expect(flags.enabled == true && flags.lineHours == 12 && flags.mainHours == 24,
       "a bool is not hours and null is a missing key")

// MARK: hours are clamped to 1...168, never refused

put(#"{"lineHours": 0, "mainHours": 9999}"#)
expect(IdleSleepConfig.read(from: file).lineHours == 1 && IdleSleepConfig.read(from: file).mainHours == 168,
       "0 hours reads as 1 and 9999 reads as 168")
put(#"{"lineHours": -5, "mainHours": 168}"#)
expect(IdleSleepConfig.read(from: file).lineHours == 1 && IdleSleepConfig.read(from: file).mainHours == 168,
       "a negative count reads as 1 and the top of the range is kept")
put(#"{"lineHours": 5.6, "mainHours": 30.4}"#)
expect(IdleSleepConfig.read(from: file).lineHours == 6 && IdleSleepConfig.read(from: file).mainHours == 30,
       "a fraction shows as the nearest hour")
expect(IdleSleepConfig.hoursRange == 1...168, "the range is the contract's 1 to 168")

// MARK: editing one key of the bytes that were read

let base = Data(#"{"enabled":true,"lineHours":6,"mainHours":72,"excludePM":false,"x":[1,2]}"#.utf8)
func patched(_ edit: IdleSleepEdit, _ from: Data = base) -> [String: Any] {
    IdleSleepConfig.patching(from, with: edit).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] ?? [:]
}
let one = patched(.excludePM(true))
expect(Set(one.keys) == ["enabled", "lineHours", "mainHours", "excludePM", "x"]
       && one["excludePM"] as? Bool == true && one["enabled"] as? Bool == true
       && one["lineHours"] as? Int == 6 && one["mainHours"] as? Int == 72 && (one["x"] as? [Int]) == [1, 2],
       "an edit replaces its one key; the other keys, a key this build does not know included, keep their values")
expect(patched(.lineHours(5_000))["lineHours"] as? Int == 168 && patched(.mainHours(-3))["mainHours"] as? Int == 1,
       "the edited hour count is clamped on the way out")
expect(patched(.enabled(false), Data("not json".utf8)).keys.sorted() == ["enabled"]
       && patched(.mainHours(72), Data()).keys.sorted() == ["mainHours"],
       "a file that is not an object becomes just the edited key: the rest is the default, as the supervisors read it")
var applied = IdleSleepConfig()
applied.apply(.lineHours(0)); applied.apply(.enabled(true))
expect(applied.lineHours == 1 && applied.enabled == true && applied.mainHours == 24 && applied.excludePM == true,
       "the screen's own copy of an edit clamps hours and leaves the other keys")
expect(IdleSleepEdit.enabled(true).arms && !IdleSleepEdit.enabled(false).arms && !IdleSleepEdit.mainHours(5).arms,
       "only turning on is an arming edit")
expect(IdleSleepConfig.parse(Data()) == defaults && IdleSleepConfig.parse(Data()).enabled == false,
       "T14 the gap contract: no bytes read as enabled = false (a reader that lands in the swap gap is safe)")

// MARK: the store over the real Rust swap

func pump(_ seconds: Double = 1.0) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
/// Runs the main loop until every request the store was given has reported (a lost lock takes a
/// bounded half second or more on a busy machine, so a fixed pause is a guess).
@MainActor func wait(_ store: IdleSleepStore) {
    let deadline = Date().addingTimeInterval(20)
    repeat { pump(0.05) } while !store.isSettled && Date() < deadline
}
func storeCase(_ name: String, enabled: Bool) -> URL {
    let url = dir.appendingPathComponent("\(name)/idle-sleep.json")
    fixture(IdleSleepConfig(enabled: enabled, lineHours: 12, mainHours: 24, excludePM: true), at: url)
    return url
}
func text(_ enabled: Bool, _ lineHours: Int, mainHours: Int = 24) -> Data {
    Data(#"{"enabled":\#(enabled),"lineHours":\#(lineHours),"mainHours":\#(mainHours),"excludePM":true}"#.utf8)
}

/// The live file with outside writes injected: the nth call to `swap` first replaces the file with
/// `strikes[n]` (a rename-type write), then runs the real swap.
final class Probe: @unchecked Sendable {
    var strikes: [Data]
    var calls = 0, published = 0, struck = 0
    init(_ strikes: [Data]) { self.strikes = strikes }
}
func probed(_ url: URL, _ strikes: [Data]) -> (IdleSleepFile, Probe) {
    let probe = Probe(strikes)
    let file = IdleSleepFile(read: IdleSleepFile.live.read, swap: { path, expected, replacement in
        probe.calls += 1
        if probe.struck < probe.strikes.count {
            try? probe.strikes[probe.struck].write(to: url, options: .atomic)
            probe.struck += 1
        }
        let result = IdleSleepFile.live.swap(path, expected, replacement)
        if result.swapped { probe.published += 1 }
        return result
    })
    return (file, probe)
}
func raw(_ url: URL) -> Data { (try? Data(contentsOf: url)) ?? Data() }
@MainActor func lockHeld(_ url: URL, _ body: @MainActor () -> Void) {
    let fd = open(url.path + ".lock", O_CREAT | O_WRONLY, 0o644)
    let got = flock(fd, LOCK_EX | LOCK_NB) == 0
    expect(got, "the test took the swap lock")
    body()
    flock(fd, LOCK_UN); close(fd)
}

MainActor.assumeIsolated {
    // T1 (round 1 C1) a write that cannot happen: the screen goes back to what the file says
    for lockFile in [false, true] {
        let locked = storeCase("locked\(lockFile)", enabled: true)
        let lockedDir = locked.deletingLastPathComponent().path
        if lockFile { FileManager.default.createFile(atPath: locked.path + ".lock", contents: nil) }
        let before = raw(locked)
        let store = IdleSleepStore(url: locked)
        try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: lockedDir)
        store.update(.enabled(false))
        wait(store)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir)
        expect(raw(locked) == before && IdleSleepConfig.read(from: locked).enabled == true,
               "T1 failed write (lock file \(lockFile ? "there" : "absent")): the file still says on")
        expect(store.config.enabled == true, "T1 …and the screen goes back to on, not a false off")
    }

    // T2 (round 1 C2a) another process turned it off; an hours-only edit from the open page must not turn it back on
    let external = storeCase("external", enabled: true)
    let store2 = IdleSleepStore(url: external)
    fixture(IdleSleepConfig(enabled: false, lineHours: 12, mainHours: 24, excludePM: true), at: external)
    store2.update(.mainHours(72))
    wait(store2)
    expect(IdleSleepConfig.read(from: external).enabled == false && IdleSleepConfig.read(from: external).mainHours == 72,
           "T2 hours-only edit after an outside off: the file stays off and takes the hours")
    expect(store2.config.enabled == false && store2.config.mainHours == 72, "T2 …and the screen agrees")

    // T3 (round 1 C2b) off, reload before the write lands, then an hours edit: off must survive
    let quick = storeCase("quick", enabled: true)
    let store3 = IdleSleepStore(url: quick)
    store3.update(.enabled(false))
    store3.reload()
    store3.update(.mainHours(72))
    wait(store3)
    expect(IdleSleepConfig.read(from: quick).enabled == false && IdleSleepConfig.read(from: quick).mainHours == 72,
           "T3 off, reload, hours edit: the file ends off with the hours")
    expect(store3.config.enabled == false && store3.config.mainHours == 72, "T3 …and the screen agrees")

    // T4 (round 1 I4) a fraction and a key this build does not know survive an edit of another key
    let frac = dir.appendingPathComponent("frac/idle-sleep.json")
    try? FileManager.default.createDirectory(at: frac.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? Data(#"{"enabled":true,"lineHours":5.4,"mainHours":24,"excludePM":true,"future":"keep"}"#.utf8).write(to: frac)
    let store4 = IdleSleepStore(url: frac)
    store4.update(.excludePM(false))
    wait(store4)
    let fracJSON = json(frac)
    expect(abs((fracJSON["lineHours"] as? Double ?? 0) - 5.4) < 1e-9 && fracJSON["future"] as? String == "keep"
           && fracJSON["excludePM"] as? Bool == false && fracJSON["enabled"] as? Bool == true,
           "T4 a PM toggle leaves lineHours at 5.4 and the unknown key in place")
    expect(store4.config.lineHours == 5 && store4.config.excludePM == false, "T4 …the screen shows the nearest hour")

    // T5 (round 2 C1) a late report (older number) must not overwrite what a newer request put on screen
    let late = storeCase("late", enabled: true)
    let store5 = IdleSleepStore(url: late)
    store5.update(.enabled(false))
    for _ in 0..<200 where IdleSleepConfig.read(from: late).enabled { Thread.sleep(forTimeInterval: 0.01) }  // main thread not pumped: the report is still pending
    fixture(IdleSleepConfig(enabled: true, lineHours: 12, mainHours: 24, excludePM: true), at: late)
    store5.reload()
    wait(store5)
    expect(IdleSleepConfig.read(from: late).enabled == true && store5.config.enabled == true,
           "T5 outside on after the write, then reload: the screen shows the last read, which is the file")
    store5.report(1, .file(IdleSleepConfig(enabled: false, lineHours: 1, mainHours: 1, excludePM: false)))
    expect(store5.config.enabled == true && store5.config.mainHours == 24, "T5 a stale report is ignored")

    // T6-T9, T10, T11: an outside write lands between the store's read and the real swap, 1 to 4 times
    @MainActor func collide(_ name: String, enabled: Bool = true, _ edit: IdleSleepEdit, _ strikes: [Data]) -> (URL, IdleSleepStore, Probe) {
        let url = storeCase(name, enabled: enabled)
        let (file, probe) = probed(url, strikes)
        let store = IdleSleepStore(url: url, file: file)
        store.update(edit)
        wait(store)
        return (url, store, probe)
    }
    /// Safety, independent of how many rounds ran: the file's `enabled` is that of the last outside
    /// write that was made, and the screen is the file.
    @MainActor func invariant(_ name: String, _ url: URL, _ probe: Probe, _ store: IdleSleepStore) {
        let last = probe.strikes[probe.struck - 1]
        expect(probe.struck > 0 && IdleSleepConfig.read(from: url).enabled == IdleSleepConfig.parse(last).enabled
               && store.config == IdleSleepConfig.read(from: url),
               "\(name) invariant: the file's enabled is the last outside write's, the screen is the file")
    }
    let c6 = collide("c6", .mainHours(72), [text(false, 13)])
    expect(IdleSleepConfig.read(from: c6.0) == IdleSleepConfig(enabled: false, lineHours: 13, mainHours: 72, excludePM: true) && c6.2.published == 1,
           "T6 outside off between read and swap: the file ends off with the outside's hours and ours")
    invariant("T6", c6.0, c6.2, c6.1)
    let c7 = collide("c7", .mainHours(72), [text(true, 13), text(true, 14), text(false, 15)])
    expect(IdleSleepConfig.read(from: c7.0) == IdleSleepConfig(enabled: false, lineHours: 15, mainHours: 72, excludePM: true) && c7.2.published == 1,
           "T7 three outside writes, the last off: the fourth round writes on the off file")
    invariant("T7", c7.0, c7.2, c7.1)
    let c8 = collide("c8", .mainHours(72), [text(true, 13), text(true, 14), text(true, 15), text(false, 16)])
    expect(raw(c8.0) == text(false, 16) && c8.2.published == 0 && c8.2.calls == 4,
           "T8 the fifth counterexample: four outside writes, the last off; the file is the fourth write byte for byte, none of ours")
    expect(c8.1.config == IdleSleepConfig(enabled: false, lineHours: 16, mainHours: 24, excludePM: true), "T8 …and the screen is the file, hours back at 24")
    invariant("T8", c8.0, c8.2, c8.1)
    let c9 = collide("c9", .mainHours(72), [text(false, 13), text(false, 14), text(false, 15), text(true, 16)])
    expect(raw(c9.0) == text(true, 16) && c9.2.published == 0, "T9 written every round, the last on: the file is the outside's, none of ours")
    invariant("T9", c9.0, c9.2, c9.1)
    let c10 = collide("c10", enabled: false, .enabled(true), [text(false, 13)])
    expect(raw(c10.0) == text(false, 13) && c10.2.published == 0 && c10.2.calls == 1 && c10.1.config.enabled == false,
           "T10 turning on is not replayed: the file and the screen stay off, one try")
    let c11 = collide("c11", .enabled(false), [text(true, 13)])
    expect(IdleSleepConfig.read(from: c11.0) == IdleSleepConfig(enabled: false, lineHours: 13, mainHours: 24, excludePM: true)
           && c11.2.published == 1 && c11.2.calls == 2, "T11 turning off is replayed on the new content")

    // T12 a trailing comma (the commonest hand-edit slip) reads as an object, as the supervisors read it
    let comma = dir.appendingPathComponent("comma/idle-sleep.json")
    try? FileManager.default.createDirectory(at: comma.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? Data(#"{"enabled": true,}"#.utf8).write(to: comma)
    let store12 = IdleSleepStore(url: comma)
    expect(store12.config.enabled == true, "T12 a file with a trailing comma reads as on")
    store12.update(.mainHours(72))
    wait(store12)
    expect(json(comma)["enabled"] as? Bool == true && IdleSleepConfig.read(from: comma).mainHours == 72 && store12.config.enabled == true,
           "T12 …and an edit keeps it on")

    // T13 a file Foundation cannot read: the edit is the default plus this change, as the screen showed
    let broken = dir.appendingPathComponent("broken/idle-sleep.json")
    try? FileManager.default.createDirectory(at: broken.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? Data("not json".utf8).write(to: broken)
    let store13 = IdleSleepStore(url: broken)
    store13.update(.mainHours(72))
    wait(store13)
    expect(IdleSleepConfig.read(from: broken) == IdleSleepConfig(enabled: false, lineHours: 12, mainHours: 72, excludePM: true)
           && json(broken).keys.sorted() == ["mainHours"] && store13.config == IdleSleepConfig.read(from: broken),
           "T13 an edit of a broken file writes just the changed key; the rest reads as the defaults")

    // a first edit creates the folder
    let fresh = dir.appendingPathComponent("fresh/.tally/idle-sleep.json")
    let store14 = IdleSleepStore(url: fresh)
    store14.update(.mainHours(72))
    wait(store14)
    expect(IdleSleepConfig.read(from: fresh).mainHours == 72, "a first edit creates the folder and the file")

    // T15 a demo capture never touches the real file
    let demoURL = dir.appendingPathComponent("demo/.tally/idle-sleep.json")
    DemoUsage.isActive = true
    let store15 = IdleSleepStore(url: demoURL)
    store15.update(.enabled(true))
    wait(store15)
    DemoUsage.isActive = false
    expect(!FileManager.default.fileExists(atPath: demoURL.deletingLastPathComponent().path) && store15.config.enabled == false,
           "T15 demo mode: nothing is created and the screen is unchanged")

    // T16 no reading (the lock was not had): the screen keeps what it had, the file is untouched
    let nr = storeCase("noreading", enabled: true)
    let before16 = raw(nr)
    nonisolated(unsafe) var swapCalls16 = 0
    let blind = IdleSleepFile(read: { _ in nil }, swap: { _, _, _ in swapCalls16 += 1; return (true, Data()) })
    let store16 = IdleSleepStore(url: nr, file: blind)
    store16.reload()
    wait(store16)
    expect(store16.config.enabled == true && store16.config.mainHours == 24, "T16 a reload that read nothing leaves the screen")
    store16.update(.enabled(false))
    wait(store16)
    expect(store16.config.enabled == true && raw(nr) == before16 && swapCalls16 == 0,
           "T16 an edit that read nothing: the screen goes back to the last reading, the file is untouched, no swap tried")
    let halfBlind = IdleSleepFile(read: IdleSleepFile.live.read, swap: { _, _, _ in (false, nil) })
    let store16b = IdleSleepStore(url: nr, file: halfBlind)
    store16b.update(.mainHours(72))
    wait(store16b)
    expect(store16b.config.mainHours == 24 && raw(nr) == before16, "T16 a swap that could not read the file back: the screen goes back, the file is untouched")
    lockHeld(nr) {
        let store16c = IdleSleepStore(url: nr)
        store16c.update(.enabled(false))
        wait(store16c)
        expect(store16c.config.enabled == true && raw(nr) == before16,
               "T16 the real lock held elsewhere: the screen stays on, the file is untouched")
    }
}

// MARK: source locks: nothing writes the whole file from the app's own copy of the four keys

func source(_ path: String) -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }
expect(!source("Tally/Core/IdleSleepConfig.swift").isEmpty && !source("Tally/Core/IdleSleepConfig.swift").contains("write(to:"),
       "no whole-struct write is left in IdleSleepConfig")
expect(!source("Tally/Stores/IdleSleepStore.swift").isEmpty && !source("Tally/Stores/IdleSleepStore.swift").contains(".write("),
       "the store never writes a file itself; the Rust swap is the only way in")

try? FileManager.default.removeItem(at: dir)
exit(failures == 0 ? 0 : 1)
