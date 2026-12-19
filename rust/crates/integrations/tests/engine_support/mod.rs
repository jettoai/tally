#![allow(dead_code)]
//! Fixtures shared by the engine test files: a temporary home, receipt items, the old ledgers of an
//! installed Harness tools state.
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use tally_integrations::engine::{execute, plan, Options, Report, Scope};
use tally_integrations::ops::harness_io::sha256_hex as sha;
use tally_integrations::receipt::schema::{new_uuid, Edition, Item, Kind, Provider, State};
use tally_integrations::receipt::{store, Env};

pub const NOTIFY: &str = "/usr/local/bin/tally hook-notify claude";
pub const AGENT: &str = "/usr/local/bin/tally hook-agents SubagentStart";
pub const PROMPT: &str = "/usr/local/bin/tally hook-tally";
pub const STATUS: &str = "/usr/local/bin/tally statusline claude";
pub const CODEX: &str = "/usr/local/bin/tally codex-hook";
pub const SHIM: &str = "#!/bin/sh\n# tally-shim v2\nexec true\n";
pub const BLOCK: &str = "export A=1\n# >>> tally integration >>>\nexport PATH=\"$HOME/.tally/bin:$PATH\"\n# <<< tally integration <<<\n";

pub struct Fx {
    pub home: PathBuf,
    pub env: Env,
}

pub fn fx(name: &str) -> Fx {
    let dir = std::env::temp_dir().join(format!("tally-engine-{name}-{}", new_uuid()));
    fs::create_dir_all(dir.join(".tally")).unwrap();
    let home = fs::canonicalize(&dir).unwrap();
    let env = Env::new(home.clone(), "com.jetto.tally", Edition::Free, 1_796_601_600, "9.9.9");
    Fx { home, env }
}

impl Fx {
    pub fn p(&self, rel: &str) -> PathBuf {
        self.home.join(rel)
    }
    pub fn put(&self, rel: &str, text: impl AsRef<[u8]>) -> PathBuf {
        let path = self.p(rel);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, text).unwrap();
        path
    }
    pub fn json(&self, rel: &str, v: &Value) -> PathBuf {
        self.put(rel, pretty(v))
    }
    pub fn item(&self, component: &str, kind: Kind, target: &Path, spec: Value) -> Item {
        Item {
            id: format!("{component}:{}", target.display()),
            component: component.into(),
            owner: self.env.owner.clone(),
            edition: self.env.edition,
            provider: Provider::Claude,
            provider_home: None,
            kind,
            target: target.to_string_lossy().into_owned(),
            spec,
            before_hash: None,
            after_hash: None,
            backup: None,
            source: None,
            state: State::Installed,
            last_error: None,
            attempts: 0,
            extra: Default::default(),
        }
    }
    pub fn seed(&self, items: Vec<Item>) {
        let lock = store::acquire(&self.env.tally_dir).unwrap();
        let mut r = store::load(&self.env.tally_dir, self.env.now).unwrap();
        r.items = items;
        store::save(&lock, &mut r).unwrap();
    }
    pub fn states(&self) -> BTreeMap<String, (State, u32)> {
        let r = store::load(&self.env.tally_dir, 0).unwrap();
        r.items.into_iter().map(|i| (i.id, (i.state, i.attempts))).collect()
    }
    pub fn state_of(&self, component: &str, target: &Path) -> (State, u32) {
        self.states()[&format!("{component}:{}", target.display())]
    }
    pub fn run(&self, scope: &Scope) -> Report {
        let p = plan(&self.env, scope).unwrap();
        execute(&self.env, &p, &Options::new(&tally_link)).unwrap()
    }
}

pub fn tally_link(destination: &Path) -> bool {
    destination.to_string_lossy().contains("Tally.app")
}

pub fn pretty(v: &Value) -> Vec<u8> {
    let mut out = serde_json::to_vec_pretty(v).unwrap();
    out.push(b'\n');
    out
}

pub fn parsed(path: &Path) -> Value {
    serde_json::from_slice(&fs::read(path).unwrap()).unwrap()
}

pub fn hook(command: &str) -> Value {
    json!({"hooks": [{"type": "command", "command": command}]})
}

pub fn users() -> Value {
    json!({"matcher": "Bash", "hooks": [{"type": "command", "command": "/usr/bin/true"}]})
}

pub fn codex_group(timeout: i64) -> Value {
    json!({"matcher": "", "hooks": [{"type": "command", "command": CODEX, "timeout": timeout}]})
}

/// An installed Harness tools state under `<home>/.tally/harness` (the old receipt, two config
/// files with a backup each, a skill of ours and a skill another installation also owns).
pub struct Harness {
    pub skill: PathBuf,
    pub shared: PathBuf,
    pub claude_cfg: PathBuf,
    pub claude_before: Vec<u8>,
}

pub fn harness(fx: &Fx) -> Harness {
    let state = fx.p(".tally/harness");
    let hook_line = "# tally harness inbox hook '/usr/local/bin/tally' 'inbox' 'hook'";
    let skill_text = "# tally-harness skill\nfixture text\n";
    let group = json!({"matcher": "", "hooks": [{"type": "command", "command": hook_line, "timeout": 15}]});
    let definition = sha(json!({"event": "SessionStart", "matcher": "", "handler": group["hooks"][0]}).to_string().as_bytes());
    let (skill, shared) = (fx.put("hclaude/skills/tally-harness/SKILL.md", skill_text), fx.put("hagents/skills/tally-harness/SKILL.md", skill_text));
    let user_doc = json!({"model": "opus", "hooks": {"PreToolUse": [users()]}});
    let mut installed = user_doc.clone();
    installed["hooks"]["SessionStart"] = json!([group]);
    let (before, after) = (pretty(&user_doc), pretty(&installed));
    let claude_cfg = fx.put("hclaude/settings.json", &after);
    let backup = fx.put(".tally/harness/tools/backups/B1/0", &before);
    let files = json!([
        {"path": skill, "kind": "tools-skill", "afterHash": sha(skill_text.as_bytes())},
        {"path": shared, "kind": "tools-skill", "afterHash": sha(skill_text.as_bytes())},
        {"path": claude_cfg, "kind": "hooks", "beforeHash": sha(&before), "afterHash": sha(&after), "backup": backup},
    ]);
    let regs = json!([{"provider": "claude", "path": claude_cfg, "event": "SessionStart", "command": hook_line, "definitionHash": definition}]);
    fx.json(".tally/harness/tools/manifest.json", &json!({"schema": 1, "phase": "installed", "files": files, "registrations": regs,
        "configuration": {"claudeHomes": [fx.p("hclaude")], "codexHomes": [fx.p("hcodex")], "skillsRoot": fx.p("hagents/skills"), "stateRoot": state}}));
    let id = "a".repeat(64);
    fx.json(&format!(".tally/harness/{id}/manifest.json"), &json!({"schema": 1, "generation": "g", "phase": "installed", "executable": "/x",
        "hooks": [], "registrations": [], "links": [], "observations": {},
        "location": {"scope": "user", "sourceHome": fx.p("hclaude"), "targetHome": fx.p("hcodex"),
                     "sharedSkills": fx.p("hagents/skills"), "stateRoot": state, "identifier": id},
        "files": [{"path": shared, "kind": "shared-skill", "afterHash": "x"}]}));
    Harness { skill, shared, claude_cfg, claude_before: before }
}

