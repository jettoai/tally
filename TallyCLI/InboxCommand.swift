import Foundation

private func inboxNote(_ text: String) {
    FileHandle.standardError.write(Data(("tally inbox: " + text + "\n").utf8))
}

/// One small file per window holds the message ids its Stop reminder already showed, so the same
/// batch blocks a window once. It lives beside the provider folders, where no mailbox scan looks.
private func stopMemoryPath(_ root: String, provider: String, session: String) -> String {
    root + "/.stop-reminded/" + provider + "/" + HarnessIO.hash(Data((provider + "\n" + session).utf8)) + ".json"
}

/// `sessionStartRoster` renders the window list a SessionStart hook adds for this provider, or nil for none.
func runInbox(args: [String], sessionStartRoster: (String) -> String?) -> Int32 {
    var stopHook = false
    var readyReply = false
    do {
        let base: Set<String> = ["--provider", "--home", "--project", "--root"]
        let parsed = try HarnessArguments(args, options: base.union(["--fallback-home", "--file", "--id", "--owner",
            "--nonce", "--previous-owner", "--reason"]), switches: ["--all-homes", "--confirm-abandoned"])
        let provider = try parsed.required("--provider")
        var event: [String: Any] = [:]
        if parsed.verb == "hook" {
            try parsed.only(["--provider", "--fallback-home", "--root"])
            event = try HarnessIO.object(HarnessIO.readInput())
            guard ["SessionStart", "Stop"].contains(event["hook_event_name"] as? String ?? "") else {
                throw HarnessError("Inbox hook requires SessionStart or Stop.")
            }
            if event["hook_event_name"] as? String == "Stop" {
                stopHook = true
                if event["stop_hook_active"] as? Bool == true { return 0 }
                readyReply = (event["last_assistant_message"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) == tallySessionReadyToken
            }
        }
        let root = try parsed.path("--root", fallback: FileManager.default.homeDirectoryForCurrentUser.path + "/.tally/inbox")
        let environment = ProcessInfo.processInfo.environment
        let fallback = parsed.values["--fallback-home"] ?? HarnessArguments.home(provider)
        let home = try parsed.path("--home", fallback: environment[provider == "codex" ? "CODEX_HOME" : "CLAUDE_CONFIG_DIR"] ?? fallback)
        let project = try parsed.path("--project", fallback: event["cwd"] as? String ?? "")
        let address = try HarnessInboxAddress(provider: provider, home: home, project: project)
        var result: Any
        switch parsed.verb {
        case "list", "hook":
            if parsed.verb == "list" { try parsed.only(base, switches: ["--all-homes"]) }
            let addresses = parsed.flags.contains("--all-homes") || parsed.verb == "hook"
                ? try HarnessInbox.addresses(root, address: address) : [address]
            let session = event["session_id"] as? String ?? ""
            let memory = stopMemoryPath(root, provider: provider, session: session)
            let opening = ["startup", "resume", "clear"].contains(event["source"] as? String ?? "")
            if parsed.verb == "hook", !stopHook, !session.isEmpty, opening {
                do { try HarnessIO.replace(memory, expected: HarnessIO.data(memory), with: nil) }
                catch { inboxNote("Could not reset the Stop reminder record: \(error.localizedDescription)") }
            }
            // Only the first ready reply since this window's session start is its initialization turn; a model that
            // answers every later turn with the token must still get the reminder.
            if readyReply {
                guard !session.isEmpty else { return 0 }
                let previous = try HarnessIO.data(memory)
                var record = try previous.map(HarnessIO.object) ?? [:]
                if record["initialized"] as? Bool != true {
                    record["initialized"] = true
                    try HarnessIO.replace(memory, expected: previous, with: HarnessIO.json(record))
                    return 0
                }
            }
            // Hooks never take the lock (a busy or read-only mailbox must not stall or fail a turn).
            // A read-only sandbox may list without it too; every writing verb still needs it.
            var rows = try addresses.flatMap { address -> [[String: Any]] in
                if parsed.verb == "hook" { return try HarnessInbox.list(root, address: address, locking: false) }
                do { return try HarnessInbox.list(root, address: address) }
                catch let error as HarnessLockError where error.unwritable {
                    inboxNote("inbox lock not writable here, listed without the lock")
                    return try HarnessInbox.list(root, address: address, locking: false)
                }
            }
            if parsed.verb == "hook" {
                // Claimable now: pending, or this window's own unfinished claim (Stop reminded the same set before).
                rows = rows.filter { $0["state"] as? String == "pending" || ($0["state"] as? String == "claimed"
                    && !session.isEmpty && $0["owner"] as? String == session) }
                // Print/SDK runs are unattended and are often children of a supervised window whose marker they inherited.
                let roster = !stopHook && opening && !(environment["CLAUDE_CODE_ENTRYPOINT"] ?? "").hasPrefix("sdk-")
                    ? sessionStartRoster(provider).flatMap { $0.isEmpty ? nil : $0 } : nil
                guard !rows.isEmpty || roster != nil else { return 0 }
                var reminded = Set<String>()
                if stopHook {
                    guard !session.isEmpty else { inboxNote("Stop reminder skipped: the event has no session_id"); return 0 }
                    let ids = rows.compactMap { $0["id"] as? String }
                    let previous = try HarnessIO.data(memory)
                    reminded = Set((previous.flatMap { try? HarnessIO.object($0) }?["ids"] as? [String]) ?? [])
                    guard !Set(ids).subtracting(reminded).isEmpty else { return 0 }
                    // Record first: if the record cannot be written the Stop passes instead of repeating.
                    var next: [String: Any] = ["ids": ids.sorted(), "at": Date().timeIntervalSince1970]
                    if (previous.flatMap { try? HarnessIO.object($0) }?["initialized"] as? Bool) == true { next["initialized"] = true }
                    try HarnessIO.replace(memory, expected: previous, with: HarnessIO.json(next))
                }
                // The command claims the oldest pending message this window has not been told about yet.
                let oldest = rows.filter { $0["state"] as? String == "pending" && !reminded.contains($0["id"] as? String ?? "") }
                    .min { ($0["created_at"] as? Double ?? .infinity) < ($1["created_at"] as? Double ?? .infinity) }
                let inbox = inboxPrompt(count: UInt32(rows.count), provider: provider, root: root, project: project,
                    oldestHome: oldest?["home"] as? String, oldestId: oldest?["id"] as? String,
                    owner: session.isEmpty ? nil : session, stop: stopHook)
                let context = [rows.isEmpty ? nil : inbox, roster].compactMap { $0 }.joined(separator: "\n\n")
                result = stopHook ? ["decision": "block", "reason": context]
                    : ["hookSpecificOutput": ["hookEventName": "SessionStart", "additionalContext": context]]
            } else { result = rows }
        case "post":
            try parsed.only(base.union(["--file"]))
            guard let data = try HarnessIO.data(parsed.path("--file", fallback: ""), limit: 65_536),
                  let text = String(data: data, encoding: .utf8) else { throw HarnessError("Message file must be readable UTF-8.") }
            result = try HarnessInbox.post(root, address: address, body: text)
        case "status":
            try parsed.only(base.union(["--id"]))
            result = try HarnessInbox.status(root, address: address, id: parsed.required("--id"))
        case "claim", "read", "ack", "release":
            try parsed.only(base.union(["--id", "--owner", "--nonce"]))
            if parsed.verb == "claim", parsed.values["--nonce"] != nil { throw HarnessError("Claim creates a new nonce.") }
            result = try HarnessInbox.transition(root, address: address, id: parsed.required("--id"),
                action: parsed.verb, owner: parsed.required("--owner"), nonce: parsed.values["--nonce"])
        case "recover":
            try parsed.only(base.union(["--id", "--owner", "--previous-owner", "--reason"]), switches: ["--confirm-abandoned"])
            result = try HarnessInbox.recover(root, address: address, id: parsed.required("--id"),
                owner: parsed.required("--owner"), previousOwner: parsed.required("--previous-owner"),
                reason: parsed.required("--reason"), confirmed: parsed.flags.contains("--confirm-abandoned"))
        default: throw HarnessError("Unknown inbox command. Use list, post, claim, read, ack, release, recover, or status.")
        }
        try harnessPrint(result)
        return 0
    } catch {
        // A Stop reminder is advice, not a gate: any failure passes the turn and says why on stderr.
        if stopHook { inboxNote("Stop reminder skipped: \(error.localizedDescription)"); return 0 }
        return harnessError(error)
    }
}
