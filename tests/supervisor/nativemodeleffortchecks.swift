import Foundation

// The effort Claude Code's own `/model` reports, read off the receipts it writes from 2.1.325 on,
// which wrap the level in backticks: ``Set model to `Fable 5.2` for this session only with `high`
// effort``. Every receipt below is copied from a real transcript on this machine (B-4761); the
// second line some carry (`換模型：...`) comes from a local hook, not from Claude Code, so the reading
// must neither need it nor be thrown by it.

func runNativeModelEffortChecks() {
    let hookLine = "\n換模型：claude-opus-5-5 -> claude-fable-5-2，重讀約 9.4 萬 token（估 US$1.50）"
    let s1 = "Set model to `Fable 5.2` for this session only with `high` effort"
    let s2 = s1 + hookLine
    let s3 = "Set model to `Fable 5.2` for this session only" + hookLine
    let s4 = "Set model to `Opus 4.8` for this session only" + hookLine
    let s5 = "Set model to `Fable 5.2` for this session only with `xhigh` effort" + hookLine
    let s6 = "Set model to `Haiku 5.5` for this session only with `max` effort" + hookLine + hookLine
    let s7 = "Set model to `Opus 5.5 (default)` for this session only" + hookLine
    let s10 = "Set model to `Sonnet 5.5` and saved as your default for new sessions\u{1B}[2m\u{1B}[22m\n"
        + "\u{1B}[2m     ANTHROPIC_MODEL is set to \u{1B}[22m`Opus 5.5`\u{1B}[2m \u{2014} new sessions use that while it is set\u{1B}[22m"

    check("B-4761 S1: a backticked effort is read", nativeModelEffort(inStdout: s1) == "high")
    check("B-4761 S2: ...with the hook's second line after it", nativeModelEffort(inStdout: s2) == "high")
    check("B-4761 S5: xhigh is xhigh, and not the shorter level inside it",
          nativeModelEffort(inStdout: s5) == "xhigh" && nativeModelEffort(inStdout: s5) != "high")
    check("B-4761 S6: max, with two appended lines", nativeModelEffort(inStdout: s6) == "max")
    check("B-4761 S3, S4, S7: a receipt with no level (a label with brackets included) reads nil",
          [s3, s4, s7].allSatisfy { nativeModelEffort(inStdout: $0) == nil })
    check("B-4761 S10: backticks around a model name in an ANSI receipt are not a level",
          nativeModelEffort(inStdout: s10) == nil)
    check("every level the enumeration holds is read when it is backticked",
          claudeEffortNames().allSatisfy {
              nativeModelEffort(inStdout: "Set model to `X` for this session only with `\($0)` effort") == $0
          })
    check("the old shape, with no backticks, still reads",
          nativeModelEffort(inStdout: "Set model to Opus 5 (1M context) and saved as your default "
              + "for new sessions with xhigh effort") == "xhigh")

    // End to end, through the watcher: the invocation record of the picker path carries no argument
    // (`<command-args></command-args>`), and the receipt after it is S2's.
    let invocation = #"{"type":"user","isSidechain":false,"timestamp":"\#(stamp(30))","message":{"role":"user","content":"<command-name>/model</command-name>\n<command-message>model</command-message>\n<command-args></command-args>"}}"#
    let receipt = #"{"type":"user","isSidechain":false,"timestamp":"\#(stamp(30))","message":{"role":"user","content":"<local-command-stdout>Set model to `Fable 5.2` for this session only with `high` effort\n換模型：claude-opus-5-5 -> claude-fable-5-2，重讀約 9.4 萬 token（估 US$1.50）</local-command-stdout>"}}"#
    let watcher = watcherAfterScanning([invocation, receipt])
    check("B-4761: the watcher keeps the level off a backticked receipt",
          watcher.lastModelCommandAt == launch.addingTimeInterval(30)
              && watcher.lastModelCommandEffort == "high" && watcher.lastModelCommandArgs == nil)
}
