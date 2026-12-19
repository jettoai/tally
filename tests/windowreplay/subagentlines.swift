import Foundation

// SUBAGENT TRANSCRIPT READER (TallyCLI/ClaudeSubagentLines.swift): which agent files it finds and when it
// lists again. Everything is laid down synthetically in a temp tree; expected values are written by hand.

private func put(_ file: URL, _ text: String, age: TimeInterval = 0) {
    try! FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data(text.utf8).write(to: file)
    try! FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: file.path)
}

/// A directory's mtime moves on its own when an entry is added; pin it to a value no earlier one used.
private func touchDirectory(_ dir: URL, _ seconds: TimeInterval) {
    try! FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_800_000_000 + seconds)],
                                           ofItemAtPath: dir.path)
}

private let launch = "{\"backgroundTaskId\":\"b1\"}\n"

func subagentLineChecks(root: URL) {
    let base = root.appendingPathComponent("subagentlines")

    // (a) A Workflow fan-out writes only under workflows/wf_<id>/; the first level has nothing.
    let a = base.appendingPathComponent("a")
    let aTranscript = a.appendingPathComponent("conv.jsonl")
    let aDir = a.appendingPathComponent("conv/subagents")
    put(aDir.appendingPathComponent("workflows/wf_x/agent-y.jsonl"), launch)
    let reader = SubagentLineReader()
    check("a workflow agent file alone is read, under the id its file name names",
          reader.newLines(for: aTranscript) == [FfiAuthoredLine(agentId: "y", line: "{\"backgroundTaskId\":\"b1\"}")])
    // The same file name under another wf_ directory is another file: a cursor keyed on the bare name would swallow it.
    put(aDir.appendingPathComponent("workflows/wf_z/agent-y.jsonl"), launch)
    touchDirectory(aDir.appendingPathComponent("workflows/wf_z"), 1)
    touchDirectory(aDir.appendingPathComponent("workflows"), 1)
    check("the same file name in a second wf_ directory is read in its own right",
          reader.newLines(for: aTranscript).count == 1)
    // A new file in a wf_ directory moves neither subagents/ nor workflows/; only the wf_ directory's own mtime shows it.
    let before = reader.listings
    put(aDir.appendingPathComponent("workflows/wf_z/agent-w.jsonl"), launch)
    touchDirectory(aDir.appendingPathComponent("workflows/wf_z"), 2)
    check("a new file inside wf_z alone makes the next tick list again and read it",
          reader.newLines(for: aTranscript).map(\.agentId) == ["w"] && reader.listings == before + 1)
    check("nothing moved: no listing and no line", reader.newLines(for: aTranscript).isEmpty && reader.listings == before + 1)
    put(aDir.appendingPathComponent("agent-top.jsonl"), launch)
    touchDirectory(aDir, 3)
    check("a first-level agent file is still read next to the workflow ones",
          reader.newLines(for: aTranscript).map(\.agentId) == ["top"])

    // (b) 256 older files, then one whose name sorts first and whose write is the newest.
    let b = base.appendingPathComponent("b")
    let bTranscript = b.appendingPathComponent("conv.jsonl")
    let bDir = b.appendingPathComponent("conv/subagents")
    for i in 0..<256 { put(bDir.appendingPathComponent(String(format: "agent-b%03d.jsonl", i)), "{}\n", age: 1000) }
    let crowded = SubagentLineReader()
    _ = crowded.newLines(for: bTranscript)
    put(bDir.appendingPathComponent("agent-a000.jsonl"), launch)
    touchDirectory(bDir, 10)
    check("with 256 older files present a newer file whose name sorts first is still read",
          crowded.newLines(for: bTranscript).map(\.agentId) == ["a000"])

    // (c) A listing that fails must not leave a stamp behind: the directory mtime does not change when it
    // becomes readable again.
    let c = base.appendingPathComponent("c")
    let cTranscript = c.appendingPathComponent("conv.jsonl")
    let cDir = c.appendingPathComponent("conv/subagents")
    put(cDir.appendingPathComponent("agent-c.jsonl"), launch)
    touchDirectory(cDir, 20)
    let fm = FileManager.default
    try! fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: cDir.path)
    check("precondition: the directory cannot be listed now", (try? fm.contentsOfDirectory(atPath: cDir.path)) == nil)
    let retry = SubagentLineReader()
    let failed = retry.newLines(for: cTranscript)
    try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cDir.path)
    check("a listing that failed reads nothing", failed.isEmpty)
    check("the next tick lists again though the directory's mtime never changed",
          retry.newLines(for: cTranscript).map(\.agentId) == ["c"])
}
