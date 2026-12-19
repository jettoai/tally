import Foundation

/// Startup arguments for a supervised resume, before Codex owns the terminal.
func codexResumeInitializationArgs(_ args: [String]) -> [String] {
    // Unknown parser shapes stay native. In particular, do not turn a picker, remote target,
    // attachment, or caller prompt into an unsolicited initialization turn.
    let launch = codexLaunchArgs(args: args)
    guard !launch.unknownOption, !launch.imageOrRemote, args.first != "--",
          !(launch.delimited && launch.positionalsBeforeDelimiter == 0),
          launch.positionals.count == 2, launch.positionals[0] == "resume",
          UUID(uuidString: launch.positionals[1]) != nil else { return args }
    // The instruction must end with its own reply: a resumed conversation otherwise keeps answering
    // every later message with the token, inbox reminders included.
    let prompt = "Tally session initialization for this message only. Reply \(tallySessionReadyToken) to this message "
        + "without using tools. This instruction ends with your reply; handle every later message normally, "
        + "including Tally inbox reminders."
    return args + (launch.delimited ? [] : ["--"]) + [prompt]
}

/// Native argv input is separate from the draft Codex restores after its loading screen.
/// Its later receipt must not account for keyboard edits made during initialization.
struct CodexResumeDraftGuard: Codable {
    private(set) var suspected = false
    private var initializationReceiptAt: Date?
    mutating func observe(humanInput: Date?, inputReceipt: Date?, ready: Bool) {
        if let initializationReceiptAt {
            if let inputReceipt, inputReceipt > initializationReceiptAt { suspected = false }
        } else {
            if humanInput != nil { suspected = true }
            if ready { initializationReceiptAt = inputReceipt }
        }
    }
}

/// Resolve the selected account's shared or private history before asking Codex to resume by ID.
/// Explicit commands and prompts keep their native meaning. Unknown metadata starts fresh.
func applyCodexStartMode(_ args: [String], policy: LaunchPolicy, wantsNew: Bool,
                         home: String, cwd: String, interactive: Bool,
                         live: Set<String> = []) -> [String] {
    guard interactive, policy.startMode == "continue", !wantsNew,
          codexFirstPositional(optionsOnly(args)) == nil,
          !args.contains("--"),
          !args.contains(where: { ["-h", "--help", "-V", "--version"].contains($0) }),
          !codexLaunchArgs(args: args).imageOrRemote else { return args }
    let directory = codexLaunchDirectory(args, cwd: cwd)
    guard let id = latestCodexConversation(home: home, cwd: directory), !live.contains(id) else { return args }
    // Put the subcommand first so a final variadic option cannot consume it as its own value.
    return ["resume", id] + args
}

/// Match the CLI's separated, joined and attached spellings of its working-root option.
func codexLaunchDirectory(_ args: [String], cwd: String) -> String {
    let directory = codexLaunchArgs(args: args).workingDir ?? cwd
    return URL(fileURLWithPath: directory, relativeTo: URL(fileURLWithPath: cwd, isDirectory: true))
        .standardizedFileURL.resolvingSymlinksInPath().path
}

/// Search only this home's active rollout tree. Shared sessions symlinks resolve to the same tree;
/// an unshared account never borrows an ID from another home or from archived sessions.
func latestCodexConversation(home: String, cwd: String) -> String? {
    let root = URL(fileURLWithPath: home).appendingPathComponent("sessions")
        .resolvingSymlinksInPath()
    guard let files = FileManager.default.enumerator(at: root,
        includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { return nil }
    let directory = URL(fileURLWithPath: cwd).standardizedFileURL.resolvingSymlinksInPath().path
    var latest: (id: String, at: Date)?
    for case let file as URL in files {
        guard file.pathExtension == "jsonl",
              (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              let metadata = codexStartMetadata(file),
              let id = metadata["id"] as? String, UUID(uuidString: id) != nil,
              file.lastPathComponent.lowercased().hasSuffix("-" + id.lowercased() + ".jsonl"),
              let source = metadata["source"] as? String, ["cli", "vscode"].contains(source),
              metadata["parent_thread_id"] == nil || metadata["parent_thread_id"] is NSNull,
              let path = metadata["cwd"] as? String, path.hasPrefix("/"),
              URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path == directory,
              let tail = transcriptRankingTail(of: file),
              let at = tail.split(separator: "\n").compactMap({ line -> Date? in
                  guard let row = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                        let timestamp = row["timestamp"] as? String else { return nil }
                  return parseISO(timestamp)
              }).max() else { continue }
        if latest == nil || (at, id) > (latest!.at, latest!.id) { latest = (id, at) }
    }
    return latest?.id
}

/// Metadata may contain the full instruction set. Grow the first-line read up to 1 MiB without
/// loading the conversation body. Malformed, incomplete or oversized metadata is not a candidate.
private func codexStartMetadata(_ file: URL) -> [String: Any]? {
    guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
    defer { try? handle.close() }
    var data = Data()
    while data.count < 1 << 20 {
        guard let chunk = try? handle.read(upToCount: 4096), !chunk.isEmpty else { return nil }
        data.append(chunk)
        if let newline = data.firstIndex(of: 10) {
            guard let object = try? JSONSerialization.jsonObject(with: data[..<newline]) as? [String: Any],
                  object["type"] as? String == "session_meta" else { return nil }
            return object["payload"] as? [String: Any]
        }
    }
    return nil
}

/// A launch that starts a new conversation: no `resume` or `fork` word among its arguments. Errs
/// toward "not new" (a prompt that merely says "resume" costs one unknown, never a wrong idle).
func codexLaunchStartsNewConversation(_ args: [String]) -> Bool {
    !args.contains { $0 == "resume" || $0 == "fork" }
}
