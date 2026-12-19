import Foundation

// WHICH `/model` RESULT IS THIS PICK'S, read off the transcript rather than the screen (B-5943).
// A tmux capture is a fixed-height window with no line numbers, and `/model` output repeats itself,
// so two screens cannot always say whether a confirmation was printed by this pick
// (`modelMenuNewReceipt` names the cases). The transcript is append-only: its size taken before
// `/model` is typed is an absolute position, and a `/model` record past it is this pick's.
//
// ONLY THREE THINGS ARE TRUSTED in what is Claude Code's internal format (AgentRoster.swift takes the
// same stance): an object with a string `uuid` that is not a sidechain, content that OPENS with the
// command tag or the stdout tag, and the `parentUuid` link from the output to its command. `type` is
// not read: on 2.1.333 a plain pick is written `type=user` with `message.content`, and one a hook
// blocked `type=system` with a top-level `content`. A substring is not enough either: request blobs
// with no `uuid` quote both tags. A release that stops writing the pair reads `.none` throughout, so
// the pick falls back to the screen and never reports a result it did not see.

enum ModelPickRecord: Equatable {
    /// No `/model` command record past the mark.
    case none
    /// The command record is in, its output record not yet.
    case pending
    /// More than one `/model` past the mark: which one is ours cannot be told.
    case several
    /// The first line of the output record, tags removed.
    case result(String)
}

private let modelCommandTag = "<command-name>/model</command-name>"
private let commandStdoutTag = "<local-command-stdout>"
private let commandStdoutEnd = "</local-command-stdout>"

/// What `added`, the transcript's text past the mark, says about the pick. Only lines that end in a
/// newline are read: the last one may still be being written.
func modelPickRecord(added: String) -> ModelPickRecord {
    var commands: [String] = []
    var outputs: [(parent: String, text: Substring)] = []
    for line in added.components(separatedBy: "\n").dropLast()
    where line.contains(modelCommandTag) || line.contains(commandStdoutTag) {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              let uuid = object["uuid"] as? String, object["isSidechain"] as? Bool != true,
              let content = recordContent(object)?.drop(while: \.isWhitespace) else { continue }
        if content.hasPrefix(modelCommandTag) {
            commands.append(uuid)
        } else if content.hasPrefix(commandStdoutTag), let parent = object["parentUuid"] as? String {
            outputs.append((parent, content.dropFirst(commandStdoutTag.count)))
        }
    }
    guard let command = commands.first else { return .none }
    guard commands.count == 1 else { return .several }
    guard let output = outputs.first(where: { $0.parent == command }) else { return .pending }
    var first = output.text.prefix { $0 != "\n" }
    if first.hasSuffix(commandStdoutEnd) { first = first.dropLast(commandStdoutEnd.count) }
    return .result(first.trimmingCharacters(in: .whitespaces))
}

/// A record's text: the top-level `content` (a system record) or `message.content` (a user record),
/// a string or an array of text parts.
private func recordContent(_ object: [String: Any]) -> String? {
    let content = object["content"] ?? (object["message"] as? [String: Any])?["content"]
    if let text = content as? String { return text }
    guard let parts = content as? [[String: Any]] else { return nil }
    return parts.compactMap { $0["text"] as? String }.joined()
}

/// The confirmation in a result line, or nil for a refusal or a cancel. The screen's own rule
/// (`modelMenuReceipts`), so the two reads cannot disagree on what a confirmation is.
func modelPickReceipt(_ result: String) -> String? {
    modelMenuReceipts(result).first
}

/// The most a pick reads past its mark. A pick writes two short records; more than this is somebody
/// else's work, and reads as `.none` so the screen decides.
let modelPickRecordReadLimit = 1 << 20

/// The production `record` of a pick, or nil when there is no transcript to read. The mark is taken
/// HERE, so this is called before `/model` is typed.
func modelPickRecordReader(transcript: URL?) -> (() -> ModelPickRecord?)? {
    guard let transcript,
          let size = (try? FileManager.default.attributesOfItem(atPath: transcript.path))?[.size] as? NSNumber
    else { return nil }
    let mark = size.uint64Value
    return {
        guard let handle = try? FileHandle(forReadingFrom: transcript) else { return nil }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: mark)) != nil else { return nil }
        let data = (try? handle.read(upToCount: modelPickRecordReadLimit + 1)) ?? Data()
        guard data.count <= modelPickRecordReadLimit else { return ModelPickRecord.none }
        return modelPickRecord(added: String(decoding: data, as: UTF8.self))
    }
}
