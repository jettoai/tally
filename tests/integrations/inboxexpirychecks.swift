import Foundation

// A lock-free reader (the inbox hooks) saw a pending message just short of 7 days old, and another
// window claimed it before the reader took the lock to move it. The move must look again under the
// lock: a claimed message goes nowhere, and its ack still works (Tally/Core/Harness/HarnessInbox.swift).
func runInboxExpiryChecks(tmp: URL) throws {
    let fm = FileManager.default
    let root = tmp.appendingPathComponent("expiry-inbox").path
    let home = tmp.appendingPathComponent("expiry-home"), project = tmp.appendingPathComponent("expiry-project")
    for url in [home, project] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
    let address = try HarnessInboxAddress(provider: "codex", home: home.path, project: project.path)
    func post(createdAt: Double) throws -> (id: String, file: String) {
        let id = try HarnessInbox.post(root, address: address, body: "body")["id"] as! String
        let file = HarnessInbox.box(root, address) + "/" + id + ".json"
        var value = try HarnessIO.object(Data(contentsOf: URL(fileURLWithPath: file)))
        value["created_at"] = createdAt
        try HarnessIO.json(value).write(to: URL(fileURLWithPath: file))
        return (id, file)
    }
    let expired = HarnessInbox.box(root, address) + "/.dead-letter/expired/"
    let week = 7 * 24 * 3600.0

    // Pending and 7 days old: moved, not deleted.
    let old = try post(createdAt: Date().timeIntervalSince1970 - week - 1)
    try HarnessInbox.expireUnderLock(root, address: address, id: old.id)
    check("expireUnderLock moves an expired pending message", !fm.fileExists(atPath: old.file)
        && fm.fileExists(atPath: expired + old.id + ".json"))

    // Fresh pending: stays.
    let fresh = try post(createdAt: Date().timeIntervalSince1970)
    try HarnessInbox.expireUnderLock(root, address: address, id: fresh.id)
    check("expireUnderLock leaves a fresh message", fm.fileExists(atPath: fresh.file))

    // The race: pending 1.5 s short of the deadline, claimed by another window, then the deadline passes
    // before the reader takes the lock.
    let racing = try post(createdAt: Date().timeIntervalSince1970 - week + 1.5)
    let claim = try HarnessInbox.transition(root, address: address, id: racing.id, action: "claim", owner: "other-window", nonce: nil)
    Thread.sleep(forTimeInterval: 1.8)
    let nonce = ((claim["claim"] as? [String: Any])?["nonce"] as? String) ?? ""
    try HarnessInbox.expireUnderLock(root, address: address, id: racing.id)
    check("a claimed message past its deadline is not moved", fm.fileExists(atPath: racing.file)
        && !fm.fileExists(atPath: expired + racing.id + ".json"))
    let acked = try? HarnessInbox.transition(root, address: address, id: racing.id, action: "ack", owner: "other-window", nonce: nonce)
    check("and its owner can still ack it", acked?["state"] as? String == "archived")
}
