import Foundation

// The Claude supervisor's source is in several files (Supervisor.swift split on size). A suite that
// asserts on it reads the file that holds the code it names, or all of them:
//
//   supervisorFile("SupervisorInput")   one file, for an assertion about code that lives in it
//   supervisorAllFiles()                every file joined in the order the code runs, for an assertion
//                                       that is a count, an absence, or one call coming before another
//   supervisorTickStations()            the tick's five stations alone, in the order `tick()` calls them
//
// Joining is only honest while the join order is the execution order, so both joined readers answer
// "" unless `tick()` (SupervisorTick.swift) calls its stations in exactly the order they are joined
// in. A reordered, repeated or missing station then turns every assertion that reads them red,
// rather than a stale text order standing in for the order the tick really runs in. The rest of the
// join order is the session's life: `init` (Supervisor.swift), the child loop and the start of a
// child (SupervisorChild.swift), the handoff, then the tick.

let supervisorTickFiles = ["SupervisorTick", "SupervisorPlanning", "SupervisorDecision", "SupervisorInput", "SupervisorExecution"]
let supervisorSourceNames = ["Supervisor", "SupervisorChild", "SupervisorHandoff"] + supervisorTickFiles + ["SupervisorChildState"]

func supervisorFile(_ name: String) -> String {
    (try? String(contentsOfFile: "TallyCLI/\(name).swift", encoding: .utf8)) ?? ""
}

/// Whether `tick()` calls each station exactly once and in the order the station files are joined in.
func supervisorTickOrderHolds() -> Bool {
    let calls = ["tickReadings()", "tickMoves()", "tickDecision()", "tickInput()", "tickExecution()"]
    let tick = supervisorFile("SupervisorTick")
    guard let open = tick.range(of: "func tick() -> TickOutcome {"),
          let close = tick.range(of: "\n    }\n", range: open.upperBound ..< tick.endIndex) else { return false }
    let body = tick[open.upperBound ..< close.lowerBound]
    let positions = calls.compactMap { call -> String.Index? in
        let found = body.ranges(of: call)
        return found.count == 1 ? found[0].lowerBound : nil
    }
    return positions.count == calls.count && positions == positions.sorted()
}

func supervisorTickStations() -> String {
    supervisorTickOrderHolds() ? supervisorTickFiles.map(supervisorFile).joined(separator: "\n") : ""
}

func supervisorAllFiles() -> String {
    supervisorTickOrderHolds() ? supervisorSourceNames.map(supervisorFile).joined(separator: "\n") : ""
}
