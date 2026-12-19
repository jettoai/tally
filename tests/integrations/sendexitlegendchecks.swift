import Foundation

// LOCK: exit 3 of `session send|clear|model` and of the installed skill is said ONCE
// (Tally/Core/SendExitLegend.swift). Each of the four places used to carry its own sentence, and
// the skill's said "nothing was queued" for a line that may be partly typed, so an agent resent it.
func runSendExitLegendChecks() {
    let root = URL(fileURLWithPath: #filePath)         // tests/integrations/sendexitlegendchecks.swift
        .deletingLastPathComponent()                   // tests/integrations
        .deletingLastPathComponent()                   // tests
        .deletingLastPathComponent()                   // repo root
    func src(_ path: String) -> String {
        (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
    }
    // "Exit 3 means nothing was queued" and its "3 refused, and nothing was queued" siblings.
    func hasStaleSentence(_ text: String) -> Bool {
        text.range(of: #"(?i)(exit )?3[^.;\n]{0,40}(nothing was queued|nothing changed)"#,
                   options: .regularExpression) != nil
    }
    let callers = ["Tally/Stores/IntegrationsSkillContent.swift", "TallyCLI/SessionClear.swift",
                   "TallyCLI/SessionModelCommand.swift", "TallyCLI/SessionSendUsage.swift"]
    for path in callers {
        let text = src(path)
        check("exit 3 text in \(path) is built from sendExitLegend", text.contains("sendExitLegend("))
        check("…and carries no hand-written 'nothing was queued' beside exit 3", !hasStaleSentence(text))
    }
    let sessionsSection = src("Tally/Stores/IntegrationsSkillSessions.swift")
    check("the skill's sessions section exists and carries no hand-written 'nothing was queued' beside exit 3",
          !sessionsSection.isEmpty && !hasStaleSentence(sessionsSection))
    let legend = src("Tally/Core/SendExitLegend.swift")
    check("the legend file exists and has no em dash", !legend.isEmpty && !legend.contains("\u{2014}"))
    let texts = [SendLegendVerb.send, .clear, .model].map(sendExitLegend(verb:))
    check("the sentence says the line may be typed unconfirmed and points at transport.written",
          texts.allSatisfy { $0.contains("without being confirmed") && $0.contains("transport.written") })
    check("only the /model sentence carries the /model clause",
          texts[2].contains("/model") && !texts[0].contains("/model") && texts[0] == texts[1])
    check("the sentence never says nothing was queued", texts.allSatisfy { !$0.contains("nothing was queued") })
    check("the project.yml TallyCLI sources list the legend file",
          src("project.yml").contains("Tally/Core/SendExitLegend.swift"))
}
