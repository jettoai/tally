import Foundation

// Runner for the Codex model-family resolver suite: the counter, the one assertion helper and the
// exit code. The fixtures and assertions live in codexfamilychecks.swift.

var failures = 0
func expect(_ condition: Bool, _ name: String) {
    if condition { print("PASS \(name)") } else { failures += 1; print("FAIL \(name)") }
}

runCodexFamilyChecks()

print(failures == 0 ? "ALL PASS" : "\(failures) FAILURES")
exit(failures == 0 ? 0 : 1)
