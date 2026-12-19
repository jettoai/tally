import Foundation

// WHICH CONVERSATION A LAUNCH PICKS UP (TallyCLI/LaunchResume.swift, LastConversation.swift): the
// ranking, the filters it runs the directory through, and the reading of one transcript that feeds
// them. Split from launchchecks.swift, which asserts what the ARGS come out as, on the seam the
// source uses: this file is "which conversation", that one is "launched how".
//
// THE DEFECT BEHIND ALL OF IT. `tally claude` picked the account with the most headroom and injected
// a bare `--continue`, which claude resolves against a pointer private to that account's config
// home while the transcripts are shared between homes. The account with the most headroom is the one
// away longest, and the one away longest has the oldest pointer, so the conversation walked steadily
// backwards. Measured 2026-08-25 over this machine's history: 6 launches resumed something older
// than the newest conversation in the directory they ran in, by up to 1,624 hours.

// MARK: - Transcript fixtures
//
// Shaped from real records rather than invented: a session opens with a `mode`, a timestamped
// `queue-operation`, an `attachment` carrying the entrypoint and a `system` line, and only writes a
// `user` record when somebody types. The 15 message-less transcripts on this machine all look like
// `startupOnlyTranscript`, down to the `last-prompt` naming a leaf that is not a message - which is
// exactly what makes them unresumable.

func write(_ text: String, to url: URL) {
    try? text.write(to: url, atomically: true, encoding: .utf8)
}

/// The records every session writes before anybody types into it.
func startupLines(at stamp: String, entrypoint: String = "cli", kind: String? = nil) -> [String] {
    let sessionKind = kind.map { ",\"sessionKind\":\"\($0)\"" } ?? ""
    return [
        "{\"type\":\"mode\",\"mode\":\"default\",\"sessionId\":\"s\"}",
        "{\"type\":\"queue-operation\",\"sessionId\":\"s\",\"timestamp\":\"\(stamp)\"}",
        "{\"type\":\"attachment\",\"entrypoint\":\"\(entrypoint)\"\(sessionKind),"
            + "\"isSidechain\":false,\"timestamp\":\"\(stamp)\"}",
        "{\"type\":\"system\",\"isMeta\":true,\"isSidechain\":false,\"timestamp\":\"\(stamp)\"}",
        "{\"type\":\"last-prompt\",\"leafUuid\":\"7f4c0b1e-0000-0000-0000-000000000001\","
            + "\"sessionId\":\"s\"}",
    ]
}

/// A conversation somebody actually had: the startup records, then a turn.
func turnTranscript(at stamp: String, entrypoint: String = "cli", kind: String? = nil) -> String {
    (startupLines(at: stamp, entrypoint: entrypoint, kind: kind) + [
        "{\"type\":\"user\",\"isSidechain\":false,\"timestamp\":\"\(stamp)\","
            + "\"message\":{\"content\":\"hello\"}}",
    ]).joined(separator: "\n") + "\n"
}

/// A session opened and never typed into - a `/clear` nobody used, a window left standing.
func startupOnlyTranscript(at stamp: String, entrypoint: String = "cli") -> String {
    startupLines(at: stamp, entrypoint: entrypoint).joined(separator: "\n") + "\n"
}

// MARK: - The checks

func runConversationChecks() {
    // MARK: - The ranking
    //
    // Values rather than files, so the rule is asserted without a directory: the reading of a
    // transcript is checked on its own further down.
    func candidate(_ id: String, _ stamp: String?, resumable: Bool = true,
                   interactive: Bool = true) -> ConversationCandidate {
        ConversationCandidate(id: id, lastEventAt: stamp.flatMap(parseISO), resumable: resumable,
                              interactive: interactive)
    }
    let older = candidate("older", "2026-08-25T09:00:00.000Z")
    let newer = candidate("newer", "2026-08-25T10:00:00.000Z")

    check("with no record the newest conversation wins",
          conversationStart(recorded: nil, among: [older, newer], live: [], here: "/here") == .resume("newer"))
    check("an empty directory starts fresh",
          conversationStart(recorded: nil, among: [], live: [], here: "/here") == ConversationStart.none)

    // THE FACT CHANNEL OUTRANKS THE RANKING. What the machine watched here last is reported by the
    // process writing it; "newest file" is a guess about the same question.
    check("a record is taken even when another file is newer",
          conversationStart(recorded: "older", among: [older, newer], live: [], here: "/here") == .resume("older"))
    // …and a record naming something no longer on disk is a MISS, not an answer.
    check("a record naming nothing here falls through to the ranking",
          conversationStart(recorded: "gone", among: [older, newer], live: [], here: "/here") == .resume("newer"))

    // THE OWNER RULING, 2026-08-25: a cleared conversation must never fall back onto what came
    // before it. It cannot be resumed by id (the CLI needs the leaf chain to reach a user or
    // assistant record), so the launch starts FRESH - which lands in the same empty context.
    let clearedRecord = candidate("cleared", "2026-08-25T11:00:00.000Z", resumable: false)
    check("a recorded conversation with no turn starts fresh",
          conversationStart(recorded: "cleared", among: [older, newer, clearedRecord], live: [], here: "/here")
              == .unstarted)
    check("…and specifically does NOT step back to the one behind it",
          conversationStart(recorded: "cleared", among: [older, newer, clearedRecord], live: [], here: "/here")
              != .resume("newer"))

    // THE FALLBACK DOES NOT PICK EMPTIES EITHER, and for the opposite reason: with no record there
    // is nothing saying that empty session is where the person was, and `--resume` would fail on it.
    check("the ranking skips a conversation with no turn, however new",
          conversationStart(recorded: nil, among: [newer, clearedRecord], live: [], here: "/here")
              == .resume("newer"))
    check("a directory of nothing but empty sessions starts fresh",
          conversationStart(recorded: nil, among: [clearedRecord], live: [], here: "/here")
              == ConversationStart.none)

    // WHAT `--continue` ITSELF SKIPS, mirrored: a background agent, a `claude -p` run, an SDK
    // session. Several of each sit in ordinary project directories on this machine.
    let background = candidate("bg", "2026-08-25T12:00:00.000Z", interactive: false)
    check("the ranking skips a non-interactive session, however new",
          conversationStart(recorded: nil, among: [newer, background], live: [], here: "/here")
              == .resume("newer"))

    // A LIVE CONVERSATION IS NOT THIS LAUNCH'S TO TAKE: two processes on one transcript is how turns
    // get orphaned, and Claude Code will not refuse it for you.
    check("a live conversation is skipped and the next one taken",
          conversationStart(recorded: nil, among: [older, newer], live: ["newer"], here: "/here")
              == .resume("older"))
    check("a live RECORD is not resumed either",
          conversationStart(recorded: "newer", among: [older, newer], live: ["newer"], here: "/here")
              == .liveElsewhere)

    // ORDERING IS BY THE STAMP INSIDE THE FILE, and it is read with fractional seconds: two events
    // in one second are ordinary, and dropping the subseconds silently ties them.
    let early = candidate("early", "2026-08-25T10:00:00.100Z")
    let late = candidate("late", "2026-08-25T10:00:00.500Z")
    check("subsecond stamps decide the order",
          conversationStart(recorded: nil, among: [early, late], live: [], here: "/here") == .resume("late"))
    // A candidate nothing can be dated cannot be ranked at all.
    check("a conversation with no timestamp is never ranked",
          conversationStart(recorded: nil, among: [older, candidate("undated", nil)], live: [], here: "/here")
              == .resume("older"))
    check("…and a directory of only those starts fresh",
          conversationStart(recorded: nil, among: [candidate("undated", nil)], live: [], here: "/here")
              == ConversationStart.none)
    // A tie is broken by id rather than by whatever order the directory listed in.
    check("a tie is broken the same way every time",
          conversationStart(recorded: nil,
                            among: [candidate("bbb", "2026-08-25T10:00:00.000Z"),
                                    candidate("aaa", "2026-08-25T10:00:00.000Z")], live: [], here: "/here")
              == .resume("bbb"))

    // MARK: - Reading one transcript

    let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-conversation-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    func file(_ name: String, _ body: String) -> URL {
        let url = root.appendingPathComponent(name)
        write(body, to: url)
        return url
    }

    let hadTurn = conversationCandidate(at: file("turn.jsonl",
                                                 turnTranscript(at: "2026-08-25T10:00:00.250Z")))
    check("a transcript is named by its filename", hadTurn?.id == "turn")
    check("a conversation with a turn is resumable", hadTurn?.resumable == true)
    check("and is read as interactive", hadTurn?.interactive == true)
    check("its stamp is the newest event inside it, subseconds and all",
          hadTurn?.lastEventAt == parseISO("2026-08-25T10:00:00.250Z"))

    let empty = conversationCandidate(at: file("empty.jsonl",
                                               startupOnlyTranscript(at: "2026-08-25T10:00:00Z")))
    check("a session nobody typed into is not resumable", empty?.resumable == false)
    check("…but it is still dated, so it is still ranked against the others",
          empty?.lastEventAt == parseISO("2026-08-25T10:00:00Z"))

    // Claude Code's own cleared-to-empty marker: a `last-prompt` naming no leaf and saying so
    // explicitly. Such a conversation resumes as an empty one instead of failing, so it counts.
    let clearedBody = startupOnlyTranscript(at: "2026-08-25T10:00:00Z")
        + "{\"type\":\"last-prompt\",\"leafUuid\":null,\"explicit\":true,\"sessionId\":\"s\"}\n"
    check("the cleared-to-empty marker makes a turnless conversation resumable",
          conversationCandidate(at: file("clearedmark.jsonl", clearedBody))?.resumable == true)
    // …and a later record naming a leaf takes that state back off.
    check("a later last-prompt naming a leaf clears the marker",
          conversationCandidate(at: file("remarked.jsonl", clearedBody
              + "{\"type\":\"last-prompt\",\"leafUuid\":\"7f4c0b1e-0000-0000-0000-000000000002\"}\n"))?
              .resumable == false)

    // A QUOTED EVENT IS NOT AN EVENT. These transcripts are full of tool results carrying other
    // transcripts; the substring is a prefilter and the decision is a top-level parse.
    let quoting = startupOnlyTranscript(at: "2026-08-25T10:00:00Z")
        + "{\"type\":\"system\",\"isSidechain\":false,\"timestamp\":\"2026-08-25T10:00:01Z\","
        + "\"content\":\"a line reading \\\"type\\\":\\\"assistant\\\" inside it\"}\n"
    check("a quoted event type does not make a turnless conversation resumable",
          conversationCandidate(at: file("quoting.jsonl", quoting))?.resumable == false)
    // A sidechain turn is a subagent's, not this conversation's.
    let sidechain = startupOnlyTranscript(at: "2026-08-25T10:00:00Z")
        + "{\"type\":\"assistant\",\"isSidechain\":true,\"timestamp\":\"2026-08-25T10:00:01Z\"}\n"
    check("a sidechain turn does not count as one",
          conversationCandidate(at: file("sidechain.jsonl", sidechain))?.resumable == false)

    check("an SDK session is not interactive",
          conversationCandidate(at: file("sdk.jsonl",
                                         turnTranscript(at: "2026-08-25T10:00:00Z",
                                                        entrypoint: "sdk-cli")))?.interactive == false)
    check("a background agent is not interactive",
          conversationCandidate(at: file("bg.jsonl",
                                         turnTranscript(at: "2026-08-25T10:00:00Z",
                                                        kind: "bg")))?.interactive == false)
    // Both fields land on one record in every background transcript on this machine, and nothing
    // says they must: the refusal reads the whole block rather than stopping at the first record
    // that declares an entrypoint.
    let splitFields = "{\"type\":\"attachment\",\"entrypoint\":\"cli\",\"isSidechain\":false,"
        + "\"timestamp\":\"2026-08-25T10:00:00Z\"}\n"
        + "{\"type\":\"system\",\"sessionKind\":\"bg\",\"isSidechain\":false,"
        + "\"timestamp\":\"2026-08-25T10:00:01Z\"}\n"
        + "{\"type\":\"user\",\"isSidechain\":false,\"timestamp\":\"2026-08-25T10:00:02Z\"}\n"
    check("a sessionKind on a later record than the entrypoint still refuses",
          conversationCandidate(at: file("splitfields.jsonl", splitFields))?.interactive == false)
    // An ABSENT field is not a refusal: transcripts written before these fields existed would
    // otherwise all read as machine traffic, which is the very history this fix exists to bring back.
    check("a transcript declaring neither field is taken as interactive",
          conversationCandidate(at: file("old.jsonl",
              "{\"type\":\"user\",\"isSidechain\":false,\"timestamp\":\"2026-08-25T10:00:00Z\"}\n"))?
              .interactive == true)

    // A FINAL LINE BIGGER THAN THE WINDOW. `transcriptTail` answers nil when its window lands inside
    // one line, and the reading here used to fall back on the HEAD: the conversation was then dated
    // by the newest stamp in its first 64 KB - the oldest thing in the file - so a long conversation
    // that ended on a large tool result ranked as the most ancient in the directory and a launch
    // resumed something else. Exactly the walking-backwards this file exists to end, arriving through
    // the reader instead of through the flag.
    //
    // Asserted twice: once through a SMALL window, which is the mechanism, and once through the real
    // 64 KB one, which is the size the launcher actually runs with.
    // TWO SHAPES, because the old reading failed differently in each and only one of them was
    // visible as a wrong ORDER. A file ending with a newline gave an empty tail, so the conversation
    // went undated and unranked; a file ending without one gave nil, which `?? head` turned into the
    // oldest stamp in the file - the conversation ranked as the most ancient in the directory.
    func endingOnABigLine(_ padding: Int, head: String, tail: String,
                          newlineTerminated: Bool = true) -> String {
        turnTranscript(at: head)
            + "{\"type\":\"user\",\"isSidechain\":false,\"timestamp\":\"\(tail)\","
            + "\"message\":{\"content\":\"\(String(repeating: "x", count: padding))\"}}"
            + (newlineTerminated ? "\n" : "")
    }
    let bigTail = file("bigtail.jsonl", endingOnABigLine(4_096, head: "2026-08-25T09:00:00.000Z",
                                                         tail: "2026-08-25T18:00:00.000Z"))
    check("a final line longer than the window is still what dates the conversation",
          conversationCandidate(at: bigTail, scan: 512)?.lastEventAt
              == parseISO("2026-08-25T18:00:00.000Z"))
    // The unterminated shape is the one that used to produce a WRONG ORDER rather than no order:
    // `?? head` answered with the newest stamp in the file's first window, which is its oldest event.
    let bigTailUnterminated = file("bigtailraw.jsonl",
                                   endingOnABigLine(4_096, head: "2026-08-25T09:00:00.000Z",
                                                    tail: "2026-08-25T18:00:00.000Z",
                                                    newlineTerminated: false))
    check("a file that ends mid-line on a big record is dated by that record too",
          conversationCandidate(at: bigTailUnterminated, scan: 512)?.lastEventAt
              == parseISO("2026-08-25T18:00:00.000Z"))
    check("…and specifically not by the oldest stamp in the file, which is what the head says",
          conversationCandidate(at: bigTailUnterminated, scan: 512)?.lastEventAt
              != parseISO("2026-08-25T09:00:00.000Z"))
    let bigTailReal = file("bigtailreal.jsonl",
                           endingOnABigLine(70_000, head: "2026-08-25T09:00:00.000Z",
                                            tail: "2026-08-25T18:00:00.000Z"))
    check("the same holds at the window the launcher really runs",
          conversationCandidate(at: bigTailReal)?.lastEventAt
              == parseISO("2026-08-25T18:00:00.000Z"))
    // The widening is bounded, and past the bound the honest answer is that this file cannot be
    // dated: a candidate with no timestamp is not ranked at all, which is a conversation this launch
    // does not offer rather than one it offers as ancient.
    check("a final line past the limit leaves the conversation undated",
          conversationCandidate(at: bigTail, scan: 512, limit: 1_024)?.lastEventAt == nil)
    check("…and the reading behind it says so",
          transcriptRankingTail(of: bigTail, bytes: 512, limit: 1_024) == nil)
    // The ordinary case still costs one read of one window: a file whose tail holds a boundary is
    // answered by the first window, and a file smaller than it is returned whole.
    check("a tail with a line boundary in it is answered as it always was",
          transcriptRankingTail(of: file("small.jsonl",
                                         turnTranscript(at: "2026-08-25T10:00:00Z")))?
              .contains("\"type\":\"user\"") == true)

    check("a file that is not a transcript is not a candidate",
          conversationCandidate(at: file("notes.txt", "hello")) == nil)
    // A file claude has moved aside keeps the extension and gains a segment; its stem names nothing
    // anything can be resumed by.
    check("a moved-aside transcript is not a candidate",
          conversationCandidate(at: file("abc.orphaned-1-2.jsonl",
                                         turnTranscript(at: "2026-08-25T10:00:00Z"))) == nil)

    // The directory read, and the two files above it that must not appear in it.
    let listed = Set(conversationCandidates(in: root).map(\.id))
    check("the directory read finds every transcript in it", listed.contains("turn")
        && listed.contains("empty") && listed.contains("sdk"))
    check("…and nothing that is not one",
          !listed.contains("notes") && !listed.contains("abc.orphaned-1-2"))
    check("an unreadable directory reads as an empty one",
          conversationCandidates(in: root.appendingPathComponent("absent")).isEmpty)

    // MARK: - The record file
    //
    // A state file is only as trustworthy as the last thing that wrote it, so the id is validated
    // both ways; an unusable one reads as NO record, which falls back to reading the directory.
    let records = root.appendingPathComponent("records")
    let here = root.appendingPathComponent("cwd").path
    writeLastConversation("kept-one", cwd: here, dir: records)
    check("a record round-trips", readLastConversation(cwd: here, dir: records) == "kept-one")
    write("../../etc/passwd", to: lastConversationFile(cwd: here, dir: records))
    check("a record that is not an id reads as no record",
          readLastConversation(cwd: here, dir: records) == nil)
    writeLastConversation("../../etc/passwd", cwd: here, dir: records)
    check("…and one like that is never written in the first place",
          readLastConversation(cwd: here, dir: records) == nil)

    // The writer replaces the file only when the conversation has actually changed: it is fed from a
    // 2-second poll, and a write per tick for the life of a session is what the guard exists to
    // avoid. Asserted by taking the file away and seeing whether an unchanged sync puts it back.
    var writer = LastConversationWriter()
    writer.sync("first-one", cwd: here, dir: records)
    check("the writer publishes a change", readLastConversation(cwd: here, dir: records) == "first-one")
    try? FileManager.default.removeItem(at: lastConversationFile(cwd: here, dir: records))
    writer.sync("first-one", cwd: here, dir: records)
    check("…and writes nothing when the conversation has not changed",
          readLastConversation(cwd: here, dir: records) == nil)
    writer.sync(nil, cwd: here, dir: records)
    check("…nor when there is nothing to say yet",
          readLastConversation(cwd: here, dir: records) == nil)
    writer.sync("second-one", cwd: here, dir: records)
    check("…and publishes the next change",
          readLastConversation(cwd: here, dir: records) == "second-one")

    // A SELF-UPDATE REPLACES THE IMAGE AND KEEPS THE PID (SelfUpdate.swift): the session, the child
    // and the conversation survive it, this struct does not. The new image started with nothing in
    // hand and re-announced an unchanged conversation on its next tick, over whatever a SIBLING
    // session in this directory had published in the meantime.
    //
    // THE FIRST FIX FOR THIS READ THE FILE and skipped the write only where the file still said what
    // we would say - which is precisely the case where the sibling had NOT written, so the defect it
    // was added for went straight through it (codex review of fc26083, reproduced at this level).
    // The memory rides the exec instead (`resuperviseLastConversationFlag`), and this is that repro.
    write("sibling-b\n", to: lastConversationFile(cwd: here, dir: records))
    var upgraded = LastConversationWriter(current: "conv-a")
    upgraded.sync("conv-a", cwd: here, dir: records)
    check("a self-updated writer does not reannounce over a sibling's newer record",
          readLastConversation(cwd: here, dir: records) == "sibling-b")
    check("…and it says what it is holding, so the next exec can hand it on again",
          upgraded.published == "conv-a")
    // A genuine change still publishes: the seed suppresses the re-announcement, not the news.
    upgraded.sync("conv-c", cwd: here, dir: records)
    check("…while a conversation that really changed is published over the sibling",
          readLastConversation(cwd: here, dir: records) == "conv-c")
    // AND A FRESH PROCESS SEEDS NOTHING, so its first binding is news even where a sibling has
    // written: it just started watching this conversation, which is what the record answers.
    write("somebody-elses\n", to: lastConversationFile(cwd: here, dir: records))
    var moved = LastConversationWriter()
    moved.sync("ours", cwd: here, dir: records)
    check("a fresh process watching something else publishes it",
          readLastConversation(cwd: here, dir: records) == "ours")

    // THE FILE IS STILL READ, for the case the memory cannot answer: a fresh process whose first
    // conversation is the one the record already names - a launch that just resumed by id off this
    // very record. Announcing it back would be a write that says nothing.
    //
    // The witness is the file's BYTES rather than its absence: removing it would let the "is there a
    // record at all" path answer this check instead. The padding parses to the same id and is exactly
    // what a rewrite would canonicalise away.
    let padded = "after-update   \n"
    write(padded, to: lastConversationFile(cwd: here, dir: records))
    var restarted = LastConversationWriter()
    restarted.sync("after-update", cwd: here, dir: records)
    check("a new process adopts a record that already says what it would",
          (try? String(contentsOf: lastConversationFile(cwd: here, dir: records),
                       encoding: .utf8)) == padded)
    // …and having adopted it, it is in step: the next unchanged tick writes nothing either.
    try? FileManager.default.removeItem(at: lastConversationFile(cwd: here, dir: records))
    restarted.sync("after-update", cwd: here, dir: records)
    check("…and is in step with it from then on",
          readLastConversation(cwd: here, dir: records) == nil)

    // MARK: - Where the transcripts are
    //
    // NOT a hardcoded `~/.claude/projects`: Anthropic's documented macOS default is
    // `~/Library/Caches/claude`, with `~/.claude` used only where it already exists.
    let home = root.appendingPathComponent("home")
    let caches = root.appendingPathComponent("caches")
    try? FileManager.default.createDirectory(at: caches.appendingPathComponent("projects"),
                                             withIntermediateDirectories: true)
    check("a home with its own projects directory answers first",
          { try? FileManager.default.createDirectory(at: home.appendingPathComponent("projects"),
                                                     withIntermediateDirectories: true)
            return claudeProjectsDir(home: home.path, caches: caches)
                == home.appendingPathComponent("projects") }())
    // THE FALLBACK IS FOR ONE HOME AND NOT FOR ANY HOME. `~/Library/Caches/claude` answers "where
    // does claude put transcripts when nobody told it where", which only the launches that export
    // nothing are asking. An EXPLICIT `CLAUDE_CONFIG_DIR` is claude being told, and it keeps its
    // transcripts under that directory whether or not the directory exists yet - a home whose
    // projects link was deliberately unshared (`--no-share`) or an account added moments ago has
    // none of its own, and those are exactly the homes this used to redirect onto somebody else's
    // conversations.
    // The two spellings of claude's own home are pinned together rather than trusted to stay in
    // step: this reading decides whether a launch may read somebody else's transcripts, and the
    // launcher hands it homes that come from `defaultHome`.
    check("the platform default is the home a launch that exports nothing runs under",
          defaultClaudeHome == defaultHome(providers.first { $0.id == "claude" }!))
    let bare = root.appendingPathComponent("bare-home")
    check("the default home with no projects directory falls back to the platform default",
          claudeProjectsDir(home: bare.path, platformDefault: bare.path, caches: caches)
              == caches.appendingPathComponent("projects"))
    check("an explicit home with no projects directory answers with its own",
          claudeProjectsDir(home: bare.path, platformDefault: home.path, caches: caches)
              == bare.appendingPathComponent("projects"))
    // A trailing slash or a `..` in an exported value is the same home, not a different one.
    check("the default home is recognised however it is spelled",
          claudeProjectsDir(home: bare.path + "/", platformDefault: bare.path, caches: caches)
              == caches.appendingPathComponent("projects"))
    check("and with neither in place it still names the home's own",
          claudeProjectsDir(home: bare.path, platformDefault: bare.path,
                            caches: root.appendingPathComponent("nowhere"))
              == bare.appendingPathComponent("projects"))

    try? FileManager.default.removeItem(at: root)
    runSharedFolderResumeChecks()
}

/// Claude's project folder name is lossy, so two directories can share one transcript folder and
/// one last-conversation record (B-5864). A launch takes only what was written where it runs.
private func runSharedFolderResumeChecks() {
    let fm = FileManager.default
    let root = URL(fileURLWithPath: claudeRealPath(NSTemporaryDirectory()))
        .appendingPathComponent("tally-shared-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    func dir(_ name: String) -> String {
        let url = root.appendingPathComponent(name)
        try? fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }
    let main = dir("main")
    /// A transcript whose records were written in `cwds`, in order, one a second.
    func seed(_ folder: URL, _ id: String, hour: Int, _ cwds: [String], extra: String = "") {
        let lines = cwds.enumerated().map { second, cwd in
            "{\"type\":\"user\",\"isSidechain\":false,\"cwd\":\"\(cwd)\","
                + "\"timestamp\":\"2026-08-25T\(hour):00:0\(second)Z\"}\n"
        }
        write(lines.joined() + extra, to: folder.appendingPathComponent("\(id).jsonl"))
    }

    for (mine, theirs) in [("repo_one", "repo-one"), ("報告", "筆記")] {
        let (here, there) = (dir("x/\(mine)"), dir("x/\(theirs)"))
        check("\(mine) and \(theirs) share one transcript folder",
              projectSlug(forCwd: here) == projectSlug(forCwd: there))
        // A typed --continue / -c, cell by cell of what the folder holds. Claude answers the flag
        // itself, so a folder with another directory's conversation must not get it (B-5864).
        typealias Seed = (id: String, cwd: String, turn: Bool)
        func typed(_ seeds: [Seed], _ args: [String], live: Set<String> = [],
                   policy: LaunchPolicy = LaunchPolicy())
            -> (args: [String], note: String?, cleared: String?) {
            let cellHome = root.appendingPathComponent("typed-\(UUID().uuidString)")
            let cell = cellHome.appendingPathComponent("projects/\(projectSlug(forCwd: here))")
            try? fm.createDirectory(at: cell, withIntermediateDirectories: true)
            for seeded in seeds {
                if seeded.turn {
                    seed(cell, seeded.id, hour: 10, [seeded.cwd])
                } else {
                    write("{\"type\":\"attachment\",\"entrypoint\":\"cli\",\"cwd\":\"\(seeded.cwd)\","
                            + "\"timestamp\":\"2026-08-25T11:00:00Z\"}\n",
                          to: cell.appendingPathComponent("\(seeded.id).jsonl"))
                }
            }
            return applyStartMode(args, policy: policy, wantsNew: false, home: cellHome.path,
                                  live: live, cwd: here,
                                  recordDir: root.appendingPathComponent("no-record"))
        }
        let own: Seed = ("own", here, true), idle: Seed = ("idle", here, false)
        let foreign: Seed = ("foreign", there, true)
        let elsewhere = "the conversation here belongs to another directory - starting a new one"
        for flag in ["--continue", "-c"] {
            func asTyped(_ seeds: [Seed]) -> Bool {
                let result = typed(seeds, [flag])
                return result.args == [flag] && result.note == nil
            }
            func startsNew(_ seeds: [Seed], extra: [String] = [], live: Set<String> = []) -> Bool {
                let rest = ["--verbose", "--", flag, "--fork-session"]
                let result = typed(seeds, [flag] + extra + rest, live: live)
                return result.args == rest && result.note == elsewhere && result.cleared == nil
            }
            let cell = "\(mine) \(flag) cell"
            check("\(cell) 1: an empty folder passes as typed", asTyped([]))
            check("\(cell) 2: only its own, none resumable, passes as typed", asTyped([idle]))
            check("\(cell) 3: its own is resumed by id beside another directory's",
                  typed([own, foreign], [flag]).args == ["--resume", "own"])
            check("\(cell) 4: only another directory's starts a new one", startsNew([foreign]))
            check("\(cell) 5: its own unresumable beside another's starts a new one",
                  startsNew([idle, foreign]))
            check("\(cell) 6: so does another's that is open in another window",
                  startsNew([foreign], live: ["foreign"]))
            check("\(cell) 7: and the fork flag goes with it",
                  startsNew([foreign], extra: ["--fork-session"]))
            for other in [["-p", flag], [flag, "--resume", "xyz"]] {
                check("\(cell): \(other.joined(separator: " ")) is left as typed",
                      typed([foreign], other).args == other)
            }
        }
        var defaulted = LaunchPolicy()
        defaulted.startMode = "continue"
        check("\(mine): the start mode with no flag typed says what it always said",
              typed([foreign], [], policy: defaulted).note
                  == "no conversation to pick up in this directory - starting fresh")

        let home = root.appendingPathComponent("home-\(mine)")
        let folder = home.appendingPathComponent("projects/\(projectSlug(forCwd: here))")
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let records = root.appendingPathComponent("records-\(mine)")
        seed(folder, "own", hour: 10, [here])
        // A sidechain record is a subagent's: it does not say where this conversation was.
        seed(folder, "foreign", hour: 12, [there],
             extra: "{\"type\":\"assistant\",\"isSidechain\":true,\"cwd\":\"\(here)\"}\n")
        writeLastConversation("foreign", cwd: there, dir: records)
        let recorded = readLastConversation(cwd: here, dir: records)
        func start(_ recorded: String?) -> ConversationStart {
            conversationStart(recorded: recorded, among: conversationCandidates(in: folder),
                              live: [], here: here)
        }
        check("\(mine): the other directory's record is the one read here", recorded == "foreign")
        check("\(mine): a record naming another directory's conversation is a miss",
              start(recorded) == .resume("own"))
        check("\(mine): the ranking never takes another directory's conversation",
              start(nil) == .resume("own"))
        check("\(mine): a typed --continue names this directory's conversation",
              handTypedTarget(["--continue"], projectDir: folder, cwd: here,
                              recordDir: records) == "own")
        check("\(mine): and the launch resumes it",
              applyStartMode(["--continue"], policy: LaunchPolicy(), wantsNew: false,
                             home: home.path, live: [], cwd: here, recordDir: records).args
                  == ["--resume", "own"])
        var continuing = LaunchPolicy()
        continuing.startMode = "continue"
        check("\(mine): so does the continue-by-default start mode",
              applyStartMode([], policy: continuing, wantsNew: false, home: home.path, live: [],
                             cwd: here, recordDir: records).args == ["--resume", "own"])

        // A herdr pane whose own record was declined never takes this directory's conversation (C1), and
        // only a pane with no record at all (unbound) falls back to the directory's pointer.
        func paneStart(_ kind: String, _ conversation: String = "") -> (args: [String], note: String?, cleared: String?) {
            let said = FfiPaneStart(kind: kind, conversation: conversation, account: "", args: [], reason: "")
            return applyStartMode([], policy: continuing, wantsNew: false, home: home.path, live: [],
                                  cwd: here, recordDir: records, pane: { _, _, _ in said })
        }
        check("\(mine): a declined pane opens a new conversation, not the directory's",
              paneStart("declined").args == [] && paneStart("declined").note == nil)
        check("\(mine): an unbound pane still falls back to the directory's conversation",
              paneStart("unbound").args == ["--resume", "own"])
        check("\(mine): a pane with its own record resumes that one, not the directory's",
              paneStart("resume", "pane-own").args == ["--resume", "pane-own"])

        // `tally resume` without an id ranks by mtime, among the same files.
        let files = ["own", "foreign"].map { folder.appendingPathComponent("\($0).jsonl") }
        for (file, age) in zip(files, [200.0, 100.0]) {
            try? fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)],
                                  ofItemAtPath: file.path)
        }
        check("\(mine): tally resume takes the newest of this directory's own",
              newestTranscript(files, here: here)?.file.lastPathComponent == "own.jsonl")
        check("\(mine): a conversation named by id is not filtered",
              newestTranscript(files, here: nil)?.file.lastPathComponent == "foreign.jsonl")

        try? fm.removeItem(at: files[0])
        check("\(mine): with only another directory's conversation, nothing is resumed",
              start(recorded) == ConversationStart.none
                  && newestTranscript(Array(files.dropFirst()), here: here) == nil)

        // This directory's own, whichever end of it was written somewhere else.
        seed(folder, "walked-in", hour: 13, [main, here])
        check("\(mine): a conversation that walked in from the main repo is still picked up",
              start(nil) == .resume("walked-in"))
        seed(folder, "walked-out", hour: 14, [here, main])
        check("\(mine): one that started here and walked out is still picked up",
              start(nil) == .resume("walked-out"))
        seed(folder, "below", hour: 15, [here + "/sub"])
        check("\(mine): one written under this directory is this directory's",
              start(nil) == .resume("below"))
        write(turnTranscript(at: "2026-08-25T16:00:00Z"),
              to: folder.appendingPathComponent("silent.jsonl"))
        check("\(mine): a conversation that names no directory still takes part",
              start(nil) == .resume("silent"))
    }
}
