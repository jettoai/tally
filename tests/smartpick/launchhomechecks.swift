import Foundation

// The launch homes as the CLI meets them. The app side is real (AccountIdentityMemory, LaunchHomes over
// the Rust rule, UsageSnapshot.make with the claims' digests, written as the app writes it); the
// folders are real, with a real `.claude.json` in each; the reader is the CLI's own `readSnapshot`
// with the entry-point check wired (`wireLoginClaimCheck`), and `--account` (accountMatching) and
// the automatic pick (launchPick) run on what it returns. What changes a home's identity is a file
// write, never a stand-in verdict. Not compiled in here: the stores that call these (asserted as text
// in tests/accountrow), so the claim digests are published by the same two lines the store uses.

func runLaunchHomeChainChecks() {
    wireLoginClaimCheck()
    let weekly = UsageMetric(id: "weekly", kind: .weeklyAll, label: "Weekly", modelName: nil,
                             usedPercent: 10, severity: .normal, resetsAt: inHours(100), isActive: true)
    func usage(_ id: String) -> AccountUsage {
        AccountUsage(id: id, providerID: "claude", accountLabel: id, metrics: [weekly], refreshedAt: now)
    }
    let (xUUID, yUUID, xMail, yMail) = ("uuid-X", "uuid-Y", "x@x.test", "y@x.test")
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("lhchain-\(UUID().uuidString)")
    func home(_ name: String, uuid: String?, email: String? = nil) -> String {
        let dir = root.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        setState(dir.path, uuid: uuid, email: email)
        return dir.path
    }
    func setState(_ home: String, uuid: String?, email: String?) {
        var account: [String: String] = [:]
        if let uuid { account["accountUuid"] = uuid }
        if let email { account["emailAddress"] = email }
        let json = try! JSONSerialization.data(withJSONObject: ["oauthAccount": account])
        try! json.write(to: URL(fileURLWithPath: home).appendingPathComponent(".claude.json"))
    }
    func cap(_ id: String, _ home: String?, uuid: String?, email: String? = nil) -> LaunchHomes.Captured {
        LaunchHomes.Captured(id: id, providerID: "claude", claude: true, home: home, uuid: uuid, email: email)
    }
    func claimed(_ id: String, uuid: String?, email: String?) -> AccountIdentityMemory {
        var m = AccountIdentityMemory()
        m.openClaim(id, email: email, uuid: uuid)
        return m
    }
    func restarted(_ m: AccountIdentityMemory) -> AccountIdentityMemory {
        (try? JSONDecoder().decode(AccountIdentityMemory.self, from: JSONEncoder().encode(m))) ?? AccountIdentityMemory()
    }
    func answer(_ facts: [LaunchHomes.Captured], _ m: AccountIdentityMemory, disabled: Set<String> = []) -> LaunchHomes.Resolved {
        LaunchHomes.resolve(facts, enabled: { !disabled.contains($0.id) },
                            claim: { m.claim($0) }, remembered: { m.email($0) })
    }
    /// What the app writes, byte for byte the same encoder, to a file of its own.
    func publish(_ rows: [String], _ homes: [String: String], _ m: AccountIdentityMemory, as name: String) -> URL {
        var digests: [String: UsageSnapshot.Account.LoginClaim] = [:]
        for (id, claim) in m.openClaims {
            if let d = accountLoginClaimDigest(uuid: claim.uuid, email: claim.email) {
                digests[id] = UsageSnapshot.Account.LoginClaim(uuid: d.uuid, email: d.email)
            }
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try! encoder.encode(UsageSnapshot.make(accounts: rows.map(usage), launchHomes: homes,
                                                          loginClaims: digests, now: now))
        let url = root.appendingPathComponent("\(name).json")
        try! data.write(to: url)
        return url
    }
    func cli(_ url: URL) -> Snapshot {
        guard case .loaded(let snapshot, _) = readSnapshot(url: url) else { fatalError("snapshot unreadable") }
        return snapshot
    }
    func found(_ s: Snapshot, _ name: String, at path: String? = nil) -> Bool {
        if case .one(let account) = accountMatching(name, provider: "claude", in: s) {
            return path == nil || account.launchHome == path
        }
        return false
    }
    func notFound(_ s: Snapshot, _ name: String) -> Bool { accountMatching(name, provider: "claude", in: s) == .none }
    func picked(_ s: Snapshot) -> String? {
        launchPick(providerID: "claude", in: s, primaryModel: nil, quarantined: [], now: now)?.id
    }
    func ids(_ facts: [LaunchHomes.Captured]) -> [String] { facts.map(\.id) }

    // K1 (round 2, C1): the login landed as Y after the facts were captured, then a refresh wrote the
    // old facts back. The home is read when it is used, so every snapshot says the same thing.
    let homeA = home("homeA", uuid: xUUID, email: xMail)
    let staleFacts = [cap("A", homeA, uuid: xUUID, email: xMail)]
    let k1 = claimed("A", uuid: xUUID, email: xMail)
    let k1Before = cli(publish(ids(staleFacts), answer(staleFacts, k1).homes, k1, as: "k1-before"))
    check("K1 premise: before the login lands, `--account A` finds A and the pick takes it",
          found(k1Before, "A", at: homeA) && picked(k1Before) == "A")
    setState(homeA, uuid: yUUID, email: yMail)
    let k1Url = publish(ids(staleFacts), answer(staleFacts, k1).homes, k1, as: "k1-after")
    check("K1 the login landed as Y: `--account A` finds nothing and the pick never names A",
          notFound(cli(k1Url), "A") && picked(cli(k1Url)) == nil)
    let again = publish(ids(staleFacts), answer(staleFacts, k1).homes, k1, as: "k1-again")
    check("K1 …the same old facts published again (a full refresh) change nothing", notFound(cli(again), "A"))
    let k1Restart = restarted(k1)
    check("K1 …nor does a relaunch of the app",
          notFound(cli(publish(ids(staleFacts), answer(staleFacts, k1Restart).homes, k1Restart, as: "k1-restart")), "A"))
    // N3: the home goes back to X, and the snapshot already on disk is not rewritten.
    setState(homeA, uuid: xUUID, email: xMail)
    check("N3 the home is back to X: `--account A` finds A at once, from the same file", found(cli(k1Url), "A", at: homeA))

    // K2 (round 2, C2): A and B are one login, B is switched off, A has no claim.
    let homeB = home("homeB", uuid: xUUID, email: xMail)
    let both = [cap("A", homeA, uuid: xUUID), cap("B", homeB, uuid: xUUID)]
    let k2 = answer(both, AccountIdentityMemory(), disabled: ["B"])
    let k2Snapshot = cli(publish(["A"], k2.homes, AccountIdentityMemory(), as: "k2"))
    check("K2 B switched off: `--account A` finds A at once; B is neither a duplicate nor launchable",
          found(k2Snapshot, "A", at: homeA) && k2.duplicates.isEmpty && k2.homes == ["A": homeA])

    // K3 (round 3, C1): a refused login, then the same account asked to sign in again, then abandoned.
    for (label, uuid) in [("uuid and address", xUUID as String?), ("address only", nil)] {
        setState(homeA, uuid: yUUID, email: yMail)
        var m = claimed("A", uuid: uuid, email: xMail)
        m.hold(accountID: "A", email: xMail)
        m.openClaim("A", email: yMail, uuid: yUUID) // the retry
        let facts = [cap("A", homeA, uuid: yUUID, email: yMail)]
        check("K3 \(label): the retry keeps who the home was first meant for", m.claim("A") == LoginClaim(email: xMail, uuid: uuid))
        check("K3 \(label): abandoned, `--account A` still finds nothing",
              notFound(cli(publish(ids(facts), answer(facts, m).homes, m, as: "k3")), "A"))
    }

    // K4 (round 3, C2): the claim is open and the home is still X: every publication leaves it as it is.
    setState(homeA, uuid: xUUID, email: xMail)
    var k4 = claimed("A", uuid: xUUID, email: xMail)
    k4 = restarted(k4)
    var k4Open = true
    for round in 1...3 {
        let url = publish(ids(staleFacts), answer(staleFacts, k4).homes, k4, as: "k4-\(round)")
        k4Open = k4Open && k4.claim("A") == LoginClaim(email: xMail, uuid: xUUID) && found(cli(url), "A", at: homeA)
    }
    check("K4 three publications (the first after a relaunch): the claim is unchanged and A stays launchable", k4Open)
    setState(homeA, uuid: yUUID, email: yMail)
    check("K4 then the home becomes Y with no app action at all: `--account A` finds nothing",
          notFound(cli(publish(ids(staleFacts), answer(staleFacts, k4).homes, k4, as: "k4-after")), "A"))

    // K5 (round 3, C3): A was dormant; the sign-in landed and was confirmed; the one publisher writes it.
    var gate = LaunchHomes.Gate()
    var k5 = claimed("A", uuid: xUUID, email: xMail)
    let dormant = [cap("A", nil, uuid: nil)]
    let dormantAnswer = LaunchHomes.publish(dormant, ticket: gate.begin(), gate: &gate, enabled: { _ in true },
                                            claim: { k5.claim($0) }, remembered: { k5.email($0) })
    setState(homeA, uuid: xUUID, email: xMail)
    k5.closeClaim("A")
    let landed = [cap("A", homeA, uuid: xUUID, email: xMail), cap("B", homeB, uuid: xUUID, email: xMail)]
    let landedAnswer = LaunchHomes.publish(landed, ticket: gate.begin(), gate: &gate, enabled: { $0.id != "B" },
                                           claim: { k5.claim($0) }, remembered: { k5.email($0) })
    check("K5 premise: while dormant A has no home", dormantAnswer?.homes["A"] == nil)
    check("K5 after the confirmed landing, read back from the file: `--account A` finds A, and A is no duplicate",
          landedAnswer.map { found(cli(publish(["A"], $0.homes, k5, as: "k5")), "A", at: homeA) && $0.duplicates["A"] == nil } == true)

    // K6 (round 3, C4): an older capture must never overwrite a newer one.
    var order = LaunchHomes.Gate()
    let (t1, t2) = (order.begin(), order.begin())
    let onlyA = [cap("A", homeA, uuid: xUUID)], withB = [cap("A", homeA, uuid: xUUID), cap("B", homeB, uuid: yUUID)]
    func publishWith(_ facts: [LaunchHomes.Captured], _ ticket: UInt64, _ gate: inout LaunchHomes.Gate) -> LaunchHomes.Resolved? {
        LaunchHomes.publish(facts, ticket: ticket, gate: &gate, enabled: { _ in true }, claim: { _ in nil }, remembered: { _ in nil })
    }
    let newer = publishWith(withB, t2, &order)
    let older = publishWith(onlyA, t1, &order)
    check("K6 the newer capture is applied, the older one is refused, and `--account B` finds B",
          older == nil && newer.map { found(cli(publish(["A", "B"], $0.homes, AccountIdentityMemory(), as: "k6")), "B", at: homeB) } == true)
    var forward = LaunchHomes.Gate()
    let (f1, f2) = (forward.begin(), forward.begin())
    let first = publishWith(onlyA, f1, &forward), second = publishWith(withB, f2, &forward)
    check("K6 in order, both are applied and the last answer holds B", first != nil && second?.homes["B"] == homeB)

    // N1/N2: App closed while a claim is open.
    setState(homeA, uuid: xUUID, email: xMail)
    let n1 = restarted(claimed("A", uuid: xUUID, email: xMail))
    check("N1 an abandoned sign-in whose home never changed: A is launchable",
          found(cli(publish(ids(staleFacts), answer(staleFacts, n1).homes, n1, as: "n1")), "A", at: homeA))
    let n2Url = publish(ids(staleFacts), answer(staleFacts, n1).homes, n1, as: "n2")
    setState(homeA, uuid: yUUID, email: yMail)
    check("N2 the app is closed and the home is then written as Y: `--account A` finds nothing", notFound(cli(n2Url), "A"))

    // N4: the app withholds a displaced home; confirmed back, it publishes it and the row drops the claim.
    let n4Claim = claimed("A", uuid: xUUID, email: xMail)
    let displacedFacts = [cap("A", homeA, uuid: yUUID, email: yMail)]
    let n4First = answer(displacedFacts, n4Claim)
    check("N4 the home says Y while the claim says X: the app itself publishes no home for A",
          n4First.homes["A"] == nil && cli(publish(["A"], n4First.homes, n4Claim, as: "n4-first")).accounts.first?.launchHome == nil)
    setState(homeA, uuid: xUUID, email: xMail)
    var n4 = n4Claim
    n4.closeClaim("A")
    let n4Second = cli(publish(["A"], answer(staleFacts, n4).homes, n4, as: "n4-second"))
    check("N4 written back to X and confirmed: `--account A` finds A and the row carries no claim",
          found(n4Second, "A", at: homeA) && n4Second.accounts.first?.loginClaim == nil)

    // N5: A was re-signed into C's login; C keeps it and A is C's duplicate.
    let homeC = home("homeC", uuid: yUUID, email: yMail)
    var n5 = claimed("A", uuid: xUUID, email: xMail)
    n5.remember(accountID: "C", email: yMail)
    let n5Answer = answer([cap("A", homeA, uuid: yUUID, email: yMail), cap("C", homeC, uuid: yUUID, email: yMail)], n5)
    check("N5 C keeps the login, A is C's duplicate and has no home",
          n5Answer.homes == ["C": homeC] && n5Answer.duplicates == ["A": "C"])

    // N6: nothing readable leaves the app.
    let n6 = try! String(contentsOf: publish(["A"], [:], claimed("A", uuid: xUUID, email: xMail), as: "n6"), encoding: .utf8)
    let digests = cli(root.appendingPathComponent("n6.json")).accounts.first?.loginClaim
    let hex = { (s: String?) in s.map { $0.count == 64 && $0.allSatisfy(\.isHexDigit) } == true }
    check("N6 the snapshot text holds neither the address nor the uuid, and both claim fields are 64 hex digits",
          !n6.contains(xMail) && !n6.contains(xUUID) && hex(digests?.uuid) && hex(digests?.email))

    // N7: only positive evidence refuses.
    let bare = root.appendingPathComponent("homeN7").path
    try? FileManager.default.createDirectory(atPath: bare, withIntermediateDirectories: true)
    let stateURL = URL(fileURLWithPath: bare).appendingPathComponent(".claude.json")
    let n7 = claimed("A", uuid: xUUID, email: xMail)
    let n7Facts = [cap("A", bare, uuid: nil)]
    let n7Url = publish(ids(n7Facts), answer(n7Facts, n7).homes, n7, as: "n7")
    var n7Open: [String] = []
    for (label, body) in [("no file", nil as String?), ("not JSON", "not json"), ("no oauthAccount", #"{"x":1}"#),
                          ("a field the claim lacks", #"{"oauthAccount":{"billingType":"b"}}"#)] {
        try? FileManager.default.removeItem(at: stateURL)
        if let body { try? body.write(to: stateURL, atomically: true, encoding: .utf8) }
        if found(cli(n7Url), "A", at: bare) { n7Open.append(label) }
    }
    check("N7 an unreadable, damaged or silent state file never refuses (\(n7Open.count) of 4)", n7Open.count == 4)

    // N8: an older app's snapshot has no claim; the check is not even asked.
    var asked = 0
    let real = snapshotLoginClaimDisplaced
    snapshotLoginClaimDisplaced = { asked += 1; return real($0, $1) }
    setState(homeA, uuid: yUUID, email: yMail)
    let old = publish(ids(staleFacts), answer(staleFacts, AccountIdentityMemory()).homes, AccountIdentityMemory(), as: "n8")
    check("N8 no claim on the row: A is launchable whatever the home says, and the hook was never called",
          found(cli(old), "A", at: homeA) && asked == 0)
    snapshotLoginClaimDisplaced = real

    // N14: the CLI drops the row at a home the user removed in Tally (at its launch home, or a
    // signed-out row known only by its withdrawal's home) and keeps that withdrawal as a removal. The
    // rule is Rust's (tests/addaccount and rust roster.rs); this runs the reader's plumbing against a
    // stand-in answering by provider plus home, and every other row and withdrawal must stay.
    let n14Withdrawn = [UsageSnapshot.Withdrawn(id: "B", provider: "claude", label: "B", home: homeB, reason: "signedOut"),
                        UsageSnapshot.Withdrawn(id: "C", provider: "claude", label: "C", home: "/h/.claude3", reason: "disabled")]
    let n14Url = root.appendingPathComponent("n14.json")
    let n14Encoder = JSONEncoder()
    n14Encoder.dateEncodingStrategy = .iso8601
    try! n14Encoder.encode(UsageSnapshot.make(accounts: ["A", "B", "C"].map(usage), launchHomes: ["A": homeA],
                                              withdrawn: n14Withdrawn, now: now)).write(to: n14Url)
    func n14(removing target: (provider: String, home: String)) -> Snapshot {
        let real = snapshotRemovedEntries
        defer { snapshotRemovedEntries = real }
        snapshotRemovedEntries = { rows, withdrawn in
            let gone = { (e: (id: String, provider: String, home: String?)) in e.provider == target.provider && e.home == target.home }
            let withdrawnGone = Set(withdrawn.indices.filter { gone(withdrawn[$0]) })
            let rowsGone = rows.indices.filter { i in gone(rows[i]) || withdrawnGone.contains { withdrawn[$0].id == rows[i].id } }
            return (Set(rowsGone), withdrawnGone)
        }
        return cli(n14Url)
    }
    let n14Ids = { (s: Snapshot) in (s.accounts.map(\.id), (s.withdrawn ?? []).map(\.id)) }
    check("N14 nothing removed: every row and withdrawal is read", n14Ids(cli(n14Url)) == (["A", "B", "C"], ["B", "C"]))
    check("N14 a row at the removed launch home is gone and the others stay",
          n14Ids(n14(removing: ("claude", homeA))) == (["B", "C"], ["B", "C"]))
    check("N14 the signed-out row with no launch home goes when that home was removed; its withdrawal stays, as a removal",
          n14Ids(n14(removing: ("claude", homeB))) == (["A", "C"], ["B", "C"])
              && n14(removing: ("claude", homeB)).withdrawn?.map(\.reason) == ["removing", "disabled"])
    check("N14 the key is provider plus home: the same path under another provider removes nothing",
          n14Ids(n14(removing: ("codex", homeB))) == (["A", "B", "C"], ["B", "C"]))

    // N13: the CLI's check agrees with the rule the landing check already uses.
    let canonical = claimed("A", uuid: nil, email: "josé@example.test")
    let alternate = "jose\u{301}@EXAMPLE.test"
    setState(homeA, uuid: nil, email: alternate)
    let homes = answer([cap("A", homeA, uuid: nil, email: alternate)], canonical).homes
    let snapshot = publish(["A"], homes, canonical, as: "n13-canonical")
    check("N13 a canonical spelling survives publication, --account and automatic pick",
          homes["A"] == homeA && found(cli(snapshot), "A", at: homeA) && picked(cli(snapshot)) == "A")
    setState(homeA, uuid: nil, email: "jose@example.test")
    check("N13 a different accent is still a different login on the same snapshot",
          notFound(cli(snapshot), "A") && picked(cli(snapshot)) == nil)

    typealias Who = RenewalIdentity.Who
    let cases: [(Who?, Who?)] = [
        (Who(email: "josé@example.test"), Who(email: "jose\u{301}@example.test")),
        (Who(email: "straße@example.test"), Who(email: "STRASSE@example.test")),
        (Who(email: "ΟΣ@example.test"), Who(email: "οσ@example.test")),
        (Who(email: "a@x.test", uuid: "u1"), Who(email: "b@x.test", uuid: "u1")), (Who(email: "a@x.test", uuid: "u1"), Who(email: "a@x.test", uuid: "u2")),
        (Who(email: "A@x.test", uuid: nil), Who(email: "a@X.test", uuid: nil)), (Who(email: "a@x.test", uuid: nil), Who(email: "b@x.test", uuid: nil)),
        (Who(email: nil, uuid: "u1"), Who(email: "a@x.test", uuid: nil)), (Who(email: "a@x.test", uuid: nil), nil),
        (Who(email: "a@x.test", uuid: "u1"), Who(email: "b@x.test", uuid: "")), (Who(email: "a@x.test", uuid: "u1"), Who(email: nil, uuid: nil)),
    ]
    var agree = 0
    for (index, (expected, landed)) in cases.enumerated() {
        let dir = home("n13-\(index)", uuid: landed?.uuid, email: landed?.email)
        let digest = accountLoginClaimDigest(uuid: expected?.uuid, email: expected?.email)
        let displaced = accountLoginClaimDisplaced(
            stateFile: URL(fileURLWithPath: dir).appendingPathComponent(".claude.json").path,
            claimUuid: digest?.uuid, claimEmail: digest?.email)
        if displaced == ({ if case .mismatch = RenewalIdentity.verdict(expected: expected, landed: landed) { return true } else { return false } }()) { agree += 1 }
    }
    check("N13 the CLI's displaced check and RenewalIdentity.verdict agree on all \(cases.count) cases", agree == cases.count)

    try? FileManager.default.removeItem(at: root)
}
