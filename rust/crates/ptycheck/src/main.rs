fn main() {
    let args: Vec<String> = std::env::args().collect();
    match args.get(1).map(String::as_str) {
        Some("live-agent") => tally_ptycheck::live_upgrade::actor(),
        Some("live-upgrade") if args.len() == 3 => std::process::exit(tally_ptycheck::live_upgrade::run(&args[2])),
        Some("claude-identity-probe") if args.len() == 5 => std::process::exit(tally_ptycheck::claude_probe::cli(&args[2], &args[3], &args[4])),
        Some("sentinel") if args.len() >= 4 => std::process::exit(tally_ptycheck::claude_sandbox::sentinel(&args[2..])),
        Some("claude-settings-matrix") if args.len() >= 3 => std::process::exit(tally_ptycheck::claude_settings_matrix::cli(&args[2], args.get(3).map(String::as_str).unwrap_or("all"))),
        Some("codex-selfupdate") if args.len() == 4 && args[3] == "image-replacement" => std::process::exit(tally_ptycheck::codex_image_replacement::run(&args[2])),
        Some("codex-selfupdate") if args.len() == 3 => std::process::exit(tally_ptycheck::codex_selfupdate::run(&args[2])),
        Some("codex-first-prompt") if args.len() >= 4 => std::process::exit(tally_ptycheck::codex_first_prompt::run(&args[2], &args[3], args.get(4).map(String::as_str).unwrap_or("all"))),
        Some("codex-osc-capture") if args.len() == 5 => std::process::exit(tally_ptycheck::codex_osc_capture::run(&args[2], &args[3], &args[4])),
        Some("claude-identity") if args.len() >= 3 => std::process::exit(tally_ptycheck::claude_identity::cli(&args[2], args.get(3).map(String::as_str).unwrap_or("all"))),
        Some("cap-resume") if args.len() >= 3 => std::process::exit(tally_ptycheck::capresume_cli(&args[2], args.get(3).map(String::as_str).unwrap_or("all"))),
        Some("gemini-send") if args.len() >= 3 => std::process::exit(tally_ptycheck::geminisend_cli(&args[2], args.get(3).map(String::as_str).unwrap_or("all"))),
        Some("handoff-exit") if args.len() >= 3 => std::process::exit(tally_ptycheck::handoffexit_cli(&args[2], args.get(3).map(String::as_str).unwrap_or("all"))),
        Some("login-claim") if args.len() >= 3 => std::process::exit(tally_ptycheck::loginclaim_cli(&args[2], args.get(3).map(String::as_str).unwrap_or("all"))),
        Some("window-status") if args.len() == 3 || (args.len() == 5 && args[3] == "--evidence") => std::process::exit(tally_ptycheck::window_status::run(&args[2], args.get(4).map(String::as_str))),
        Some("prompt-cwd") if args.len() == 3 => std::process::exit(tally_ptycheck::promptcwd::cli(&args[2])),
        // The stand-in supervisor and Claude Code that `prompt-cwd` starts from copies of this binary.
        Some("prompt-cwd-supervisor" | "prompt-cwd-child") if args.len() == 7 => std::process::exit(tally_ptycheck::promptcwd::actor(&args[1..])),
        _ => {
            eprintln!("usage: tally-ptycheck codex-selfupdate <test executable>\n       tally-ptycheck codex-first-prompt <test executable> <tally binary> [all|positive|unsupervised|dialog|human-input|ambiguous|pid-reused|bound]\n       tally-ptycheck claude-identity <tally binary> [all|hook-startup-switch|hook-handoff|hook-cap|hook-panel|hook-resume|hook-picker|hook-early-pid|hook-late-file|hook-clear-twice|hook-clear-old-request|hook-clear-new-request|hook-fresh-old-request|hook-fork|hook-background-fork|hook-compact|hook-old-generation|hook-other-child|hook-disabled|hook-managed-only|hook-settings-inline|hook-settings-path|hook-settings-unsafe|hook-statusline-coexist|hook-conflict|hook-invalid-report|hook-last-look]\n       tally-ptycheck prompt-cwd <tally binary>\n       tally-ptycheck cap-resume <tally binary> [all|positive|old-cap|no-pane|no-notice|wrong-account|draft|permission|positive-idle|draft-idle]\n       tally-ptycheck gemini-send <tally binary> [all|smoke|half-text|draft|working|permission|scrolled|foreground|no-box|enter-no-effect|menu|bang|old-version|ambiguous|two-senders]\n       tally-ptycheck handoff-exit <tally binary> [all|exit17|exit0|kill9|barrier|writefails|already|startmode|auto|handoff|cap|late|edge120|edge121|unreaped|term|spawnfail|selfupdate|logfails|retry|codexexit|codexkill|codexmismatch|codexlate|resume-last-ran|bare-pin|orphan-switch|orphan-both|orphan-superseded|orphan-strict|strict-last-ran|strict-pin|resume-picker|sibling-file|unknown-switch|unknown-handoff|unknown-cap|unknown-no-file|sibling-only|unknown-late-report|unknown-panel|unknown-late-request|unknown-superseded|unknown-cap-recovered|picker-chosen-silent|unknown-clear|explicit-fresh|named-guess|named-sibling|named-late|hook-bind|hook-clear|hook-hold]\n       tally-ptycheck login-claim <tally binary> [all|displaced|holds]\n       tally-ptycheck window-status <test executable> [--evidence <dir>]");
            std::process::exit(2);
        }
    }
}
