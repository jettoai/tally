import Foundation
import Observation

/// What the Launch page's idle-sleep block shows and writes: `~/.tally/idle-sleep.json`, re-read
/// whenever the page appears so an edit made by hand (or by another build) is what the controls say.
/// The file is shared with programs this app cannot lock, so an edit is never "write what I believe":
/// it replaces one key of the bytes just read, and only if the file still holds exactly those bytes.
@MainActor
@Observable
final class IdleSleepStore {
    static let shared = IdleSleepStore()

    private(set) var config: IdleSleepConfig
    @ObservationIgnored private var confirmed: IdleSleepConfig  // the last reading of the file itself
    @ObservationIgnored private let url: URL
    @ObservationIgnored private let file: IdleSleepFile
    @ObservationIgnored private var issued = 0  // numbers every request so a late report can be told from the newest
    @ObservationIgnored private var reported = 0  // every request reports once, the stale ones too
    private nonisolated static let writer = DispatchQueue(label: "ai.jetto.tally.idleSleep.save", qos: .utility)

    /// What one request ended on: the file's content, or no reading at all (the lock was not had).
    enum Outcome: Equatable, Sendable {
        case file(IdleSleepConfig)
        case noReading
    }

    init(url: URL = IdleSleepConfig.fileURL, file: IdleSleepFile = .live) {
        self.url = url
        self.file = file
        let initial = IdleSleepConfig.read(from: url)
        config = initial
        confirmed = initial
    }

    /// Reads on the writer queue too, so the result lands after any write already queued.
    func reload() { enqueue(nil) }

    /// One change to one key. The screen shows the optimistic value at once and ends on what the
    /// file really holds (or, when the file could not be read, on the last reading). A demo capture
    /// never touches the real file.
    func update(_ edit: IdleSleepEdit) {
        guard !DemoUsage.isActive else { return }
        config.apply(edit)
        enqueue(edit)
    }

    /// True once every request made so far has reported (a test waits on this instead of a pause).
    var isSettled: Bool { reported >= issued }

    /// Only the newest request's result reaches the screen: an older one is a stale file reading.
    func report(_ seq: Int, _ outcome: Outcome) {
        reported += 1
        guard seq == issued else { return }
        switch outcome {
        case .file(let actual): confirmed = actual; config = actual
        case .noReading: config = confirmed
        }
    }

    private func enqueue(_ edit: IdleSleepEdit?) {
        issued += 1
        let seq = issued
        let (url, file) = (url, file)
        // Serial so a quick second edit lands last; the write stays off the main thread.
        Self.writer.async { [weak self] in
            let outcome = Self.settle(edit, at: url, file: file)
            Task { @MainActor in self?.report(seq, outcome) }
        }
    }

    private nonisolated static let attempts = 4

    /// Read, then swap the one key in only if the file still holds what was read. A lost swap wrote
    /// nothing, so retrying (or giving up) can never put back a value someone else changed; each
    /// retry rebuilds the edit on the bytes that beat it. Turning on is not retried: the click was
    /// made on a file that is no longer the file, so the screen goes to what the file says now.
    nonisolated static func settle(_ edit: IdleSleepEdit?, at url: URL, file: IdleSleepFile) -> Outcome {
        let path = url.path
        if edit != nil {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        guard var seen = file.read(path) else { return .noReading }
        guard let edit else { return .file(IdleSleepConfig.parse(seen)) }
        for attempt in 0..<attempts {
            if attempt > 0, edit.arms { break }
            guard let next = IdleSleepConfig.patching(seen, with: edit) else { break }
            let result = file.swap(path, seen, next)
            if result.swapped { return .file(IdleSleepConfig.parse(next)) }
            guard let current = result.current else { return .noReading }
            seen = current
        }
        return .file(IdleSleepConfig.parse(seen))
    }
}
