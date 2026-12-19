import Foundation

// Where Claude Code keeps a config dir's non-secret state file, named the way Claude Code names it.
//
// Shared by BOTH targets rather than reimplemented in each (project.yml compiles this file into the
// CLI as well as the app): `tally add` reads it to carry folder trust to a new account, and the
// app's account cards read it for the signed-in plan and email. Two copies of one path rule fail
// silently - the wrong file either does not exist (reads as "nothing trusted yet") or is a stale
// leftover copy that happens to agree today and names the previous account tomorrow.

/// The state file (`.claude.json`) of a config dir, which is not simply "inside the config dir".
///
/// The default home is the exception: `~/.claude` keeps its state one level UP, at `~/.claude.json`,
/// while `~/.claude2` keeps it at `~/.claude2/.claude.json`.
func claudeStateFile(forConfigDir dir: URL) -> URL {
    dir.lastPathComponent == ".claude"
        ? dir.deletingLastPathComponent().appendingPathComponent(".claude.json")
        : dir.appendingPathComponent(".claude.json")
}

/// The directory name under `projects/` where Claude Code files a working directory's transcripts
/// (claude 2.1.332): every UTF-16 unit outside [A-Za-z0-9] becomes "-"; past 200 units the name is
/// cut to 200 and suffixed with "-" and the base-36 absolute value of a Java-style hash of the
/// original path. Lossy: different directories can share one name, so whoever deletes in there asks
/// `transcriptIsDeletable` first.
func claudeProjectDirName(_ path: String) -> String {
    let dash = UInt16(UInt8(ascii: "-"))
    let units = path.utf16.map { u in
        (48...57).contains(u) || (65...90).contains(u) || (97...122).contains(u) ? u : dash
    }
    guard units.count > 200 else { return String(decoding: units, as: UTF16.self) }
    var hash: Int32 = 0
    for u in path.utf16 { hash = (hash &<< 5) &- hash &+ Int32(u) }
    return String(decoding: units.prefix(200), as: UTF16.self) + "-"
        + String(abs(Int64(hash)), radix: 36)
}

/// What a transcript says about the directory it was written in.
enum TranscriptCwd: Equatable {
    /// The first record that names one.
    case found(String)
    /// Read to the end, every record understood, none names one.
    case absent
    /// Unreadable, a record that does not parse, or the scan limit ran out first.
    case undetermined
}

/// Reads line by line up to the first `cwd`. A single record can be megabytes long (a pasted
/// image), so the limit is generous, and running into it is "cannot tell", never "names none".
/// Nothing of the content is logged.
func transcriptCwd(at url: URL, scanBytes: Int = 64 << 20) -> TranscriptCwd {
    guard let file = try? FileHandle(forReadingFrom: url) else { return .undetermined }
    defer { try? file.close() }
    var line = Data()
    var scanned = 0
    var unparsed = false
    while true {
        let chunk: Data
        do {
            chunk = try file.read(upToCount: min(1 << 16, scanBytes + 1 - scanned)) ?? Data()
        } catch {
            return .undetermined
        }
        // An empty chunk is the end of the file, which also ends the last line.
        var parts = (chunk.isEmpty ? Data([0x0A]) : chunk)
            .split(separator: 0x0A, omittingEmptySubsequences: false)
        let rest = parts.removeLast()
        for part in parts {
            line.append(part)
            defer { line.removeAll(keepingCapacity: true) }
            if line.isEmpty { continue }
            guard let record = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
                unparsed = true
                continue
            }
            if let cwd = record["cwd"] as? String { return unparsed ? .undetermined : .found(cwd) }
        }
        if chunk.isEmpty { return unparsed ? .undetermined : .absent }
        line.append(rest)
        scanned += chunk.count
        if scanned > scanBytes { return .undetermined }
    }
}

/// `realpath(3)`, or the path as written when nothing is there to resolve. Not Foundation's
/// `resolvingSymlinksInPath`, which strips the /private prefix Claude Code records.
func claudeRealPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// Whether a record written in `recorded` is `owner`'s: that directory or, with `includingNested`,
/// one under it, both spellings resolved first.
func claudeCwdBelongs(_ recorded: String, to owner: String, includingNested: Bool) -> Bool {
    let (cwd, home) = (claudeRealPath(recorded), claudeRealPath(owner))
    return cwd == home || (includingNested && cwd.hasPrefix(home + "/"))
}

/// Whether a cleanup on behalf of `owner` may delete this transcript: it was written in that
/// directory (or, with `includingNested`, under it), or it provably names none. Anything that cannot
/// be told keeps the file.
func transcriptIsDeletable(_ url: URL, owner: String, includingNested: Bool = false) -> Bool {
    switch transcriptCwd(at: url) {
    case .absent: return true
    case .undetermined: return false
    case .found(let recorded):
        return claudeCwdBelongs(recorded, to: owner, includingNested: includingNested)
    }
}
