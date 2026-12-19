import Foundation

/// Which homes the `tally` CLI may launch from, worked out the way the one publisher works them out:
/// LaunchHomes.resolve over the REAL Rust rule, with the login claims kept by the REAL
/// AccountIdentityMemory (round-tripped through its JSON so "after a relaunch" is a decode, not a
/// variable). The chain from the app's snapshot to the CLI's `--account` is in tests/smartpick; the
/// store flows around these cannot compile into this harness, and their guards are asserted as text.
func runLaunchHomeChecks() {
    var failed = 0
    func check(_ name: String, _ condition: Bool) {
        if condition { print("PASS \(name)") } else { failed += 1; print("FAIL \(name)") }
    }
    let (x, y) = ("uuid-X", "uuid-Y")
    func cap(_ id: String, _ home: String?, uuid: String?, email: String? = nil,
             provider: String = "claude") -> LaunchHomes.Captured {
        LaunchHomes.Captured(id: id, providerID: provider, claude: provider == "claude", home: home,
                             uuid: uuid, email: email)
    }
    func answer(_ facts: [LaunchHomes.Captured], _ memory: AccountIdentityMemory = AccountIdentityMemory(),
                disabled: Set<String> = []) -> LaunchHomes.Resolved {
        LaunchHomes.resolve(facts, enabled: { !disabled.contains($0.id) },
                            claim: { memory.claim($0) }, remembered: { memory.email($0) })
    }
    func restarted(_ memory: AccountIdentityMemory) -> AccountIdentityMemory {
        (try? JSONDecoder().decode(AccountIdentityMemory.self, from: JSONEncoder().encode(memory)))
            ?? AccountIdentityMemory()
    }
    func claimed(_ id: String, email: String? = nil, uuid: String? = nil) -> AccountIdentityMemory {
        var m = AccountIdentityMemory()
        m.openClaim(id, email: email, uuid: uuid)
        return m
    }
    let a = "/fixture/A", b = "/fixture/B"

    // The cells: (label, facts, claim on A, disabled, expected home of A).
    var cells = 0
    func cell(_ label: String, _ facts: [LaunchHomes.Captured], _ m: AccountIdentityMemory = AccountIdentityMemory(),
              disabled: Set<String> = [], expected: String?) {
        cells += 1
        let actual = answer(facts, m, disabled: disabled).homes["A"]
        if actual != expected { failed += 1; print("FAIL cell \(label): expected=\(expected ?? "nil") actual=\(actual ?? "nil")") }
    }
    let open = claimed("A", email: "a@x.test", uuid: x)
    cell("credential not seen", [], expected: nil)
    cell("discovery still dormant", [cap("A", nil, uuid: x)], open, expected: nil)
    cell("unique Claude, no claim", [cap("A", a, uuid: x)], expected: a)
    cell("Codex, no claim", [cap("A", "/fixture/C", uuid: nil, provider: "codex")], expected: "/fixture/C")
    cell("own home absent", [cap("A", nil, uuid: x)], expected: nil)
    cell("partner dormant", [cap("A", a, uuid: x), cap("B", nil, uuid: x)], expected: a)
    cell("partner other provider", [cap("A", a, uuid: x), cap("B", b, uuid: x, provider: "codex")], expected: a)
    cell("two homes, one login: the first id keeps it", [cap("A", a, uuid: x), cap("B", b, uuid: x)], expected: a)
    cell("different uuid", [cap("A", a, uuid: x), cap("B", b, uuid: y)], expected: a)
    cell("new profile lacks uuid", [cap("A", a, uuid: nil), cap("B", b, uuid: y)], expected: a)
    cell("old profile lacks uuid", [cap("A", a, uuid: x), cap("B", b, uuid: nil)], expected: a)
    cell("uuid is empty", [cap("A", a, uuid: ""), cap("B", b, uuid: "")], expected: a)
    cell("partner has the same path", [cap("A", a, uuid: x), cap("B", a, uuid: x)], expected: a)
    cell("claim open, the home still says who it was meant for (uuid)", [cap("A", a, uuid: x)], open, expected: a)
    cell("claim open, the home says somebody else (uuid)", [cap("A", a, uuid: y)], open, expected: nil)
    cell("claim by address, the home says another address", [cap("A", a, uuid: nil, email: "b@x.test")],
         claimed("A", email: "a@x.test"), expected: nil)
    cell("claim by address, same address in another case", [cap("A", a, uuid: nil, email: "A@X.test")],
         claimed("A", email: "a@x.test"), expected: a)
    cell("claim open, the home says nothing comparable", [cap("A", a, uuid: nil, email: nil)], open, expected: a)
    cell("claim open and displaced, the other home of that login keeps it",
         [cap("A", a, uuid: y), cap("B", b, uuid: y)], open, expected: nil)
    cell("same login, partner switched off, no claim", [cap("A", a, uuid: x), cap("B", b, uuid: x)],
         disabled: ["B"], expected: a)
    print("cells=\(cells)")
    check("the switched-off partner is neither a duplicate nor launchable",
          answer([cap("A", a, uuid: x), cap("B", b, uuid: x)], disabled: ["B"]).homes == ["A": a]
              && answer([cap("A", a, uuid: x), cap("B", b, uuid: x)], disabled: ["B"]).duplicates.isEmpty)
    check("two enabled homes on one login: A keeps it, B is the duplicate (4.6 change 3)",
          answer([cap("A", a, uuid: x), cap("B", b, uuid: x)]).homes == ["A": a]
              && answer([cap("A", a, uuid: x), cap("B", b, uuid: x)]).duplicates == ["B": "A"])

    // K3: the claim a retry does not replace.
    var retry = claimed("A", email: "a@x.test", uuid: x)
    retry.hold(accountID: "A", email: "a@x.test")
    check("K3 a retry (openClaim again) changes nothing and reports no change",
          retry.openClaim("A", email: "b@x.test", uuid: y) == false
              && retry.claim("A") == LoginClaim(email: "a@x.test", uuid: x))
    var uuidOnly = claimed("A", uuid: x)
    check("K3 a uuid-only claim is kept the same way",
          uuidOnly.openClaim("A", email: "b@x.test", uuid: y) == false && uuidOnly.claim("A") == LoginClaim(email: nil, uuid: x))
    check("K3 both fields empty opens no claim", { var m = AccountIdentityMemory(); return m.openClaim("A", email: "", uuid: nil) == false && m.claim("A") == nil }())
    check("K3 …and the retried claim survives a relaunch", restarted(retry).claim("A") == LoginClaim(email: "a@x.test", uuid: x))

    // N9: a memory written by the build before this one.
    let legacy = #"{"emails":{"A":"a@x.test"},"launch":{"A":{"state":"pending","expectedUUID":"uuid-X"},"# +
        #""B":{"state":"mismatch","expectedEmail":"b@x.test"},"C":{"state":"verified"},"# +
        #""E":{"state":"unconfirmed","expectedEmail":"e@x.test","expectedUUID":"uuid-E"}},"unresolved":{"D":"d@x.test"}}"#
    let decoded = try? JSONDecoder().decode(AccountIdentityMemory.self, from: Data(legacy.utf8))
    check("N9 an open or refused old record becomes a claim; a verified one and a bare hold are handled",
          decoded?.claim("A") == LoginClaim(email: nil, uuid: x) && decoded?.claim("B") == LoginClaim(email: "b@x.test", uuid: nil)
              && decoded?.claim("E") == LoginClaim(email: "e@x.test", uuid: "uuid-E")
              && decoded?.claim("C") == nil && decoded?.claim("D") == LoginClaim(email: "d@x.test", uuid: nil)
              && decoded?.email("A") == "a@x.test")
    let reencoded = decoded.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    check("N9 encoded again it carries no `launch` key and decodes to the same claims",
          !reencoded.contains("\"launch\"") && decoded.map { restarted($0) == $0 } == true)
    check("N9 a memory with neither `launch` nor `unresolved` still loads",
          (try? JSONDecoder().decode(AccountIdentityMemory.self, from: Data(#"{"emails":{"A":"a@x.test"}}"#.utf8)))?.claim("A") == nil)

    // N10: while a claim is open the memory does not follow the home.
    var frozen = claimed("A", email: "a@x.test", uuid: x)
    frozen.remember(accountID: "A", email: "a@x.test")
    check("N10 a different address is not remembered while the claim is open",
          frozen.remember(accountID: "A", email: "b@x.test") == false && frozen.email("A") == "a@x.test"
              && frozen.claim("A") == LoginClaim(email: "a@x.test", uuid: x))
    var uuidFrozen = claimed("A", uuid: x)
    check("N10 a uuid-only claim freezes it as well", uuidFrozen.remember(accountID: "A", email: "b@x.test") == false
              && uuidFrozen.email("A") == nil)

    var conflict = claimed("A", email: "owner@x.test", uuid: x)
    conflict.hold(accountID: "A", email: "owner@x.test")
    let wrong = cap("A", a, uuid: y, email: "owner@x.test")
    let cached = conflict.remember(accountID: "A", email: "owner@x.test")
    check("N11 UUID mismatch survives a cached owner email, restart and publication",
          !cached && restarted(conflict).claim("A")?.uuid == x
              && answer([wrong], restarted(conflict)).homes["A"] == nil)

    check("N11 a fresh profile with a conflicting UUID cannot release the claim either",
          !conflict.remember(accountID: "A", email: "owner@x.test",
                             profile: LoginClaim(email: "owner@x.test", uuid: y))
              && conflict.claim("A")?.uuid == x)
    check("N11 an unreadable profile cannot release a held claim",
          !conflict.remember(accountID: "A", email: "owner@x.test", profile: LoginClaim())
              && conflict.claim("A")?.uuid == x)
    check("N11 a fresh matching UUID releases a renamed account",
          conflict.remember(accountID: "A", email: "new@x.test", profile: LoginClaim(email: "new@x.test", uuid: x))
              && conflict.claim("A") == nil && conflict.expectedEmail("A") == "new@x.test")

    // R5 (remember's eight cells: memory state x profile x probed email).
    func heldOwner() -> AccountIdentityMemory {
        var m = claimed("A", email: "owner@x.test", uuid: "owner")
        m.hold(accountID: "A", email: "owner@x.test")
        return m
    }
    var r1 = heldOwner()
    check("R5-1 a matching UUID with no profile email keeps the held address, not the probed one",
          r1.remember(accountID: "A", email: "other@x.test", profile: LoginClaim(uuid: "owner"))
              && r1.claim("A") == nil && r1.heldClaim("A") == nil && r1.expectedEmail("A") == "owner@x.test"
              && r1.email("A") == "owner@x.test"
              && RenewalIdentity.expectedIdentity(remembered: r1.expectedEmail("A"), profile: nil)?.email == "owner@x.test")
    var r2 = heldOwner()
    check("R5-2 a matching UUID with a renamed profile email remembers the profile's",
          r2.remember(accountID: "A", email: "other@x.test", profile: LoginClaim(email: "owner2@x.test", uuid: "owner"))
              && r2.claim("A") == nil && r2.email("A") == "owner2@x.test")
    var r3 = heldOwner()
    check("R5-3 another UUID leaves the claim open and the address alone",
          !r3.remember(accountID: "A", email: "owner@x.test", profile: LoginClaim(uuid: "intruder"))
              && r3.claim("A")?.uuid == "owner" && r3.expectedEmail("A") == "owner@x.test" && r3.email("A") == nil)
    var r4 = heldOwner()
    check("R5-4 a plain poll (no profile) releases nothing",
          !r4.remember(accountID: "A", email: "owner@x.test") && r4.claim("A")?.uuid == "owner"
              && r4.heldClaim("A") != nil)
    var r5 = heldOwner()
    check("R5-5 no UUID but the claimed address in the profile releases and remembers it, not the probe",
          r5.remember(accountID: "A", email: "other@x.test", profile: LoginClaim(email: "owner@x.test"))
              && r5.claim("A") == nil && r5.email("A") == "owner@x.test")
    var r6 = AccountIdentityMemory()
    r6.hold(accountID: "A", email: "owner@x.test")
    check("R5-6 a hold with no claim: only the held address releases it",
          !r6.remember(accountID: "A", email: "other@x.test") && r6.expectedEmail("A") == "owner@x.test"
              && r6.remember(accountID: "A", email: "owner@x.test") && r6.expectedEmail("A") == "owner@x.test")
    var r7 = claimed("A", email: "owner@x.test", uuid: "owner")
    check("R5-7 a claim open with no hold: a different address is not recorded",
          !r7.remember(accountID: "A", email: "other@x.test") && r7.email("A") == nil)
    var r8 = AccountIdentityMemory()
    check("R5-8 nothing held or claimed: a new address is recorded",
          r8.remember(accountID: "A", email: "new@x.test") && r8.email("A") == "new@x.test")

    // N11: a fresh profile with no UUID can still confirm the address.
    var released = claimed("A", email: "a@x.test", uuid: x)
    released.hold(accountID: "A", email: "a@x.test")
    check("N11 the address coming back clears the hold and the claim together",
          released.remember(accountID: "A", email: "A@x.test", profile: LoginClaim(email: "A@x.test"))
              && released.claim("A") == nil)
    var matched = claimed("A", email: "a@x.test", uuid: x)
    check("N11 closing the claim (a login matched, or Keep the new account) is one call and reports the change",
          matched.closeClaim("A") && !matched.closeClaim("A") && matched.claim("A") == nil)
    var removed = claimed("A", email: "a@x.test", uuid: x)
    check("forgetting an account takes its claim with it", removed.forget(accountID: "A") && removed.claim("A") == nil)

    // N12: a removal outdates every capture already out.
    var gate = LaunchHomes.Gate()
    let ticket = gate.begin()
    gate.invalidate()
    check("N12 a capture taken before a removal is never applied",
          LaunchHomes.publish([cap("A", a, uuid: x)], ticket: ticket, gate: &gate, enabled: { _ in true },
                              claim: { _ in nil }, remembered: { _ in nil }) == nil)
    check("N12 …and the next capture is", LaunchHomes.publish([cap("A", a, uuid: x)], ticket: gate.begin(), gate: &gate,
                                                              enabled: { _ in true }, claim: { _ in nil }, remembered: { _ in nil })?.homes["A"] == a)

    // Store guards the rule never sees: asserted where they are written.
    let src = { (path: String) in (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }
    let read = src("Tally/Stores/UsageStore+RenewalRead.swift")
    for (label, needle) in [("missing account", "guard let known = discoveredAccounts.first(where: { $0.id == accountID }),"),
                            ("missing provider", "let provider = providers.first(where: { $0.id == known.providerID }) else { return }"),
                            ("watcher adopted a newer set (not adopted over it)", "if epoch == discoveryEpoch, known.isDormant, let live"),
                            ("the one publisher is asked after the adoption", "await publishLaunchHomesNow()")] {
        cells += 1
        if !read.contains(needle) { failed += 1; print("FAIL guard \(label): missing from UsageStore+RenewalRead.swift") }
    }

    if failed > 0 { print("launch home checks: \(failed) FAILED"); exit(1) }
    print("launch home checks: all passed (\(cells) cells)")
}
