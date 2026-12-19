import Darwin
import Foundation

// Where a watcher's transcript is: the first binding, the mtime guess behind it, and the
// re-check a bare resume picker gets. Split from TranscriptWatcher.swift on size; the stored
// state they read and write stays on the struct.

extension TranscriptWatcher {
    /// The transcript this child is writing: bound once, then kept pointing at the live file.
    ///
    /// `forceForkCheck` skips the cost gates below. The relaunch path uses it: the id it resumes
    /// has to be the live one, and there the check runs once rather than every 2s.
    mutating func locateFile(forceForkCheck: Bool = false) {
        if file == nil {
            bindFile()
        } else if bareResumePicker || resumedByName, !boundByEvidence, vouchedAt == nil,
                  let newest = guessCandidate(), newest != file {
            // A picker window's first guess can be a sibling's file written while the menu was still
            // open; once the person has chosen and typed, the conversation is the newest file here.
            // A resume by name is the same: its file is written only once the child does. Only an
            // unvouched guess is looked at again, and it moves as a guess (`resumeID` stays nil).
            moveTo(newest, evidence: nil)
        }
        followFork(force: forceForkCheck)
    }

    /// The first binding: a pin when the launch resumed a known id, else the mtime heuristic.
    private mutating func bindFile() {
        // A resumed handoff knows its session id, so bind `<id>.jsonl` directly: mtime guessing
        // would otherwise pick the wrong file when the directory holds a second session (a
        // sibling tab, an unrelated older conversation). A launch that was NAMED a conversation whose
        // file is not there yet binds nothing and waits: another file must never stand in for it.
        if let resumeID, resumeID != forkedFrom {
            let pinned = projectDir.appendingPathComponent("\(resumeID).jsonl")
            if FileManager.default.fileExists(atPath: pinned.path) { file = pinned }
            return
        }
        // A picker's conversation is chosen later, by a person, so the guess below is only what the
        // window is OBSERVED on (quiet, cap detection). It is never a key: `sessionID(for:)`
        // (TranscriptFork.swift) is nil until the status line or a verified request names the file,
        // so nothing is pinned, shared, published or resumed from it (jettoai/tally#30).
        file = guessCandidate()
    }

    /// The newest transcript here that this child could have written: modified since it launched and
    /// not claimed by another live session. A place to LOOK, never an identity.
    private func guessCandidate() -> URL? {
        // No prefetch, for the reason `scanCandidates` states (TranscriptFork.swift): the mtime is
        // asked for below, over the files that survive the extension filter, and this pass runs on
        // every tick of a session whose transcript does not exist yet.
        let files = (try? FileManager.default.contentsOfDirectory(
            at: projectDir, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { $0.pathExtension == "jsonl" }
            .compactMap { url -> (URL, Date)? in
                guard let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate else { return nil }
                return modified >= since.addingTimeInterval(-5) ? (url, modified) : nil
            }
            .filter {
                let id = $0.0.deletingPathExtension().lastPathComponent
                return id != forkedFrom && !isForeign(id)
            }
            .max { $0.1 < $1.1 }?.0
    }
}
