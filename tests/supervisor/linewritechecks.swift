import Foundation

/// The sentence one answer comes to: the verdict's, which is the only wording of it.
func said(_ result: SessionInputResult, sessionKey: String) -> String {
    lineVerdict(.answered(result), sessionKey: sessionKey).sentence
}

/// The non-comment lines of one source file under TallyCLI/ (the lock reads code, not the prose around it).
private func sourceCode(_ file: String) -> String {
    let text = (try? String(contentsOfFile: "TallyCLI/" + file, encoding: .utf8)) ?? ""
    return text.split(separator: "\n", omittingEmptySubsequences: false)
        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
}

private func tallyCLIFiles() -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: "TallyCLI")) ?? []).filter { $0.hasSuffix(".swift") }.sorted()
}

func runLineVerdictChecks() {
    func transport(_ d: [String: Any]?) -> [String: Any]? { d?["transport"] as? [String: Any] }
    func receiptState(_ d: [String: Any]?) -> String? { (d?["receipt"] as? [String: Any])?["state"] as? String }
    func errorMessage(_ d: [String: Any]?) -> String? { (d?["error"] as? [String: Any])?["message"] as? String }
    func json(_ out: String) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: Data(out.utf8))) as? [String: Any] }

    // MARK: - A line nobody answered: the two endings the document used to call not_sent
    // (the codex review of the closing range, Critical 1: a supervisor that exited and a taken line with no receipt).
    let endings: [(String, LineUnanswered, Int32)] = [
        ("the supervisor exited", .supervisorExited(sessionInputAbandonment(sessionKey: "4242", alive: { _ in false }) ?? ""), 4),
        ("the line was taken and never answered", .takenWithoutAnswer(waited: 5), 3),
    ]
    for (label, ending, code) in endings {
        let sentence = lineVerdict(.unanswered(ending), sessionKey: "4242").sentence
        func settle(_ trace: SessionLineTrace) -> Int32 {
            trace.sessionKey = "4242"
            return reportLineEnding(.unanswered(ending), sessionKey: "4242", trace: trace)
        }
        let plain = captureSendOutput {
            runTypedSendAsJson(SessionSendIntent(text: "x", target: nil, json: true), target: nil, requiredProvider: nil, queue: settle)
        }
        let plainDoc = json(plain.out)
        check("plain --json, \(label): exit \(code) kept, written unknown, never not_sent, receipt unconfirmed, the sentence is the reason",
              plain.rc == code && transport(plainDoc)?["written"] as? String == "unknown"
                  && transport(plainDoc)?["state"] as? String != "not_sent" && receiptState(plainDoc) == "unconfirmed"
                  && errorMessage(plainDoc) == sentence && !sentence.isEmpty)
        let waited = runQueuedWaitJson(queue: settle)
        check("--wait --json, \(label): the same document",
              waited.rc == code && transport(waited.doc)?["written"] as? String == "unknown"
                  && transport(waited.doc)?["state"] as? String != "not_sent" && receiptState(waited.doc) == "unconfirmed"
                  && errorMessage(waited.doc) == sentence)
    }
    check("every unanswered ending says unknown, whatever its sentence",
          endings.allSatisfy { lineVerdict(.unanswered($0.1), sessionKey: "4242").written == .unknown })

    // MARK: - CONTROLS: an answer decided before the first byte stays not_sent, on both entries
    let stale = captureSendOutput {
        runTypedSendAsJson(SessionSendIntent(text: "x", target: nil, json: true), target: nil, requiredProvider: nil, queue: { trace in
            reportLineEnding(.answered(SessionInputResult(epoch: 0, outcome: "stale-target", detail: nil)), sessionKey: "4242", trace: trace)
        })
    }
    check("CONTROL plain: stale-target is not_sent, written nothing, receipt none",
          stale.rc == 4 && transport(json(stale.out))?["state"] as? String == "not_sent"
              && transport(json(stale.out))?["written"] as? String == "nothing" && receiptState(json(stale.out)) == "none")
    let staleWait = runQueuedWaitJson { trace in
        reportLineEnding(.answered(SessionInputResult(epoch: 0, outcome: "stale-target", detail: nil)), sessionKey: "4242", trace: trace)
    }
    check("CONTROL --wait: stale-target is not_sent, written nothing, receipt none",
          staleWait.rc == 4 && transport(staleWait.doc)?["state"] as? String == "not_sent"
              && transport(staleWait.doc)?["written"] as? String == "nothing" && receiptState(staleWait.doc) == "none")

    // MARK: - A delivered line says whole
    let landed = captureSendOutput {
        runTypedSendAsJson(SessionSendIntent(text: "x", target: nil, json: true), target: nil, requiredProvider: nil, queue: { trace in
            reportLineEnding(.answered(SessionInputResult(epoch: 0, outcome: "submitted", detail: nil)), sessionKey: "4242", trace: trace)
        })
    }
    check("a delivered line is written whole in the document",
          landed.rc == 0 && transport(json(landed.out))?["written"] as? String == "whole"
              && transport(json(landed.out))?["state"] as? String == "submitted")

    // MARK: - The sentence says how much was typed
    func answer(_ outcome: String, written: String? = nil, flag: Bool? = nil) -> SessionInputResult {
        var result = SessionInputResult(epoch: 0, outcome: outcome, detail: "errno 5")
        result.written = written
        result.writeMayHaveOccurred = flag
        return result
    }
    check("failed-tty with part of the line typed says to inspect the session",
          said(answer("failed-tty", written: "partial"), sessionKey: "9").contains("inspect session 9"))
    check("failed-tty from a supervisor that predates `written`, flag set, says the same",
          said(answer("failed-tty", flag: true), sessionKey: "9").contains("inspect session 9"))
    check("failed-tty with nothing typed does not",
          !said(answer("failed-tty", written: "nothing"), sessionKey: "9").contains("inspect session"))
    // MARK: - A supervisor that predates `written` is read fail-closed (B-5936)
    for outcome in ["refused-model-screen", "refused-model-missing", "model-saved-default", "unconfirmed-input"] {
        for flag in [nil, true] as [Bool?] {
            let v = lineVerdict(.answered(answer(outcome, flag: flag)), sessionKey: "9")
            check("legacy \(outcome) (flag \(String(describing: flag))) says unknown",
                  v.written == .unknown)
        }
    }
    check("legacy refused-model-screen tells the caller to inspect the session",
          said(answer("refused-model-screen"), sessionKey: "9").contains("inspect session 9"))
    check("legacy failed-tty: flag set is partial, no flag is unknown",
          lineVerdict(.answered(answer("failed-tty", flag: true)), sessionKey: "9").written == .partial
              && lineVerdict(.answered(answer("failed-tty")), sessionKey: "9").written == .unknown)
    for outcome in ["refused-model-no-tmux", "refused-dialog", "refused-unsafe-input", "refused-too-long",
                    "refused-not-reporting", "refused-expired", "refused-reopen-held", "stale-target"] {
        check("legacy \(outcome) is decided before the first byte: nothing",
              lineVerdict(.answered(answer(outcome)), sessionKey: "9").written == .nothing)
    }
    check("a model pick that carries `written` is read as it says",
          lineVerdict(.answered(answer("refused-model-screen", written: "nothing")), sessionKey: "9").written == .nothing)
    check("a /model pick cut off in the middle names the menu key left in the composer",
          said(answer("refused-model-screen", written: "partial"), sessionKey: "9").contains("/model or a menu key"))
    check("a refusal before the first byte carries no such clause",
          !said(answer("refused-dialog", written: "nothing"), sessionKey: "9").contains("inspect session"))

    // MARK: - The locks: the single wording cannot be walked around
    let code = tallyCLIFiles().map { ($0, sourceCode($0)) }
    func occurrences(_ needle: String) -> [String] { code.filter { $0.1.contains(needle) }.map(\.0) }
    check("sendRefusedJson( is called only where a line is refused before its first byte (printSendRefusal)",
          occurrences("sendRefusedJson(") == ["SessionSendBridge.swift"])
    check("TallyCLI reads no permit's bytesOut(): the state comes from the Rust permit",
          occurrences(".bytesOut()").isEmpty)
    // S4 to S6: the document is built from the ending an exit recorded, never from what a run printed or
    // from its exit code, and an exit that recorded nothing is `unknown`.
    check("nothing captures a run's output or guesses a kind from an exit code in the product",
          occurrences("captureSendOutput").isEmpty && occurrences("sendErrorKind").isEmpty
              && occurrences("noteSendRefusal").isEmpty && occurrences("sendRefusalKindTee").isEmpty
              && occurrences("lineJsonWritten").isEmpty)
    check("no `dup2` is left in the send path (the model report routes its sentences through the trace)",
          !occurrences("dup2(").contains("SessionModelCommand.swift") && !occurrences("dup2(").contains("SessionSendBridge.swift"))
    // Every exit of the queueing function records how it ended (refuseLine, reportLineEnding, leftQueued): a bare
    // `warn(...)` then `return N` is an exit the document would read as `unknown` (S6).
    let queueing = sourceCode("SessionInputCommand.swift")
    let queueBody = queueing.range(of: "func queueSessionLine(").flatMap { start in
        queueing.range(of: "\n}\n", range: start.lowerBound ..< queueing.endIndex).map { String(queueing[start.lowerBound ..< $0.upperBound]) }
    } ?? ""
    let bareReturns = queueBody.split(separator: "\n").filter {
        let line = $0.trimmingCharacters(in: .whitespaces)
        return line.hasPrefix("return ") && !line.hasPrefix("return refuseLine(") && !line.hasPrefix("return reportLineEnding(")
            && !line.hasPrefix("return try")
    }
    check("every return of queueSessionLine either records its ending or passes on one that did (refuseLine, reportLineEnding, a pinned refusal, the queued ending)",
          !queueBody.isEmpty && queueBody.components(separatedBy: "warn(").count - 1 == 1
              && queueBody.contains("trace?.end = .leftQueued")
              && bareReturns.map { $0.trimmingCharacters(in: .whitespaces) } == ["return 0"])
    let silent = typedSendDocument(SessionSendIntent(text: "x", target: nil, json: true), target: nil, requiredProvider: nil,
                                   queue: { _ in 3 })
    check("an exit that recorded nothing reads unknown, never nothing, and says so",
          silent.rc == 3 && transport(json(silent.document))?["written"] as? String == "unknown"
              && transport(json(silent.document))?["state"] as? String == "unconfirmed"
              && errorMessage(json(silent.document))?.contains("exit code 3") == true)
    check("S6 real document of an exit that recorded nothing: \(silent.document)", silent.document.contains("\"written\":\"unknown\""))
    let refusedExit = typedSendDocument(SessionSendIntent(text: "x", target: nil, json: true), target: nil, requiredProvider: nil,
                                        queue: { refuseLine($0, .dialogOpen, "a dialog stands in front", exitCode: 6) })
    check("S6 real document of an exit that recorded its refusal: \(refusedExit.document)", refusedExit.document.contains("\"written\":\"nothing\""))
    check("an exit that recorded its refusal is not_sent, nothing, with its own kind and sentence",
          refusedExit.rc == 6 && transport(json(refusedExit.document))?["written"] as? String == "nothing"
              && ((json(refusedExit.document)?["error"] as? [String: Any])?["kind"] as? String) == "dialog_open"
              && errorMessage(json(refusedExit.document)) == "a dialog stands in front")
    // The wording of an answer moved to Rust (`line_end::project_line_end`), so no Swift file has one left to call.
    check("no Swift file words an answer any more: sessionInputMessage( is gone",
          occurrences("sessionInputMessage(").isEmpty)
    check("neither sessionLineDelivered nor typedSomething is left",
          occurrences("sessionLineDelivered").isEmpty && occurrences("typedSomething").isEmpty)
}
