import Foundation

// THE SUBAGENTS' OWN TRANSCRIPTS, as input for the background roster (rust/crates/claude-state).
//
// A background Bash or Monitor a subagent starts is written to that subagent's transcript, never to the
// main one: `<conversation>/subagents/agent-<id>.jsonl` for the Agent tool, and
// `<conversation>/subagents/workflows/wf_<id>/agent-<id>.jsonl` for a Workflow fan-out. This only reads
// the new lines of those files; whether a line is the agent's own, and what it starts, is Rust's to say.
// The tree is listed only when the modification time of `subagents/`, `subagents/workflows/` or a
// `wf_*` directory moved (a new file in `wf_x/` does not move its ancestors); a known file is opened
// only when its size grew.

final class SubagentLineReader: Codable {
    init() {}
    private var directory: String?
    /// The modification time of every directory the last COMPLETE listing read, by path relative to
    /// `subagents/`. Empty after a listing that failed, so the next tick lists again.
    private var stamps: [String: Date] = [:]
    /// Agent files by path relative to `subagents/` (`agent-a.jsonl`, `workflows/wf_x/agent-b.jsonl`).
    private var files: [String] = []
    private var cursor: [String: UInt64] = [:]
    /// How many times the tree was listed, for the measurement of what this costs.
    private(set) var listings = 0

    /// The new lines (a cheap prefilter, the same words the main transcript's reader uses) of every
    /// agent file under `transcript`'s conversation, each with the agent id its file name names.
    func newLines(for transcript: URL?) -> [FfiAuthoredLine] {
        guard let transcript else { return [] }
        let dir = transcript.deletingPathExtension().appendingPathComponent("subagents")
        let fm = FileManager.default
        if directory != dir.path { directory = dir.path; stamps = [:]; files = []; cursor = [:] }
        guard modified(dir) != nil else { return [] }
        if stamps.isEmpty || stamps.contains(where: { modified(path($0.key, in: dir)) != $0.value }) { list(dir) }
        var out: [FfiAuthoredLine] = []
        for name in files {
            let url = dir.appendingPathComponent(name)
            let size = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.uint64Value ?? 0
            var offset = cursor[name] ?? (size > 8_000_000 ? size - 8_000_000 : 0)
            if size < offset { offset = 0 }
            guard size > offset, let handle = try? FileHandle(forReadingFrom: url) else { cursor[name] = offset; continue }
            defer { try? handle.close() }
            guard let data = handle.readThroughNewline(from: offset, upTo: size, piece: 4_000_000),
                  let end = data.lastIndex(of: 0x0A) else { cursor[name] = offset; continue }
            cursor[name] = offset + UInt64(end - data.startIndex + 1)
            let agent = String(url.lastPathComponent.dropFirst("agent-".count).dropLast(".jsonl".count))
            for line in String(decoding: data[data.startIndex...end], as: UTF8.self).split(separator: "\n")
            where line.contains("backgroundTaskId") || line.contains("\"taskId\"") || line.contains("async_launched") {
                out.append(FfiAuthoredLine(agentId: agent, line: String(line)))
            }
        }
        return out
    }

    private func path(_ relative: String, in dir: URL) -> URL {
        relative.isEmpty ? dir : dir.appendingPathComponent(relative)
    }

    private func modified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// Lists `subagents/`, `subagents/workflows/` and each `wf_*` under it; keeps the 256 agent files
    /// written most recently. A directory that cannot be listed leaves `stamps` empty, so the next tick
    /// lists again instead of trusting a stamp over a listing that never happened.
    private func list(_ dir: URL) {
        listings += 1
        stamps = [:]
        var complete = true
        /// The names in `relative`; its stamp is read BEFORE the listing so an entry added in between shows next tick.
        func names(_ relative: String) -> [String] {
            let url = path(relative, in: dir)
            guard let at = modified(url) else { return [] }  // absent (no `workflows/` yet) is not a failure
            guard let found = try? FileManager.default.contentsOfDirectory(atPath: url.path) else {
                complete = false
                return []
            }
            stamps[relative] = at
            return found
        }
        var agents: [String] = names("").filter(isAgentFile)
        for wf in names("workflows") where wf.hasPrefix("wf_") {
            agents += names("workflows/" + wf).filter(isAgentFile).map { "workflows/\(wf)/" + $0 }
        }
        files = agents.map { (name: $0, at: modified(dir.appendingPathComponent($0)) ?? .distantPast) }
            .sorted { $0.at != $1.at ? $0.at > $1.at : $0.name < $1.name }.prefix(256).map { $0.name }
        if !complete { stamps = [:] }
    }

    private func isAgentFile(_ name: String) -> Bool { name.hasPrefix("agent-") && name.hasSuffix(".jsonl") }
}
