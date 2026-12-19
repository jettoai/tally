import Foundation

/// Codex SessionStart hook that hands the session's checkout NORTH_STAR.md to the model as
/// developer context. The file is read from the repository every time; nothing is copied
/// into AGENTS.md. A checkout without the file, or a directory outside git, stays silent.
enum HarnessNorthStar {
    static let fileName = "NORTH_STAR.md"
    static let sizeLimit = 262_144

    static func run(event: [String: Any], environment: [String: String]) -> HarnessHookResult {
        guard event["hook_event_name"] as? String == "SessionStart" else {
            return failure("expected a SessionStart event.")
        }
        guard let cwd = event["cwd"] as? String, cwd.hasPrefix("/") else {
            return failure("the event has no absolute cwd.")
        }
        let directory = HarnessIO.canonical(cwd)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else {
            return HarnessHookResult(code: 0, output: nil, error: "")
        }
        let git: HarnessProcessResult
        do {
            git = try HarnessProcess.run(executable: "/usr/bin/git", arguments: ["rev-parse", "--show-toplevel"],
                input: Data(), cwd: directory, environment: environment, timeout: 5)
        } catch { return failure("git could not resolve the checkout: \(error.localizedDescription)") }
        if git.failure == nil && git.code == 128 { return HarnessHookResult(code: 0, output: nil, error: "") }
        let root = String(decoding: git.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
        guard git.failure == nil, git.code == 0, root.hasPrefix("/") else {
            let detail = git.failure ?? String(decoding: git.stderr, as: UTF8.self)
                .split(separator: "\n").first.map(String.init) ?? "exit \(git.code)"
            return failure("git could not resolve the checkout: \(detail)")
        }
        let path = root + "/" + fileName
        guard HarnessIO.exists(path) else { return HarnessHookResult(code: 0, output: nil, error: "") }
        let data: Data
        do {
            guard let bytes = try HarnessIO.data(HarnessIO.canonical(path), limit: sizeLimit) else {
                return failure("\(path) exists but could not be read: the link target is missing.")
            }
            data = bytes
        } catch { return failure("\(path) exists but could not be read: \(error.localizedDescription)") }
        guard let text = context(path: path, data: data) else {
            return failure("\(path) exists but could not be read: it is not UTF-8 text.")
        }
        return HarnessHookResult(code: 0, output: ["hookSpecificOutput": [
            "hookEventName": "SessionStart", "additionalContext": text]], error: "")
    }

    /// Nil when the bytes are not UTF-8.
    static func context(path: String, data: Data) -> String? {
        guard let body = String(data: data, encoding: .utf8) else { return nil }
        return "Project north star from \(path) (SHA-256 \(HarnessIO.hash(data))), read by Tally at session start.\n"
            + "Use its current milestone and scope to judge each request. Name the milestone item a task advances, "
            + "and say so before doing work the file lists as out of scope.\n\n" + body
    }

    private static func failure(_ reason: String) -> HarnessHookResult {
        HarnessHookResult(code: 1, output: nil, error: "Tally north star: " + reason + "\n")
    }
}
