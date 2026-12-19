#![cfg(unix)]
//! The removal engine (package 7f): the whole run from the four old ledgers, signed-out accounts
//! and one-physical-file dedup, former names and places, partial scopes and the two-shim order, a
//! stale plan, owner conflicts, and a failure with its recovery for every executable kind. Every
//! "kept" claim reads the file or the receipt back.
use serde_json::{json, Value};
use std::fs;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use tally_integrations::engine::{execute, plan, resume, Error, Options, Scope, EXECUTABLE};
use tally_integrations::receipt::legacy::import_legacy;
use tally_integrations::receipt::schema::{Edition, Kind, State};
use tally_integrations::receipt::store;

mod engine_support;
use engine_support::*;

struct Tree {
    settings_a: PathBuf,
    settings_b: PathBuf,
    claude_json: PathBuf,
    skill: PathBuf,
    skill_former: PathBuf,
    command: PathBuf,
    command_former: PathBuf,
    completion: PathBuf,
    link: PathBuf,
    shim_claude: PathBuf,
    shim_codex: PathBuf,
    zshenv: PathBuf,
    codex_a: PathBuf,
    codex_b: PathBuf,
    harness: Harness,
}

/// Every executable kind installed for two Claude accounts (B is signed out: only the old ledger
/// still names it), two Codex homes and Harness tools, with the four old ledgers written.
fn tree(fx: &Fx) -> Tree {
    let settings = |extra: Value| {
        let mut doc = json!({"model": "opus", "hooks": {
            "PreToolUse": [users()], "Notification": [hook(NOTIFY)], "SubagentStart": [hook(AGENT)],
            "UserPromptExpansion": [{"matcher": "tally", "hooks": hook(PROMPT)["hooks"]}]}});
        doc.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        doc
    };
    let settings_a = fx.json("a/.claude/settings.json", &settings(json!({"statusLine": {"type": "command", "command": STATUS}})));
    let settings_b = fx.json("b/.claude/settings.json", &settings(json!({})));
    let claude_json = fx.json("a/.claude.json", &json!({"mcpServers": {"tally": {"command": "/x/tally", "args": ["mcp-serve"]},
        "other": {"command": "/x/other"}}}));
    let skill = fx.put("a/.claude/skills/tally-skill/SKILL.md", "x\ntally-skill v3\n");
    let skill_former = fx.put("a/.claude/skills/tally/SKILL.md", "x\ntally-skill v1\n");
    let command = fx.put("a/.claude/commands/tally.md", "x\ntally-command v2\n");
    let command_former = fx.put("a/.claude/commands/tally-model.md", "x\ntally-command v1\n");
    let completion = fx.put("zfunc/_tally", "#compdef tally\n# tally-completion\n");
    fs::create_dir_all(fx.p("usr-local-bin")).unwrap();
    let link = fx.p("usr-local-bin/tally");
    symlink("/Applications/Tally.app/Contents/MacOS/tally", &link).unwrap();
    let (shim_claude, shim_codex) = (fx.put(".tally/bin/claude", SHIM), fx.put(".tally/bin/codex", SHIM));
    let zshenv = fx.put(".zshenv", BLOCK);
    let (codex_a, codex_b) = (
        fx.json("a/.codex/hooks.json", &json!({"hooks": {"SessionStart": [codex_group(5), users()], "Stop": [users()]}})),
        fx.json("b/.codex/hooks.json", &json!({"hooks": {"SessionStart": [codex_group(5)]}})),
    );
    fx.json(".tally/codex-session-hooks.json", &json!({"command": CODEX, "paths": [codex_a, codex_b]}));
    let entry = |paths: Vec<&Path>| json!({"paths": paths, "installedAt": "t", "appVersion": "1"});
    fx.json(".tally/manifest.json", &json!({
        "cliTool": entry(vec![&link]),
        "claudeShim": entry(vec![&shim_claude, &zshenv]),
        "codexShim": entry(vec![&shim_codex, &zshenv]),
        "claudeStatusLine": entry(vec![&settings_a]),
        "claudeNotificationHook": entry(vec![&settings_a, &settings_b]),
        "claudeAgentHooks": entry(vec![&settings_a]),
        "claudeTallyHook": entry(vec![&settings_a]),
        "claudeSkill": entry(vec![&skill]),
        "claudeTallyCommand": entry(vec![&command]),
        "claudeMCPServer": entry(vec![&claude_json]),
        "cliCompletion": entry(vec![&completion]),
        "sharedHarness": entry(vec![Path::new("/shared/harness")]),
        "poolSkill": {"paths": ["/pool"], "installedAt": "t", "appVersion": "1", "future": [1, 2]},
    }));
    let harness = harness(fx);
    Tree { settings_a, settings_b, claude_json, skill, skill_former, command, command_former, completion, link,
           shim_claude, shim_codex, zshenv, codex_a, codex_b, harness }
}

#[test]
fn the_whole_engine_runs_every_executable_kind_from_the_four_old_ledgers() {
    let fx = fx("whole");
    let t = tree(&fx);
    let foreign_server = parsed(&t.claude_json)["mcpServers"]["other"].clone();
    import_legacy(&fx.env).unwrap();
    let before = fx.states();

    // F13: the plan lists every executable kind, in the order that matters, and keeps the rest.
    let p = plan(&fx.env, &Scope::default()).unwrap();
    let receipt = store::load(&fx.env.tally_dir, 0).unwrap();
    let kind_of = |id: &String| receipt.items.iter().find(|i| i.id == *id).unwrap().kind;
    for kind in EXECUTABLE {
        assert!(p.ids.iter().any(|id| kind_of(id) == kind), "{kind:?} is not in the plan");
    }
    let position = |k: Kind| p.ids.iter().position(|id| kind_of(id) == k).unwrap();
    assert!(position(Kind::CompletionFile) < position(Kind::CliSymlink), "completion before the CLI link");
    assert!(position(Kind::ShimScript) < position(Kind::ZshenvBlock), "both shims before the block");
    let skipped: Vec<_> = p.skipped.iter().map(|s| kind_of(&s.id)).collect();
    assert!(skipped.contains(&Kind::SharedLink) && skipped.contains(&Kind::UnknownLegacy));
    assert!(p.skipped.iter().all(|s| !p.ids.contains(&s.id)));

    // F14: one run.
    let report = execute(&fx.env, &p, &Options::new(&tally_link)).unwrap();
    assert!(report.complete, "{report:?}");
    assert!(report.waiting.is_empty() && report.problems.is_empty(), "{report:?}");
    assert_eq!(report.retired, ["codex-hooks", "harness-tools"]);
    for (id, state) in &report.items {
        assert!(matches!(state, State::Removed | State::KeptForeign), "{id} ended {state:?}");
    }
    let after = fx.states();
    for id in &p.ids {
        assert_eq!(after[id].1, before[id].1 + 1, "{id} was attempted once");
    }
    // The files: ours gone, everything beside it as it was.
    assert_eq!(parsed(&t.settings_a)["hooks"], json!({"PreToolUse": [users()]}));
    // The signed-out account B is in the ledger for the notification hook only; nothing else of it is touched.
    let b = parsed(&t.settings_b);
    assert!(b["hooks"].get("Notification").is_none() && b["hooks"]["SubagentStart"].is_array() && b["hooks"]["UserPromptExpansion"].is_array());
    assert_eq!(b["hooks"]["PreToolUse"], json!([users()]));
    assert_eq!(parsed(&t.settings_a)["model"], "opus");
    assert!(parsed(&t.settings_a).get("statusLine").is_none());
    assert_eq!(parsed(&t.claude_json), json!({"mcpServers": {"other": foreign_server}}));
    for gone in [&t.skill, &t.skill_former, &t.command, &t.command_former, &t.completion, &t.shim_claude, &t.shim_codex] {
        assert!(!gone.exists(), "{} should be gone", gone.display());
    }
    assert!(fs::symlink_metadata(&t.link).is_err());
    assert_eq!(fs::read_to_string(&t.zshenv).unwrap(), "export A=1\n");
    assert_eq!(parsed(&t.codex_a)["hooks"], json!({"SessionStart": [users()], "Stop": [users()]}));
    assert_eq!(parsed(&t.codex_b)["hooks"], json!({}));
    assert!(!fx.p(".tally/codex-session-hooks.json").exists(), "the old Codex receipt is retired");
    // Harness: restored from the backup, the shared skill kept, the old receipt archived.
    let h = &t.harness;
    assert_eq!(fs::read(&h.claude_cfg).unwrap(), h.claude_before);
    assert!(!h.skill.exists() && h.shared.exists());
    assert!(!fx.p(".tally/harness/tools/manifest.json").exists());
    assert!(fx.p(&format!(".tally/harness/tools/removed-{}.json", report.op_id)).exists());
    // The old manifest: what went left it, the rest (an unknown key included) is as it was.
    let manifest = parsed(&fx.p(".tally/manifest.json"));
    let mut keys: Vec<&String> = manifest.as_object().unwrap().keys().collect();
    keys.sort();
    assert_eq!(keys, ["poolSkill", "sharedHarness"]);
    assert_eq!(manifest["poolSkill"], json!({"paths": ["/pool"], "installedAt": "t", "appVersion": "1", "future": [1, 2]}));
    let receipt = store::load(&fx.env.tally_dir, 0).unwrap();
    assert!(receipt.items.iter().any(|i| i.kind == Kind::UnknownLegacy && i.component == "poolSkill" && i.state == State::KeptForeign));
    assert!(receipt.items.iter().any(|i| i.kind == Kind::SharedLink && i.state == State::Installed));

    // Done is done: nothing left to plan, nothing to resume.
    assert!(plan(&fx.env, &Scope::default()).unwrap().ids.is_empty());
    assert!(resume(&fx.env, &Options::new(&tally_link)).unwrap().items.is_empty());
}

#[test]
fn a_signed_out_account_is_reached_through_the_receipt_and_one_physical_file_is_edited_once() {
    let fx = fx("accounts");
    let doc = json!({"hooks": {"Notification": [hook(NOTIFY)], "Stop": [users()]}});
    let b = fx.json("b/.claude/settings.json", &doc);
    let a = fx.json("a/.claude/settings.json", &doc);
    let alias = fx.p("b-alias.json");
    symlink(&b, &alias).unwrap();
    // The receipt remembers B (signed out) and an alias spelling of it; A is a candidate the caller found.
    let remembered = [fx.item("claudeNotificationHook", Kind::SettingsHook, &b, json!({})),
                      fx.item("claudeNotificationHook", Kind::SettingsHook, &alias, json!({}))];
    fx.seed(remembered.to_vec());
    let scope = Scope { components: None, candidates: vec![fx.item("claudeNotificationHook", Kind::SettingsHook, &a, json!({}))] };
    let p = plan(&fx.env, &scope).unwrap();
    assert_eq!(p.ids.len(), 3, "the union of the receipt and the current account");
    let report = execute(&fx.env, &p, &Options::new(&tally_link)).unwrap();
    assert!(report.complete, "{report:?}");
    for f in [&a, &b] {
        assert_eq!(parsed(f)["hooks"], json!({"Stop": [users()]}));
    }
    // The alias is the same file: it takes the first result (`removed`), it did not run again (that
    // would have found nothing and said `absent`).
    assert_eq!(fx.state_of("claudeNotificationHook", &b).0, State::Removed);
    assert_eq!(fx.state_of("claudeNotificationHook", &alias).0, State::Removed);
    assert_eq!(fx.state_of("claudeNotificationHook", &a).0, State::Removed);
}

#[test]
fn former_names_and_places_are_removed_with_the_item() {
    let fx = fx("former");
    let skill = fx.p("c/.claude/skills/tally-skill/SKILL.md");
    let former_skill = fx.put("c/.claude/skills/tally/SKILL.md", "tally-skill v1\n");
    let command = fx.p("c/.claude/commands/tally.md");
    let former_command = fx.put("c/.claude/commands/tally-switch.md", "tally-command v1\n");
    let user_command = fx.put("c/.claude/commands/mine.md", "my own\n");
    fx.seed(vec![fx.item("claudeSkill", Kind::SkillFile, &skill, json!({})),
                 fx.item("claudeTallyCommand", Kind::PromptCommand, &command, json!({"formerNames": ["tally-switch"]}))]);
    let report = fx.run(&Scope::default());
    assert!(report.complete, "{report:?}");
    assert!(!former_skill.exists() && !former_command.exists());
    assert_eq!(fs::read_to_string(&user_command).unwrap(), "my own\n", "the user's own command stays");
    assert_eq!(fx.state_of("claudeSkill", &skill).0, State::Removed);
    assert_eq!(fx.state_of("claudeTallyCommand", &command).0, State::Removed);
}

#[test]
fn the_zshenv_block_waits_for_the_other_shim_and_goes_on_the_second_run() {
    let fx = fx("shims");
    let (claude, codex) = (fx.put(".tally/bin/claude", SHIM), fx.put(".tally/bin/codex", SHIM));
    let zshenv = fx.put(".zshenv", BLOCK);
    fx.seed(vec![fx.item("claudeShim", Kind::ShimScript, &claude, json!({})), fx.item("codexShim", Kind::ShimScript, &codex, json!({})),
                 fx.item("shellProfile", Kind::ZshenvBlock, &zshenv, json!({}))]);
    let only = |c: &str| Scope { components: Some(vec![c.into()]), candidates: vec![] };

    let first = fx.run(&only("claudeShim"));
    assert!(!claude.exists() && codex.exists());
    assert_eq!(fs::read_to_string(&zshenv).unwrap(), BLOCK, "the other shim still needs the PATH block");
    assert_eq!(fx.state_of("shellProfile", &zshenv).0, State::Installed, "owed, not a final `kept-foreign`");
    assert_eq!(first.waiting.len(), 1);
    assert!(!first.complete);
    assert_eq!(fx.state_of("codexShim", &codex), (State::Installed, 0), "outside the scope, untouched");

    let second = fx.run(&only("codexShim"));
    assert!(second.complete && second.waiting.is_empty(), "{second:?}");
    assert!(!codex.exists());
    assert_eq!(fs::read_to_string(&zshenv).unwrap(), "export A=1\n", "the block went with the last shim");
    assert_eq!(fx.state_of("shellProfile", &zshenv).0, State::Removed);
}

#[test]
fn a_partial_scope_keeps_the_old_receipts_and_a_foreign_link_stays() {
    let fx = fx("scope");
    let t = tree(&fx);
    import_legacy(&fx.env).unwrap();
    let only = |c: &[&str]| Scope { components: Some(c.iter().map(|s| s.to_string()).collect()), candidates: vec![] };
    let report = fx.run(&only(&["claudeSkill"]));
    assert!(report.complete && report.retired.is_empty(), "{report:?}");
    assert!(!t.skill.exists());
    assert!(parsed(&t.settings_a)["hooks"]["Notification"].is_array(), "outside the scope");
    assert!(fx.p(".tally/codex-session-hooks.json").exists() && fx.p(".tally/harness/tools/manifest.json").exists());
    assert_eq!(fx.state_of("codexSessionHooks", &t.codex_a), (State::Installed, 0));
    let report = fx.run(&only(&["codexSessionHooks"]));
    assert_eq!(report.retired, ["codex-hooks"], "every path of the old Codex receipt was in this scope");
    assert!(fx.p(".tally/harness/tools/manifest.json").exists());

    // A Homebrew link at the CLI path is not taken, and says so.
    fs::remove_file(&t.link).unwrap();
    symlink("/opt/homebrew/bin/tally", &t.link).unwrap();
    let report = fx.run(&only(&["cliTool"]));
    assert_eq!(fs::read_link(&t.link).unwrap(), Path::new("/opt/homebrew/bin/tally"));
    assert!(report.items.iter().any(|(_, s)| *s == State::KeptForeign));
}

#[test]
fn a_plan_made_against_an_older_receipt_is_refused() {
    let fx = fx("stale");
    let file = fx.put("a/completion", "#compdef tally\n# tally-completion\n");
    // No receipt yet: the plan says "none", and a receipt that appears afterwards makes it stale.
    let first = plan(&fx.env, &Scope { components: None, candidates: vec![fx.item("cliCompletion", Kind::CompletionFile, &file, json!({}))] }).unwrap();
    assert!(first.generation.is_none());
    fx.seed(vec![fx.item("claudeSkill", Kind::SkillFile, &fx.p("none/SKILL.md"), json!({}))]);
    let r = execute(&fx.env, &first, &Options::new(&tally_link));
    assert!(matches!(r, Err(Error::StalePlan)), "{r:?}");
    assert!(file.exists(), "a refused plan touches nothing");
    // With a receipt: any change to it after the plan makes the plan stale.
    let second = plan(&fx.env, &Scope::default()).unwrap();
    let again = plan(&fx.env, &Scope::default()).unwrap();
    execute(&fx.env, &again, &Options::new(&tally_link)).unwrap();
    let r = execute(&fx.env, &second, &Options::new(&tally_link));
    assert!(matches!(r, Err(Error::StalePlan)), "{r:?}");
}

#[test]
fn a_candidate_with_another_owner_is_refused_not_merged() {
    let fx = fx("owner");
    let file = fx.put("a/completion", "#compdef tally\n# tally-completion\n");
    let have = fx.item("cliCompletion", Kind::CompletionFile, &file, json!({}));
    fx.seed(vec![have.clone()]);
    let mut other = have.clone();
    other.owner = "someone.else".into();
    let r = plan(&fx.env, &Scope { components: None, candidates: vec![other] });
    assert!(matches!(&r, Err(Error::OwnerConflict(id)) if *id == have.id), "{r:?}");
    let mut pro = have;
    pro.edition = Edition::Pro;
    pro.id = "other-id".into();
    assert!(matches!(plan(&fx.env, &Scope { components: None, candidates: vec![pro] }), Err(Error::OwnerConflict(_))));
    assert!(file.exists());
}

