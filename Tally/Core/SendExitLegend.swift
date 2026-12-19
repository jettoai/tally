import Foundation

// The one sentence that says what exit 3 means for a line typed into a supervised session. Four
// places used to carry their own copy (the installed agent skill and the usage text of `session
// send`, `session clear` and `session model`), and each said the line was "not queued": true for a
// refusal before the first byte, false for a line that may be partly or wholly typed without a
// receipt, which an agent then resent. Compiled into BOTH targets (project.yml) so the skill and the
// CLI cannot drift apart again; a caller builds its sentence around this and writes no second one.

/// Which command's exit-code text the sentence is for.
enum SendLegendVerb {
    case send, clear, model
}

/// What exit 3 means, as a clause that follows "3" or "Exit 3 means".
nonisolated func sendExitLegend(verb: SendLegendVerb) -> String {
    let base = "refused, or the line may be partly or wholly typed without being confirmed: read the printed reason (and `transport.written` under --json), and when it says unconfirmed or part typed, inspect the session before sending again"
    switch verb {
    case .send, .clear:
        return base
    case .model:
        return base + "; for /model, look at the menu and the session's current model before picking again"
    }
}
