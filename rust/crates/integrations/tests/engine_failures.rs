#![cfg(unix)]
//! A failure of every executable kind and its recovery, a Harness skill the user edited, and what
//! the run leaves alone (package 7f, M1, M4, M5). Reads the files and the receipt back.
use serde_json::json;
use std::fs;
use std::os::unix::fs::{symlink, PermissionsExt};
use std::path::Path;
use tally_integrations::receipt::legacy::import_legacy;
use tally_integrations::receipt::schema::{Item, Kind, State};
use tally_integrations::receipt::store;
use tally_integrations::engine::Scope;

mod engine_support;
use engine_support::*;

/// Breaks one item, runs it beside an unrelated completion file, mends it and runs again.
fn fails_then_recovers(name: &str, item: impl Fn(&Fx) -> Item, harm: impl Fn(&Fx, &Item), mend: impl Fn(&Fx, &Item), then: State) {
    let fx = fx(name);
    let item = item(&fx);
    let sibling_file = fx.put("sibling/_tally", "#compdef tally\n# tally-completion\n");
    let sibling = fx.item("cliCompletion", Kind::CompletionFile, &sibling_file, json!({}));
    harm(&fx, &item);
    let mut items = vec![item.clone(), sibling.clone()];
    items.sort_by_key(|i| i.id.clone());
    fx.seed(items);
    let report = fx.run(&Scope::default());
    let failed = store::load(&fx.env.tally_dir, 0).unwrap().items.into_iter().find(|i| i.id == item.id).unwrap();
    assert_eq!((failed.state, failed.attempts), (State::Failed, 1), "{name}: {report:?}");
    assert!(failed.last_error.is_some(), "{name}: the error is recorded");
    assert!(!report.complete);
    assert_eq!(fx.state_of("cliCompletion", &sibling_file).0, State::Removed, "{name}: an independent item still goes");
    assert!(!sibling_file.exists());
    mend(&fx, &item);
    let report = fx.run(&Scope::default());
    assert_eq!(fx.state_of(&item.component, Path::new(&item.target)), (then, 2), "{name}: {report:?}");
    assert!(report.complete, "{name}: {report:?}");
}

#[test]
fn every_executable_kind_fails_on_its_own_and_recovers_on_the_next_run() {
    let bad_json = b"{ not json";
    // Settings hook, status line, MCP: a document that cannot be read is left as it is.
    for (name, component, kind, file) in [("hook", "claudeNotificationHook", Kind::SettingsHook, "s/settings.json"),
                                          ("status", "claudeStatusLine", Kind::StatusLine, "s/settings.json"),
                                          ("mcp", "claudeMCPServer", Kind::McpServer, "s/.claude.json")] {
        let good = match kind {
            Kind::SettingsHook => json!({"hooks": {"Notification": [hook(NOTIFY)]}}),
            Kind::StatusLine => json!({"statusLine": {"type": "command", "command": STATUS}}),
            _ => json!({"mcpServers": {"tally": {"command": "/x/tally", "args": ["mcp-serve"]}}}),
        };
        let (g, bytes) = (good.clone(), bad_json.to_vec());
        fails_then_recovers(name, |fx| { let p = fx.p(file); fx.item(component, kind, &p, json!({})) },
            |fx, i| { fx.put(file, &bytes); assert_eq!(fs::read(&i.target).unwrap(), bytes) },
            |fx, _| { fx.json(file, &g); }, State::Removed);
    }
    // Codex: a hooks file of the wrong shape; mended, our group goes.
    fails_then_recovers("codex", |fx| { let p = fx.p("c/hooks.json"); fx.item("codexSessionHooks", Kind::CodexHooks, &p, json!({"command": CODEX})) },
        |fx, _| { fx.json("c/hooks.json", &json!({"hooks": {"SessionStart": {"matcher": ""}}})); },
        |fx, _| { fx.json("c/hooks.json", &json!({"hooks": {"SessionStart": [codex_group(5)]}})); }, State::Removed);
    // Skill, prompt command, completion, shim: a file that is not text is not guessed at.
    for (name, component, kind, file, good) in [("skill", "claudeSkill", Kind::SkillFile, "s/skills/tally-skill/SKILL.md", "tally-skill v3\n"),
                                                ("command", "claudeTallyCommand", Kind::PromptCommand, "s/commands/tally.md", "tally-command v2\n"),
                                                ("completion", "cliCompletion", Kind::CompletionFile, "s/_tally", "#compdef tally\n# tally-completion\n"),
                                                ("shim", "claudeShim", Kind::ShimScript, "s/bin/claude", SHIM)] {
        fails_then_recovers(name, |fx| { let p = fx.p(file); fx.item(component, kind, &p, json!({})) },
            |fx, _| { fx.put(file, [0xff, 0xfe, 0x00]); },
            |fx, _| { fx.put(file, good); }, State::Removed);
    }
    // Zshenv block: half open is never guessed at.
    fails_then_recovers("zshenv", |fx| { let p = fx.p(".zshenv"); fx.item("shellProfile", Kind::ZshenvBlock, &p, json!({})) },
        |fx, _| { fx.put(".zshenv", "# >>> tally integration >>>\nexport X=1\n"); },
        |fx, _| { fx.put(".zshenv", BLOCK); }, State::Removed);
    // CLI link: a folder that cannot be searched; opened again, the link goes.
    fails_then_recovers("link", |fx| { fs::create_dir_all(fx.p("bin")).unwrap(); let p = fx.p("bin/tally"); symlink("/Applications/Tally.app/x", &p).unwrap();
                                       fx.item("cliTool", Kind::CliSymlink, &p, json!({})) },
        |fx, _| { fs::set_permissions(fx.p("bin"), fs::Permissions::from_mode(0)).unwrap(); },
        |fx, _| { fs::set_permissions(fx.p("bin"), fs::Permissions::from_mode(0o755)).unwrap(); }, State::Removed);
}

#[test]
fn harness_a_skill_the_user_edited_fails_and_is_removed_once_it_is_back_as_installed() {
    let fx = fx("harness");
    let h = harness(&fx);
    import_legacy(&fx.env).unwrap();
    let edited = "# tally-harness skill\nthe user's own notes\n";
    fs::write(&h.skill, edited).unwrap();
    let report = fx.run(&Scope::default());
    assert!(!report.complete && report.retired.is_empty(), "{report:?}");
    assert_eq!(fx.state_of("harnessTools", &h.skill), (State::Failed, 1));
    assert_eq!(fs::read_to_string(&h.skill).unwrap(), edited, "the edited skill is left alone");
    assert_eq!(fx.state_of("harnessTools", &h.claude_cfg).0, State::Removed, "the other files still went");
    assert!(fx.p(".tally/harness/tools/manifest.json").exists(), "the old receipt stays as the retry list");
    fs::write(&h.skill, "# tally-harness skill\nfixture text\n").unwrap();
    let report = fx.run(&Scope::default());
    assert!(report.complete, "{report:?}");
    assert_eq!(fx.state_of("harnessTools", &h.skill), (State::Removed, 2));
    assert_eq!(report.retired, ["harness-tools"]);
    assert!(h.shared.exists() && !h.skill.exists());
}

#[test]
fn foreign_data_survives_the_run_and_the_manifest_that_cannot_be_read_is_refused_untouched() {
    let fx = fx("foreign");
    let doc = json!({"hooks": {"Notification": [hook(NOTIFY), users()]}, "mcpServers": {"tally": {"command": "/x/other-thing"}}});
    let settings = fx.json("a/.claude/settings.json", &doc);
    let claude_json = fx.json("a/.claude.json", &json!({"mcpServers": {"tally": {"command": "/x/other-thing", "args": ["serve"]}}}));
    let mcp_before = fs::read(&claude_json).unwrap();
    fx.seed(vec![fx.item("claudeNotificationHook", Kind::SettingsHook, &settings, json!({})),
                 fx.item("claudeMCPServer", Kind::McpServer, &claude_json, json!({}))]);
    // A manifest the projector refuses (not a JSON object): the run still removes, and says why.
    let manifest = fx.put(".tally/manifest.json", "[1, 2]");
    let report = fx.run(&Scope::default());
    assert_eq!(fs::read(&manifest).unwrap(), b"[1, 2]", "refused with its bytes untouched");
    assert!(report.problems.iter().any(|p| p.contains("manifest projection")), "{report:?}");
    assert!(!report.complete);
    assert_eq!(parsed(&settings)["hooks"]["Notification"], json!([users()]));
    assert_eq!(parsed(&settings)["mcpServers"], doc["mcpServers"], "the user's server of the same name is not ours");
    assert_eq!(fs::read(&claude_json).unwrap(), mcp_before);
    assert_eq!(fx.state_of("claudeMCPServer", &claude_json).0, State::KeptForeign);
}
