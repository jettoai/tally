import Foundation

// Where a reported conversation sits on disk. Split out of TranscriptIdentity.swift, which owns the
// rule for adopting it (`adoptReportedTranscript`).

/// Where the reported conversation is on disk, or nil to keep refusing. In order:
///
///   1. The path the report carries: the file the child says it is writing, so a second file with the
///      same id elsewhere is never mistaken for it. When it is the very file this session's own
///      project folder holds (spelled through another account's link to the same tree), the answer is
///      that folder's own spelling, so a conversation filed here binds exactly as it always has.
///   2. `<id>.jsonl` in this session's own project folder: the only home an older, three-line report
///      (no path) can mean.
///   3. `<id>.jsonl` beside the bound file, for that same older report once the conversation is filed
///      elsewhere. A `/clear` does not need this: its new file is found by the scan of the launch
///      folder (`scanCandidates`, TranscriptFork.swift).
///
/// A path from the report and a file beside the bound one must be a regular file named `<id>.jsonl`
/// exactly one folder below this account's `projects` root. BOTH SIDES ARE RESOLVED: the accounts'
/// `projects` folders can be links to one shared tree. No birth gate, for the reason
/// `adoptReportedTranscript` states.
func reportedTranscriptURL(_ report: TranscriptIdentity, watcher: TranscriptWatcher) -> URL? {
    let name = "\(report.id).jsonl"
    let here = watcher.projectDir.appendingPathComponent(name)
    let root = realpathString(watcher.projectDir.deletingLastPathComponent().path)
    func usable(_ url: URL) -> Bool {
        let real = URL(fileURLWithPath: realpathString(url.path))
        return url.lastPathComponent == name
            && real.deletingLastPathComponent().deletingLastPathComponent().path == root
            && (try? real.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
    }
    if let path = report.path, usable(URL(fileURLWithPath: path)) {
        return realpathString(path) == realpathString(here.path) ? here : URL(fileURLWithPath: path)
    }
    if FileManager.default.fileExists(atPath: here.path) { return here }
    guard let beside = watcher.file?.deletingLastPathComponent().appendingPathComponent(name),
          usable(beside) else { return nil }
    return beside
}
