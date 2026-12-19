import Foundation

/// B-4530: the notice sentence about the session
/// marks a renewal retired. Its own file because the account-row checks sit at the test-file size cap.
func runRenewCooldownChecks() {
    var failed = 0
    func check(_ name: String, _ condition: Bool) {
        if condition { print("PASS \(name)") } else { failed += 1; print("FAIL \(name)") }
    }

    // The 60 second cooldown after a success moved to Rust (accounts/renewal.rs), where its 59.999 and
    // 60 second edges, the per-attempt staleness and the monotonic clock are tested; what is left here
    // is that no Swift copy of the rule exists.
    let signIn = (try? String(contentsOfFile: "Tally/Core/AccountSignIn.swift", encoding: .utf8)) ?? ""
    check("no Swift copy of the renewal cooldown remains, the rule is Rust's",
          !signIn.contains("RenewalCooldown") && !signIn.contains("isCoolingDown"))

    // MARK: - The "renewed" notice says what it did not fix (B-4530)

    check("when marks were retired the notice carries the extra sentence",
          AccountSignIn.renewedBody("Signed in.", sessionNote: "Session note.", retiredCount: 2)
              == "Signed in. Session note.")
    check("when none were it is unchanged",
          AccountSignIn.renewedBody("Signed in.", sessionNote: "Session note.", retiredCount: 0)
              == "Signed in.")

    if failed > 0 { print("\(failed) FAILURES"); exit(1) }
}
