import Foundation

// The model the status line last drew for, reported to the supervisor (B-5881).
//
// WHY THIS EXISTS. `observedModel` only moves when the transcript gains an assistant event, and `/model`
// writes two local-command events and no assistant one, so after a switch `tally status --json` kept
// the old model until the session's NEXT turn (measured 2026-12-01: 66 s idle, 69 s after a busy turn
// ended, no upper bound). Claude Code re-runs the status line the moment a switch lands (measured: same
// second) and hands it `model.id`, which is exactly the value the transcript will later carry. So the
// status line reports it through the channel `TranscriptIdentity.swift` already built for the
// conversation id, and the inventory prefers it while its author is still the child it is running.
//
// `observedModel` and `TranscriptWatcher.lastModel` are untouched on purpose: the degradation and
// rescue logic reads them as "what the server actually served", and this is "what the session selected".

/// Registered in `supervisorStateSuffixes` so a dead supervisor's copy is swept with the rest.
let statuslineModelSuffix = ".model"

func statuslineModelFile(pid: String, dir: URL = supervisorStateDir) -> URL {
    dir.appendingPathComponent(pid + statuslineModelSuffix)
}

/// What one render reported, and the Claude Code that drew it. The stamp is what keeps a report left
/// by a previous child from being read as the current one (the same rule `TranscriptIdentity` states).
struct StatuslineModel: Equatable {
    let id: String
    let claudeCode: ProcessStamp
}

/// The same guard the transcript reader applies to `message.model` (TranscriptWatcherScan.swift), plus
/// no whitespace so the one-line-per-field file cannot be split by its own value.
func isStatuslineModelID(_ id: String?) -> Bool {
    guard let id, id.hasPrefix("claude") else { return false }
    return !id.contains { $0.isWhitespace }
}

/// Same layout as `.transcript`: id, reporting pid, its start time. Anything unparseable is NO report.
func parseStatuslineModel(_ raw: String) -> StatuslineModel? {
    let lines = raw.split(separator: "\n", omittingEmptySubsequences: false)
        .map { $0.trimmingCharacters(in: .whitespaces) }
    guard let id = lines.first, isStatuslineModelID(id),
          let pid = lines.dropFirst().first.flatMap({ pid_t($0) }), pid > 0,
          let started = lines.dropFirst(2).first.flatMap({ Int64($0) }), started > 0
    else { return nil }
    return StatuslineModel(id: id, claudeCode: ProcessStamp(pid: pid, startedAt: started))
}

func readStatuslineModel(pid: String, dir: URL = supervisorStateDir) -> StatuslineModel? {
    guard let raw = try? String(contentsOf: statuslineModelFile(pid: pid, dir: dir),
                                encoding: .utf8) else { return nil }
    return parseStatuslineModel(raw)
}

func clearStatuslineModel(pid: String, dir: URL = supervisorStateDir) {
    try? FileManager.default.removeItem(at: statuslineModelFile(pid: pid, dir: dir))
}

/// Whether publishing `modelID` would change what is on disk, asked before the render pays for the
/// corroboration walk. A render with no usable id "changes nothing" only when there is no file.
func statuslineModelUnchanged(_ modelID: String?, claudeCode: ProcessStamp, pid: String,
                              dir: URL = supervisorStateDir) -> Bool {
    let stored = readStatuslineModel(pid: pid, dir: dir)
    guard let modelID, isStatuslineModelID(modelID) else { return stored == nil }
    return stored == StatuslineModel(id: modelID, claudeCode: claudeCode)
}

/// Publish this render's model under the supervisor `key` it was corroborated for. A render with no
/// usable id REMOVES the file: the previous value must not stand in for the current one.
func publishStatuslineModel(_ modelID: String?, claudeCode: ProcessStamp, key: String,
                            dir: URL = supervisorStateDir) {
    guard let modelID, isStatuslineModelID(modelID) else {
        clearStatuslineModel(pid: key, dir: dir)
        return
    }
    guard readStatuslineModel(pid: key, dir: dir) != StatuslineModel(id: modelID, claudeCode: claudeCode)
    else { return }
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try? "\(modelID)\n\(claudeCode.pid)\n\(claudeCode.startedAt)\n"
        .write(to: statuslineModelFile(pid: key, dir: dir), atomically: true, encoding: .utf8)
}

/// The model to show for a session: the status line's own report when its author is the child the
/// supervisor is running right now, else nil so the caller falls back to what the transcript saw.
func reportedStatuslineModel(pid: String, child: ProcessStamp?, dir: URL = supervisorStateDir) -> String? {
    guard let child, let report = readStatuslineModel(pid: pid, dir: dir),
          report.claudeCode == child else { return nil }
    return report.id
}
