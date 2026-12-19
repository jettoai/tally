import Foundation

// The OTHER folder trust in Tally/Core/TrustSeed.swift: the one a relaunch seeds into a live state
// file (`seedFolderTrust(forDirectory:inConfigDir:)`), rather than the one a NEW account is given
// (`seedFolderTrust(from:to:)`, asserted in main.swift).
//
// The two are opposite acts on the same file and it is worth saying how, because the rules that
// keep one safe would ruin the other. The account seed writes a whole file and refuses to touch an
// existing one; this one only ever runs against a file another program owns and is signed in to, so
// its whole job is to add ONE key and give everything else back unchanged. Most of the rows below
// are that sentence: what the file still holds afterwards.
//
// It exists because of a session in /Users/albertliu/workspace/cleat on 2026-09-02, launched in a
// directory that was not a git repository yet (so Claude Code's trust walk climbed to an accepted
// ancestor and asked nothing), which then ran `git init`, and was relaunched by a self-update three
// hours later. That child's walk was bounded to the directory itself, no entry named it, and the
// trust dialog held the session for three minutes with nobody at the machine.
//
// Runs as a function main.swift calls, which owns the shared harness (`check`).

/// The realpath of `path` as libc gives it: the spelling Claude Code keys projects by. Asked of
/// libc directly, not through TrustSeed.swift, so an expectation never runs through the code it checks.
func trustKeyRealPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

func runTrustRelaunchChecks(root: URL) {
    let fm = FileManager.default

    func home(_ name: String) -> URL {
        let dir = root.appendingPathComponent(name)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    func write(_ object: [String: Any], into dir: URL) {
        let body = try! JSONSerialization.data(withJSONObject: object)
        try! body.write(to: claudeStateFile(forConfigDir: dir))
    }
    func raw(_ dir: URL) -> Data? { try? Data(contentsOf: claudeStateFile(forConfigDir: dir)) }
    func state(_ dir: URL) -> [String: Any] {
        guard let raw = raw(dir),
              let root = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any]
        else { return [:] }
        return root
    }
    func projects(_ dir: URL) -> [String: Any] { state(dir)["projects"] as? [String: Any] ?? [:] }
    func entry(_ dir: URL, _ key: String) -> [String: Any] {
        projects(dir)[key] as? [String: Any] ?? [:]
    }
    func trusted(_ dir: URL, _ key: String) -> Bool {
        entry(dir, key)["hasTrustDialogAccepted"] as? Bool == true
    }
    /// A directory to be trusted, named the way the seed will key it.
    func project(_ name: String) -> (path: String, key: String) {
        let dir = root.appendingPathComponent(name)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir.path, trustKeyRealPath(dir.path))
    }

    // MARK: - A home with no state file yet

    // The relaunch cannot wait for Claude Code to write one first: the file appears when a session
    // starts, and the child this seed is for has not started yet.
    do {
        let dir = home("trust-relaunch-empty")
        let (path, key) = project("trust-relaunch-empty-cwd")
        check("a seed into a home with no state file reports the write",
              seedFolderTrust(forDirectory: path, inConfigDir: dir))
        check("the file it creates carries this directory's trust", trusted(dir, key))
        check("and nothing else at all",
              state(dir).count == 1 && projects(dir).count == 1 && entry(dir, key).count == 1)
    }

    // MARK: - A live file, which is the only kind this ever meets

    // Everything around the one key is another program's, and half of it is the account's identity.
    // A seed that took the file as its own would sign the account out.
    do {
        let dir = home("trust-relaunch-live")
        let (path, key) = project("trust-relaunch-live-cwd")
        let other = "/Users/someone/workspace/elsewhere"
        write(["oauthAccount": ["emailAddress": "someone@example.com", "accountUuid": "u-1"],
               "numStartups": 41,
               "installMethod": "native",
               "projects": [other: ["hasTrustDialogAccepted": true,
                                    "lastVersionBase": "2.1.220"]]],
              into: dir)
        check("a seed into a signed-in home reports the write",
              seedFolderTrust(forDirectory: path, inConfigDir: dir))
        check("the directory is trusted afterwards", trusted(dir, key))
        check("the account's identity is given back exactly as it was",
              (state(dir)["oauthAccount"] as? NSDictionary)
                  == ["emailAddress": "someone@example.com", "accountUuid": "u-1"] as NSDictionary)
        check("so are the top-level fields around it",
              state(dir)["numStartups"] as? Int == 41
                  && state(dir)["installMethod"] as? String == "native")
        check("and so is every other project's own history",
              (projects(dir)[other] as? NSDictionary)
                  == ["hasTrustDialogAccepted": true, "lastVersionBase": "2.1.220"] as NSDictionary)
        check("the seed adds one project and no more", projects(dir).count == 2)
    }

    // MARK: - A directory Claude Code already knows, but has not been trusted in

    // The commonest shape of all: the session has been running here for hours, so the entry exists
    // and carries this project's history. Only the one key is missing.
    do {
        let dir = home("trust-relaunch-known")
        let (path, key) = project("trust-relaunch-known-cwd")
        write(["projects": [key: ["lastVersionBase": "2.1.258",
                                  "allowedTools": ["Bash(git:*)"],
                                  "hasCompletedProjectOnboarding": true]]],
              into: dir)
        check("an existing entry is a place to add the flag, not to replace",
              seedFolderTrust(forDirectory: path, inConfigDir: dir))
        check("the flag lands inside it", trusted(dir, key))
        check("and the fields it already held are still there",
              entry(dir, key)["lastVersionBase"] as? String == "2.1.258"
                  && entry(dir, key)["allowedTools"] as? [String] == ["Bash(git:*)"]
                  && entry(dir, key)["hasCompletedProjectOnboarding"] as? Bool == true)
    }

    // MARK: - An answer is already on file

    // The flag is the USER's answer, so the rule is about the field being there rather than about
    // what it says: absent means nobody has been asked, and anything else means somebody has. The
    // overwhelmingly common pass is the first row here, a relaunch in a folder the user vouched for
    // themselves, and it has to cost nothing. Reported as "no change" rather than "written", because
    // that return decides whether an audit line is left, and a log recording every relaunch would
    // say nothing about the ones that mattered.
    do {
        let dir = home("trust-relaunch-already")
        let (path, key) = project("trust-relaunch-already-cwd")
        write(["numStartups": 3, "projects": [key: ["hasTrustDialogAccepted": true]]], into: dir)
        func mtime() -> Date? {
            let attributes = try? fm.attributesOfItem(
                atPath: claudeStateFile(forConfigDir: dir).path)
            return attributes?[.modificationDate] as? Date
        }
        let before = raw(dir)
        let stampBefore = mtime()
        check("a folder that is already trusted reports no change",
              !seedFolderTrust(forDirectory: path, inConfigDir: dir))
        check("and the file is not rewritten at all", raw(dir) == before)
        check("…not even its modification date", mtime() == stampBefore && stampBefore != nil)
        check("the trust is of course still there", trusted(dir, key))
    }

    // THE ROW THIS FEATURE COULD DO REAL HARM ON. `false` is not "not yet trusted", it is the user
    // having been asked and having answered NO, and it is the one state a convenience must never
    // overturn: flipping it would grant, on Tally's own initiative, a permission its owner declined,
    // and the next relaunch would look exactly like the ones that are working correctly. The account
    // seed next door reads the same value the same way (main.swift: a declined path is not carried),
    // so this is the file's existing vocabulary rather than a reading invented here.
    do {
        let dir = home("trust-relaunch-declined")
        let (path, key) = project("trust-relaunch-declined-cwd")
        write(["projects": [key: ["hasTrustDialogAccepted": false, "lastVersionBase": "2.1.258"]]],
              into: dir)
        let before = raw(dir)
        check("a folder the user DECLINED is never flipped to trusted",
              !seedFolderTrust(forDirectory: path, inConfigDir: dir))
        check("…and their answer is still the one in the file", raw(dir) == before
                  && entry(dir, key)["hasTrustDialogAccepted"] as? Bool == false)
    }

    // And the third state the field can be in: present, and something this does not recognise. Same
    // answer as everywhere else in here, for the reason the shape guards below give: a value whose
    // meaning is unknown is a value whose meaning is not ours to overwrite.
    do {
        let dir = home("trust-relaunch-oddflag")
        let (path, key) = project("trust-relaunch-oddflag-cwd")
        write(["projects": [key: ["hasTrustDialogAccepted": "yes"]]], into: dir)
        let before = raw(dir)
        check("a flag that is present but is not a boolean is left alone",
              !seedFolderTrust(forDirectory: path, inConfigDir: dir))
        check("…so whatever it meant is still what the file says", raw(dir) == before
                  && entry(dir, key)["hasTrustDialogAccepted"] as? String == "yes")
    }

    // MARK: - Which path this is about

    // Claude Code keys by the realpath of the cwd and walks upwards from it, so a key spelled any
    // other way seeds an entry nothing ever looks at, and the dialog appears anyway. There is no
    // symptom in between: it either matches or the whole feature is silently absent.
    do {
        let dir = home("trust-relaunch-path")
        let real = root.appendingPathComponent("trust-relaunch-real")
        try? fm.createDirectory(at: real, withIntermediateDirectories: true)
        let alias = root.appendingPathComponent("trust-relaunch-alias")
        try? fm.createSymbolicLink(at: alias, withDestinationURL: real)
        check("a symlinked directory is keyed by what it points at",
              seedFolderTrust(forDirectory: alias.path, inConfigDir: dir)
                  && trusted(dir, trustKeyRealPath(real.path)))
        check("…and not by the link it was handed", !trusted(dir, alias.path))
        check("a trailing slash names the same directory, so there is nothing left to do",
              !seedFolderTrust(forDirectory: real.path + "/", inConfigDir: dir))
        check("…which is to say it did not add a second key",
              projects(dir).count == 1)
    }

    // MARK: - A file this does not understand

    // Someone else's document, in a shape this does not recognise: a half-written file, a newer
    // schema, a hand edit. Declining costs a trust dialog; writing a valid file of ours over it
    // costs whatever it held.
    do {
        let dir = home("trust-relaunch-garbage")
        let (path, _) = project("trust-relaunch-garbage-cwd")
        let file = claudeStateFile(forConfigDir: dir)
        try! "{\"projects\": {".write(to: file, atomically: true, encoding: .utf8)
        check("an unparseable state file is declined",
              !seedFolderTrust(forDirectory: path, inConfigDir: dir))
        check("and left exactly as it was",
              (try? String(contentsOf: file, encoding: .utf8)) == "{\"projects\": {")
    }

    // AND THE MOST EXPENSIVE READING AVAILABLE HERE: a file that is there but will not open. Read
    // as "no file yet" it becomes an empty starting point, and the atomic write below then replaces
    // a signed-in account's whole state (its identity, every project's history) with a document
    // holding one key of ours. A permission error is only the reachable example; the shape of the
    // mistake is treating a failed read as an absence.
    do {
        let dir = home("trust-relaunch-unreadable")
        let (path, key) = project("trust-relaunch-unreadable-cwd")
        let file = claudeStateFile(forConfigDir: dir)
        let body = "{\"oauthAccount\":{\"accountUuid\":\"u-9\"},\"projects\":{}}"
        try! body.write(to: file, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        let seeded = seedFolderTrust(forDirectory: path, inConfigDir: dir)
        let mode = (try? fm.attributesOfItem(atPath: file.path))?[.posixPermissions] as? NSNumber
        // Restored before anything reads it back, and unconditionally, so a red row above cannot
        // leave an unopenable file behind it for the rest of the suite or for whoever is debugging.
        try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        check("a state file that exists but cannot be read is not an absent one", !seeded)
        check("…so the account's own state is still there, whole",
              (try? String(contentsOf: file, encoding: .utf8)) == body)
        check("…under the mode it was found with", mode?.intValue == 0)
        check("…and nothing was written under the key this would have seeded", !trusted(dir, key))
    }

    // THE SAME MISTAKE WEARING THE OTHER HAT, and the one `fileExists(atPath:)` could not see. That
    // API follows symlinks and answers false BOTH for "nothing is there" and for "I could not find
    // out", so a `.claude.json` that is a dangling link read as absent - and the atomic write then
    // replaced the LINK ITSELF with a real file holding one key of ours. Asked with `lstat`, the
    // link is an object that is there, and a link is declined whether or not it leads anywhere.
    do {
        let dir = home("trust-relaunch-dangling")
        let (path, key) = project("trust-relaunch-dangling-cwd")
        let file = claudeStateFile(forConfigDir: dir)
        let gone = dir.appendingPathComponent("a-target-that-is-not-there.json")
        try! fm.createSymbolicLink(at: file, withDestinationURL: gone)
        let seeded = seedFolderTrust(forDirectory: path, inConfigDir: dir)
        let type = (try? fm.attributesOfItem(atPath: file.path))?[.type] as? FileAttributeType
        check("a state file that is a dangling symlink is not an absent one", !seeded)
        check("…so what stands there is still the link, not a real file of ours",
              type == .typeSymbolicLink)
        check("…still naming exactly what it always named",
              (try? fm.destinationOfSymbolicLink(atPath: file.path)) == gone.path)
        check("…and nothing was written under the key this would have seeded", !trusted(dir, key))
    }

    // AND THE LINK THAT DOES LEAD SOMEWHERE, which is the expensive one because reading it works.
    // The read follows the link; the write does not. An atomic write renames a temp file over the
    // path, so a seed through this link would leave a regular file standing where the link stood,
    // and the path and the file it used to name would be two documents from then on, each holding
    // and rewriting its own login and project state. Tally never makes this layout, which is no
    // licence to overwrite one the user made, so it is declined and the trust dialog is the cost.
    do {
        let dir = home("trust-relaunch-linked")
        let (path, key) = project("trust-relaunch-linked-cwd")
        let file = claudeStateFile(forConfigDir: dir)
        let target = dir.appendingPathComponent("real-state.json")
        let body = "{\"oauthAccount\":{\"accountUuid\":\"u-7\"},\"projects\":{}}"
        try! body.write(to: target, atomically: true, encoding: .utf8)
        try! fm.createSymbolicLink(at: file, withDestinationURL: target)
        check("a state file that is a symlink to a READABLE file is declined, not written through",
              !seedFolderTrust(forDirectory: path, inConfigDir: dir))
        check("…so what stands there is still the link, not a regular file of ours",
              ((try? fm.attributesOfItem(atPath: file.path))?[.type] as? FileAttributeType)
                  == .typeSymbolicLink)
        check("…still naming exactly what it always named",
              (try? fm.destinationOfSymbolicLink(atPath: file.path)) == target.path)
        check("…the file it leads to holding exactly what it held",
              (try? String(contentsOf: target, encoding: .utf8)) == body)
        check("…and nothing was written under the key this would have seeded", !trusted(dir, key))
    }

    // And the errno that is neither "it is there" nor ENOENT: the config dir itself is a regular
    // file, so the kernel cannot even walk to where the state file would be. An unanswered question
    // is not an absence.
    //
    // SAID PLAINLY, because a row that looks like it proves more than it does is worse than no row:
    // these two pass on the OLD `fileExists` reading as well, and they pass with the ENOENT guard
    // deleted (measured 2026-09-03, all three mutations run). On this filesystem the write fails
    // wherever the probe failed, so the function declines either way and neither row discriminates
    // against the old implementation. What they pin is the contract: an errno that is not ENOENT
    // declines. The rows that DO discriminate are the symlink ones above, which is where the harm
    // was.
    do {
        let notADir = root.appendingPathComponent("trust-relaunch-notdir")
        let body = "I am a file standing where a config dir should be"
        try! body.write(to: notADir, atomically: true, encoding: .utf8)
        let (path, _) = project("trust-relaunch-notdir-cwd")
        check("a state path the kernel cannot walk to (ENOTDIR) is declined",
              !seedFolderTrust(forDirectory: path, inConfigDir: notADir))
        check("…and the file standing in that dir's place is left as it was",
              (try? String(contentsOf: notADir, encoding: .utf8)) == body)
    }

    do {
        let dir = home("trust-relaunch-shape")
        let (path, key) = project("trust-relaunch-shape-cwd")
        write(["projects": "not an object"], into: dir)
        check("a `projects` that is not a map is declined rather than read as absent",
              !seedFolderTrust(forDirectory: path, inConfigDir: dir))
        check("so the file keeps whatever it meant by that",
              state(dir)["projects"] as? String == "not an object")

        let entryDir = home("trust-relaunch-entryshape")
        write(["projects": [key: "not an object"]], into: entryDir)
        check("and neither is an entry that is not a map overwritten",
              !seedFolderTrust(forDirectory: path, inConfigDir: entryDir)
                  && projects(entryDir)[key] as? String == "not an object")
    }

    // MARK: - A first launch another account already answered for

    // The shape of the failure: a project window opens on account B, B has no answer for the folder,
    // account A already accepted it, and the session stops on a dialog nobody is there to answer. A
    // real `claude` cannot be spawned from here, so each row asserts what B's state file looks like
    // at the moment the spawn would happen, in the order the supervisor runs it.

    /// A directory that is its own git root, the shape most project windows open in.
    func repo(_ name: String) -> (path: String, key: String) {
        let made = project(name)
        try? fm.createDirectory(atPath: made.path + "/.git", withIntermediateDirectories: true)
        return made
    }
    func mtimeOf(_ dir: URL) -> Date? {
        (try? fm.attributesOfItem(atPath: claudeStateFile(forConfigDir: dir).path))?[.modificationDate]
            as? Date
    }

    do {
        let a = home("trust-sibling-a")
        let b = home("trust-sibling-b")
        let d = repo("trust-sibling-cwd")
        write(["oauthAccount": ["emailAddress": "a@example.com"],
               "projects": [d.key: ["hasTrustDialogAccepted": true, "lastVersionBase": "2.1.258",
                                    "allowedTools": ["Bash(git:*)"]]]], into: a)
        write(["oauthAccount": ["emailAddress": "b@example.com"], "numStartups": 7,
               "projects": [String: Any]()], into: b)
        let aBefore = raw(a)
        let aStamp = mtimeOf(a)
        let voucher = folderTrustVoucher(forDirectory: d.path, target: b, siblings: [a])
        check("a sibling that accepted the folder vouches for an account with no answer",
              voucher == a)
        check("the seed then reports the write",
              voucher != nil && seedFolderTrust(forDirectory: d.path, inConfigDir: b))
        check("the target now carries the trust", trusted(b, d.key))
        check("the sibling's file is not touched, bit for bit or by date",
              raw(a) == aBefore && mtimeOf(a) == aStamp && aStamp != nil)
        check("only the flag crossed: none of the sibling's other fields for that folder",
              entry(b, d.key).count == 1)
        check("the target's own identity and counters are given back as they were",
              (state(b)["oauthAccount"] as? NSDictionary)
                  == ["emailAddress": "b@example.com"] as NSDictionary
                  && state(b)["numStartups"] as? Int == 7)
    }

    do {
        let a = home("trust-sibling-nofile-a")
        let b = home("trust-sibling-nofile-b")
        let d = repo("trust-sibling-nofile-cwd")
        write(["projects": [d.key: ["hasTrustDialogAccepted": true]]], into: a)
        check("a target with no state file yet is a target with no answer",
              folderTrustVoucher(forDirectory: d.path, target: b, siblings: [a]) == a
                  && seedFolderTrust(forDirectory: d.path, inConfigDir: b)
                  && state(b).count == 1 && entry(b, d.key).count == 1)
    }

    // The target's own refusal is never overturned, wherever on the walk it sits, and a value this
    // does not recognise is treated the same way.
    do {
        let a = home("trust-sibling-no-a")
        let d = repo("trust-sibling-no-cwd")
        write(["projects": [d.key: ["hasTrustDialogAccepted": true]]], into: a)
        let b = home("trust-sibling-no-b")
        write(["projects": [d.key: ["hasTrustDialogAccepted": false]]], into: b)
        let bBefore = raw(b)
        check("a folder the target DECLINED gets no voucher",
              folderTrustVoucher(forDirectory: d.path, target: b, siblings: [a]) == nil)
        check("…and the target's file is exactly as it was", raw(b) == bBefore)

        let sub = d.path + "/sub"
        try? fm.createDirectory(atPath: sub, withIntermediateDirectories: true)
        let subKey = trustKeyRealPath(sub)
        write(["projects": [subKey: ["hasTrustDialogAccepted": true]]], into: a)
        write(["projects": [d.key: ["hasTrustDialogAccepted": false]]], into: b)
        check("a refusal on an ANCESTOR is still a refusal",
              folderTrustVoucher(forDirectory: sub, target: b, siblings: [a]) == nil)

        let c = home("trust-sibling-no-c")
        write(["projects": [d.key: ["hasTrustDialogAccepted": "yes"]]], into: c)
        check("a flag the target holds that is not a boolean gets no voucher",
              folderTrustVoucher(forDirectory: d.path, target: c, siblings: [a]) == nil)
    }

    do {
        let a = home("trust-sibling-has-a")
        let b = home("trust-sibling-has-b")
        let d = repo("trust-sibling-has-cwd")
        let sub = d.path + "/sub"
        try? fm.createDirectory(atPath: sub, withIntermediateDirectories: true)
        write(["projects": [d.key: ["hasTrustDialogAccepted": true]]], into: a)
        write(["projects": [d.key: ["hasTrustDialogAccepted": true]]], into: b)
        let before = raw(b)
        check("a target that already trusts the folder, or an ancestor of it, needs no voucher",
              folderTrustVoucher(forDirectory: d.path, target: b, siblings: [a]) == nil
                  && folderTrustVoucher(forDirectory: sub, target: b, siblings: [a]) == nil
                  && raw(b) == before)
    }

    // No sibling has an answer, so the question is still the user's to be asked.
    do {
        let b = home("trust-sibling-none-b")
        let d = repo("trust-sibling-none-cwd")
        let noFile = home("trust-sibling-none-nofile")
        let flagless = home("trust-sibling-none-flagless")
        write(["projects": [d.key: ["lastVersionBase": "2.1.258"]]], into: flagless)
        check("no siblings at all gives no voucher",
              folderTrustVoucher(forDirectory: d.path, target: b, siblings: []) == nil)
        check("a sibling with no state file gives no voucher",
              folderTrustVoucher(forDirectory: d.path, target: b, siblings: [noFile]) == nil)
        check("a sibling with an entry for the folder but no answer in it gives no voucher",
              folderTrustVoucher(forDirectory: d.path, target: b, siblings: [flagless]) == nil)
        check("…and none of those left a state file behind on the target",
              raw(b) == nil)
    }

    // A sibling's NEAREST answer decides, so a nearer refusal is not outvoted by a farther yes.
    do {
        let a = home("trust-sibling-near-a")
        let b = home("trust-sibling-near-b")
        let r = repo("trust-sibling-near-root")
        let sub = r.path + "/sub"
        try? fm.createDirectory(atPath: sub, withIntermediateDirectories: true)
        let subKey = trustKeyRealPath(sub)
        write(["projects": [subKey: ["hasTrustDialogAccepted": false],
                            r.key: ["hasTrustDialogAccepted": true]]], into: a)
        check("a sibling whose nearest answer is a refusal does not vouch, whatever is above it",
              folderTrustVoucher(forDirectory: sub, target: b, siblings: [a]) == nil)
    }

    // A sibling file this cannot read is skipped, not fatal: the next sibling still gets to answer.
    do {
        let broken = home("trust-sibling-broken-a")
        let c = home("trust-sibling-broken-c")
        let b = home("trust-sibling-broken-b")
        let d = repo("trust-sibling-broken-cwd")
        try! "{\"projects\": {".write(to: claudeStateFile(forConfigDir: broken), atomically: true,
                                     encoding: .utf8)
        write(["projects": [d.key: ["hasTrustDialogAccepted": true]]], into: c)
        check("an unparseable sibling is skipped and the next one can vouch",
              folderTrustVoucher(forDirectory: d.path, target: b, siblings: [broken, c]) == c)
        check("…and an unparseable sibling alone gives no voucher",
              folderTrustVoucher(forDirectory: d.path, target: b, siblings: [broken]) == nil)
        let brokenTarget = home("trust-sibling-broken-target")
        try! "{\"projects\": {".write(to: claudeStateFile(forConfigDir: brokenTarget),
                                     atomically: true, encoding: .utf8)
        check("a target this cannot read is never seeded",
              folderTrustVoucher(forDirectory: d.path, target: brokenTarget, siblings: [c]) == nil)
    }

    // The walk: an ancestor's trust counts, and the walk stops at the git root.
    do {
        let a = home("trust-sibling-walk-a")
        let b = home("trust-sibling-walk-b")
        let r = repo("trust-sibling-walk-root")
        let deeper = r.path + "/sub/deeper"
        try? fm.createDirectory(atPath: deeper, withIntermediateDirectories: true)
        let deeperKey = trustKeyRealPath(deeper)
        let walk = trustWalkPaths(forDirectory: deeper)
        check("the walk is the directory, each parent, and stops at the git root",
              walk.count == 3 && walk.first == deeperKey && walk.last == r.key)
        write(["projects": [r.key: ["hasTrustDialogAccepted": true]]], into: a)
        check("a sibling that trusts the repository vouches for a directory inside it",
              folderTrustVoucher(forDirectory: deeper, target: b, siblings: [a]) == a)
        check("…and the seed is keyed by the directory itself, not by the ancestor",
              seedFolderTrust(forDirectory: deeper, inConfigDir: b)
                  && trusted(b, deeperKey) && projects(b)[r.key] == nil)

        let parent = (r.key as NSString).deletingLastPathComponent
        write(["projects": [parent: ["hasTrustDialogAccepted": true]]], into: a)
        let b2 = home("trust-sibling-walk-b2")
        check("trust on a parent of the git root is out of the walk, so it does not vouch",
              folderTrustVoucher(forDirectory: deeper, target: b2, siblings: [a]) == nil)
    }

    do {
        let a = home("trust-sibling-nogit-a")
        let b = home("trust-sibling-nogit-b")
        _ = project("trust-sibling-nogit")
        let inner = project("trust-sibling-nogit/inner")
        let outer = (inner.key as NSString).deletingLastPathComponent
        // If the scratch root sits under a git checkout this row is red, which means the environment
        // does not fit the row, not that the feature is wrong.
        check("outside a repository the walk climbs all the way to /",
              trustWalkPaths(forDirectory: inner.path).last == "/")
        write(["projects": [outer: ["hasTrustDialogAccepted": true]]], into: a)
        check("so an ancestor's trust vouches for a directory that is not in a repository",
              folderTrustVoucher(forDirectory: inner.path, target: b, siblings: [a]) == a)
    }

    // What the read is allowed to see: the one field, and no way to carry the rest anywhere.
    do {
        let source = (try? String(contentsOfFile: "Tally/Core/TrustSeed.swift", encoding: .utf8)) ?? ""
        let body = (source.components(separatedBy: "func folderTrustAnswer(").last ?? "")
            .components(separatedBy: "\nfunc ").first ?? ""
        check("the sibling read finds its own function body", body.contains("hasTrustDialogAccepted"))
        check("…and that body never names the identity, writes, or prints",
              !body.contains("oauthAccount") && !body.contains(".write(") && !body.contains("print("))
    }

    // MARK: - The call site, which is the whole feature

    // None of the above is reachable from a test: it happens inside the supervisor's spawn loop,
    // which spawns a real `claude`. What the rules above are worth therefore rests on WHERE they are
    // called from, and the failure this would wear best is being called from nowhere: every launch
    // would work and the dialog would simply keep appearing.
    // The spawn loop is SupervisorChild.swift (the start of a child), so the rules above are read there.
    let supervisor = (try? String(contentsOfFile: "TallyCLI/SupervisorChild.swift",
                                  encoding: .utf8)) ?? ""
    check("the harness really read the supervisor", supervisor.contains("spawnChild("))
    check("the supervised launch seeds this directory's trust",
          supervisor.contains("seedFolderTrust(forDirectory: cwd, inConfigDir: URL(fileURLWithPath: seedHome))"))
    // The line the whole feature turns on: on the user's own first launch nothing here has died and
    // nobody has been asked anything yet, so the trust question is Claude Code's to ask and the
    // answer is theirs to give. Every pass after it is one this supervisor decided to take.
    let leadIn = (supervisor.components(separatedBy: "seedFolderTrust(forDirectory:").first ?? "")
        .split(separator: "\n").suffix(2).joined(separator: " ")
    check("…only on a relaunch, or on a first pass a sibling account vouched for",
          leadIn.contains("if relaunching || vouchedBy != nil,"))
    // Before the spawn, or the child it is for reads the file without it.
    let spawn = supervisor.range(of: "guard let childPID = spawnChild(")
    let seed = supervisor.range(of: "seedFolderTrust(forDirectory:")
    check("…before the child that reads it is spawned",
          spawn != nil && seed != nil && seed!.upperBound <= spawn!.lowerBound)
    // Inside the loop and keyed to `seedHome`, for the reason the MCP seeding above it is: the
    // account can CHANGE between two passes, and a cap handoff onto a home that has never seen this
    // folder is exactly the case a relaunch has to survive.
    let loop = supervisor.components(separatedBy: "while true {").last ?? ""
    check("…inside the relaunch loop, so a handoff seeds the home it hands off TO",
          loop.contains("seedFolderTrust(forDirectory:"))
    // The audit line is written INSIDE the `if`, which is what makes the log a record of acts: the
    // return value it is guarded by is false whenever the file already carried the flag.
    let seeded = supervisor.components(separatedBy: "seedFolderTrust(forDirectory:").last ?? ""
    let seededBlock = seeded.components(separatedBy: "\n            }").first ?? ""
    check("an act this leaves in the shared audit log, and only when it wrote something",
          seededBlock.contains("appendHandoffLine(") && seededBlock.contains("trustSeedLine(")
              && seededBlock.contains("to: handoffLog)"))
    check("…naming the home it seeded and the session the child is about to resume",
          seededBlock.contains("home: seedHome, cwd: cwd)")
              && seededBlock.contains("typedResumeValue(launchArgs)"))
    // And the account seed next door is NOT what the supervisor calls: that one writes a whole file
    // and refuses an existing one, which against a live home would silently do nothing at all.
    let supervisorFilesText = supervisorSourceNames.map(supervisorFile)
    check("the supervisor never reaches for the whole-file account seed",
          supervisorFilesText.allSatisfy { !$0.contains("seedFolderTrust(from:") })
    check("a first pass asks for a voucher and a relaunch never reads a sibling's file",
          supervisor.contains("let vouchedBy = relaunching ? nil"))
    let voucherAsk = supervisor.range(of: "firstLaunchTrustVoucher(")
    check("…and asks before it seeds",
          voucherAsk != nil && seed != nil && voucherAsk!.upperBound <= seed!.lowerBound)
    check("…and the audit line names the account that vouched",
          seededBlock.contains("vouchedBy: vouchedBy"))

    let relaunchSource = (try? String(contentsOfFile: "TallyCLI/TrustSeedRelaunch.swift",
                                      encoding: .utf8)) ?? ""
    check("only Claude homes are seeded from a sibling",
          relaunchSource.contains("guard provider.id == \"claude\""))
    check("the siblings are the snapshot's fleet, never a directory scan",
          relaunchSource.contains("claudeSeedingHomes(excluding: home)")
              && !relaunchSource.contains("contentsOfDirectory"))

    let mcpSource = (try? String(contentsOfFile: "TallyCLI/MCPAuthSync.swift",
                                 encoding: .utf8)) ?? ""
    let plainSeed = mcpSource.range(
        of: "seedSiblingVouchedTrust(provider: provider, args: args, home: home)")
    let plainExec = mcpSource.range(of: "exec(provider.cli")
    check("a plain exec launch seeds a sibling's trust before it execs",
          plainSeed != nil && plainExec != nil && plainSeed!.upperBound <= plainExec!.lowerBound)

    // MARK: - The key is the realpath, the spelling Claude Code reads
    //
    // /tmp is a symlink to /private/tmp, and Claude Code keys projects by realpath. A cwd spelled
    // /tmp/... was seeded under /tmp/... (Foundation's resolvingSymlinksInPath strips /private),
    // which Claude Code never reads, so the account seeded from a sibling asked the question again.
    do {
        let name = "tally-trustkey-\(UUID().uuidString)"
        let (spelled, real) = ("/tmp/" + name, "/private/tmp/" + name)
        try? fm.createDirectory(atPath: real, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: real) }
        let dir = home("trust-key-private")
        let wrote = seedFolderTrust(forDirectory: spelled, inConfigDir: dir)
        check("a seed for a /tmp spelling is written under the /private/tmp realpath",
              wrote && trusted(dir, real) && projects(dir)[spelled] == nil)
        let walk = trustWalkPaths(forDirectory: spelled)
        check("the trust walk starts from that same key", walk.first == real)
        check("and reads back as accepted through the walk",
              folderTrustAnswer(along: walk, inConfigDir: dir) == .accepted)
        // Nothing to resolve: the path is kept as it was written.
        let missing = real + "-missing"
        let dirMissing = home("trust-key-missing")
        check("a directory that does not exist keeps its path as written",
              seedFolderTrust(forDirectory: missing, inConfigDir: dirMissing)
                  && trusted(dirMissing, missing))
    }
}
