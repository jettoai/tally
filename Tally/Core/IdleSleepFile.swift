import Foundation

/// The two operations the idle-sleep store needs from `~/.tally/idle-sleep.json`, both done by the
/// Rust core (rust/crates/core/src/shared_file.rs) under one lock and with a conditional swap. A
/// test wraps `swap` to write to the file at the moment between the app's read and its swap.
/// nil means the lock was not had: nothing was read or written, and the caller keeps what it knows.
struct IdleSleepFile: Sendable {
    var read: @Sendable (String) -> Data?
    var swap: @Sendable (_ path: String, _ expected: Data, _ replacement: Data) -> (swapped: Bool, current: Data?)

    static let live = IdleSleepFile(
        read: { sharedFileRead(path: $0) },
        swap: { path, expected, replacement in
            let result = sharedFileSwap(path: path, expected: expected, replacement: replacement)
            return (result.swapped, result.current)
        })
}
