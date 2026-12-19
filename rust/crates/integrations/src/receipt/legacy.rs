//! The four old ledgers, read into unified items, and the projector that writes the old
//! `manifest.json` back the way Swift's `IntegrationsStore.writeManifest` would.
//!  * `~/.tally/manifest.json`                  component key -> {paths, installedAt, appVersion}
//!  * `~/.tally/harness/tools/manifest.json`    Harness tools receipt (files, registrations)
//!  * `~/.tally/codex-session-hooks.json`       {command, paths}
//!  * `~/.tally/harness/<id>/manifest.json`     a shared harness install; read as kept-foreign only
//! Old files are only ever read. A key this code does not know becomes an `unknown-legacy` item that
//! is kept and listed, never dropped (fail-closed).
use super::schema::{Item, Kind, Provider, Source, State};
use super::{iso8601, store, Env, Error};
use crate::json::scan::parse_foundation;
use crate::json::value::Json;
use serde_json::{json, Value};
use std::path::Path;

mod projection;
pub use projection::{project_manifest, project_manifest_file, replace_if_unchanged, write_manifest, ProjectError};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Class {
    One(Kind, Provider),
    /// Paths are `[script, .zshenv]`; the `.zshenv` block is one item shared by both shims.
    Shim(Provider),
    /// Recorded in `manifest.json` too, but the Codex receipt file carries the paths.
    CodexRef,
}

/// Every component key the Swift app writes to `manifest.json`. The truth-table test
/// (tests/truth_table.rs) derives the same set from the Swift sources and compares both ways.
pub const KEYS: &[(&str, Class)] = &[
    ("cliTool", Class::One(Kind::CliSymlink, Provider::System)),
    ("claudeShim", Class::Shim(Provider::Claude)),
    ("codexShim", Class::Shim(Provider::Codex)),
    ("claudeStatusLine", Class::One(Kind::StatusLine, Provider::Claude)),
    ("claudeNotificationHook", Class::One(Kind::SettingsHook, Provider::Claude)),
    ("claudeAgentHooks", Class::One(Kind::SettingsHook, Provider::Claude)),
    ("claudeKnockHooks", Class::One(Kind::SettingsHook, Provider::Claude)),
    ("claudeArtifactHook", Class::One(Kind::SettingsHook, Provider::Claude)),
    ("claudeTallyHook", Class::One(Kind::SettingsHook, Provider::Claude)),
    ("claudeSkill", Class::One(Kind::SkillFile, Provider::Claude)),
    ("claudeTallyCommand", Class::One(Kind::PromptCommand, Provider::Claude)),
    ("claudeMCPServer", Class::One(Kind::McpServer, Provider::Claude)),
    ("cliCompletion", Class::One(Kind::CompletionFile, Provider::System)),
    ("sharedHarness", Class::One(Kind::SharedLink, Provider::Claude)),
    ("codexSessionHooks", Class::CodexRef),
];

/// Keys the app wrote before the prompt commands were renamed to `/tally` (`claudeTallyCommand`,
/// `claudeTallyHook`); machines that were never cleaned still carry them. The current code no
/// longer writes them, so they stay out of `KEYS` (the truth table is "what Swift writes") but
/// import and projection treat them like their successors.
pub const FORMER_KEYS: &[(&str, Class)] = &[
    ("claudeModelCommand", Class::One(Kind::PromptCommand, Provider::Claude)),
    ("claudeSwitchCommand", Class::One(Kind::PromptCommand, Provider::Claude)),
    ("claudeModelHook", Class::One(Kind::SettingsHook, Provider::Claude)),
    ("claudeSwitchHook", Class::One(Kind::SettingsHook, Provider::Claude)),
];

pub fn classify(key: &str) -> Option<Class> {
    KEYS.iter().chain(FORMER_KEYS).find(|(k, _)| *k == key).map(|(_, c)| *c)
}

/// What the prompt command answered to before (IntegrationsTallyCommand.swift `formerNames`).
// ponytail: copied by hand, only the Tally command pair has one; read it from the Swift source
// when a second prompt command appears.
pub const FORMER_NAMES: [&str; 3] = ["tally-account", "tally-model", "tally-switch"];

#[derive(Debug, Default)]
pub struct Imported {
    pub items: Vec<Item>,
    /// Keys of `manifest.json` this code does not know (kept as `unknown-legacy`).
    pub unknown_keys: Vec<String>,
    /// Ledger files that exist but could not be read as the shape they should have.
    pub unreadable: Vec<String>,
}

fn make(env: &Env, component: &str, kind: Kind, provider: Provider, target: &str, spec: Value,
        source: &str, state: State) -> Item {
    let provider_home = (provider == Provider::Claude && target.ends_with("/settings.json")
        || provider == Provider::Codex && target.ends_with("/hooks.json"))
    .then(|| Path::new(target).parent().map(|p| p.to_string_lossy().into_owned()))
    .flatten();
    Item {
        id: format!("{component}:{target}"),
        component: component.to_string(),
        owner: env.owner.clone(),
        edition: env.edition,
        provider,
        provider_home,
        kind,
        target: target.to_string(),
        spec,
        before_hash: None,
        after_hash: None,
        backup: None,
        source: Some(Source { legacy: source.to_string() }),
        state,
        last_error: None,
        attempts: 0,
        extra: Default::default(),
    }
}

fn push(items: &mut Vec<Item>, item: Item) {
    match items.iter_mut().find(|i| i.id == item.id) {
        // A shared item (the `.zshenv` block) remembers every ledger entry that named it.
        Some(have) => {
            if let (Some(a), Some(b)) = (&mut have.source, &item.source) {
                if !a.legacy.split(',').any(|s| s == b.legacy) {
                    a.legacy = format!("{},{}", a.legacy, b.legacy);
                }
            }
        }
        None => items.push(item),
    }
}

fn string_list(v: Option<&Value>) -> Option<Vec<String>> {
    v?.as_array()?.iter().map(|x| x.as_str().map(str::to_string)).collect()
}

fn import_manifest(env: &Env, doc: &serde_json::Map<String, Value>, out: &mut Imported) {
    for (key, entry) in doc {
        let source = format!("manifest.json#{key}");
        let paths = string_list(entry.get("paths"));
        let (Some(class), Some(paths)) = (classify(key), paths) else {
            // Unknown key, or a known one whose entry is not {paths: [strings]}: keep it as it is.
            out.unknown_keys.push(key.clone());
            #[cfg(not(feature = "mutant-dropunknown"))]
            push(&mut out.items, make(env, key, Kind::UnknownLegacy, Provider::System, "", json!({ "entry": entry }),
                                      &source, State::KeptForeign));
            continue;
        };
        match class {
            Class::CodexRef => {}
            Class::One(kind, provider) => {
                let spec = if kind == Kind::PromptCommand { json!({ "formerNames": FORMER_NAMES }) } else { json!({}) };
                for p in &paths {
                    push(&mut out.items, make(env, key, kind, provider, p, spec.clone(), &source, State::Installed));
                }
            }
            Class::Shim(provider) => {
                for p in &paths {
                    let item = if p.ends_with(".zshenv") {
                        make(env, "shellProfile", Kind::ZshenvBlock, Provider::Shell, p, json!({}), &source, State::Installed)
                    } else {
                        make(env, key, Kind::ShimScript, provider, p, json!({}), &source, State::Installed)
                    };
                    push(&mut out.items, item);
                }
            }
        }
    }
}

fn import_codex(env: &Env, doc: &Value, out: &mut Imported) {
    let (Some(command), Some(paths)) = (doc.get("command").and_then(Value::as_str), string_list(doc.get("paths")))
    else {
        return out.unreadable.push("codex-session-hooks.json".into());
    };
    for p in &paths {
        push(&mut out.items, make(env, "codexSessionHooks", Kind::CodexHooks, Provider::Codex, p,
                                  json!({ "command": command }), "codex-session-hooks.json", State::Installed));
    }
}

fn import_harness_tools(env: &Env, doc: &Value, out: &mut Imported) {
    let source = "harness/tools/manifest.json";
    let (Some(files), Some(regs)) = (doc.get("files").and_then(Value::as_array),
                                     doc.get("registrations").and_then(Value::as_array))
    else {
        return out.unreadable.push(source.into());
    };
    let state = if doc.get("phase").and_then(Value::as_str) == Some("removing") { State::Removing } else { State::Installed };
    let mut matched = vec![false; regs.len()];
    for file in files {
        let Some(path) = file.get("path").and_then(Value::as_str) else {
            return out.unreadable.push(source.into());
        };
        let mine: Vec<&Value> = regs.iter().enumerate()
            .filter(|(_, r)| r.get("path").and_then(Value::as_str) == Some(path))
            .map(|(i, r)| { matched[i] = true; r }).collect();
        let text = |k: &str| file.get(k).and_then(Value::as_str).map(str::to_string);
        let mut item = make(env, "harnessTools", Kind::HarnessFile, Provider::System, path,
                            json!({ "fileKind": file.get("kind"), "registrations": mine }), source, state);
        (item.before_hash, item.after_hash, item.backup) = (text("beforeHash"), text("afterHash"), text("backup"));
        push(&mut out.items, item);
    }
    for (reg, _) in regs.iter().zip(&matched).filter(|(_, m)| !**m) {
        let field = |k: &str| reg.get(k).and_then(Value::as_str).unwrap_or("");
        let target = format!("{}:{}:{}", field("provider"), field("path"), field("event"));
        push(&mut out.items, make(env, "harnessTools", Kind::UnknownLegacy, Provider::System, &target,
                                  json!({ "registration": reg }), source, State::KeptForeign));
    }
}

fn import_installs(env: &Env, out: &mut Imported) {
    let Ok(dirs) = std::fs::read_dir(env.tally_dir.join("harness")) else { return };
    let mut ids: Vec<String> = dirs.flatten().map(|d| d.file_name().to_string_lossy().into_owned())
        .filter(|n| n != "tools").collect();
    ids.sort();
    for id in ids {
        let path = env.tally_dir.join("harness").join(&id).join("manifest.json");
        let source = format!("harness/{id}/manifest.json");
        let doc = match read_ledger(&path) {
            Ok(Some(doc)) => doc,
            Ok(None) => continue,
            Err(()) => {
                out.unreadable.push(source);
                continue;
            }
        };
        let spec = json!({ "harnessId": id, "phase": doc.get("phase"), "hint": "tally harness remove" });
        push(&mut out.items, make(env, "harnessInstall", Kind::UnknownLegacy, Provider::System,
                                  &path.to_string_lossy(), spec, &source, State::KeptForeign));
    }
}

fn to_value(json: &Json) -> Value {
    match json {
        Json::Null => Value::Null,
        Json::Bool(b) => Value::Bool(*b),
        // shortcut: a number serde_json cannot hold (beyond f64) becomes null; ledgers carry none.
        Json::Number(n) => serde_json::from_str(&n.raw).unwrap_or(Value::Null),
        Json::String(s) => Value::String(s.clone()),
        Json::Array(a) => Value::Array(a.iter().map(to_value).collect()),
        Json::Object(m) => Value::Object(m.iter().map(|(k, v)| (k.clone(), to_value(v))).collect()),
    }
}

/// One ledger file as Foundation reads it (the reader the projector uses too): `Ok(None)` when the
/// file is absent, `Err` when it is there but cannot be read or parsed.
fn read_ledger(path: &Path) -> Result<Option<Value>, ()> {
    match std::fs::read(path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(_) => Err(()),
        Ok(bytes) => parse_foundation(&bytes).map(|j| Some(to_value(&j))).ok_or(()),
    }
}

/// The JSON at `<tally dir>/<name>`. None when the file is absent, and also (listed in `unreadable`)
/// when it is there but cannot be read or parsed.
fn read_json(env: &Env, name: &str, out: &mut Imported) -> Option<Value> {
    read_ledger(&env.tally_dir.join(name)).unwrap_or_else(|()| {
        out.unreadable.push(name.to_string());
        None
    })
}

/// Reads the four ledgers under `env.tally_dir`; writes nothing.
pub fn read_legacy(env: &Env) -> Imported {
    let mut out = Imported::default();
    match read_json(env, "manifest.json", &mut out) {
        Some(Value::Object(m)) => import_manifest(env, &m, &mut out),
        Some(_) => out.unreadable.push("manifest.json".into()),
        None => {}
    }
    if let Some(v) = read_json(env, "harness/tools/manifest.json", &mut out) {
        import_harness_tools(env, &v, &mut out);
    }
    if let Some(v) = read_json(env, "codex-session-hooks.json", &mut out) {
        import_codex(env, &v, &mut out);
    }
    import_installs(env, &mut out);
    out
}

#[derive(Debug)]
pub struct ImportSummary {
    pub added: usize,
    pub already_present: usize,
    pub unknown_keys: Vec<String>,
    pub unreadable: Vec<String>,
}

/// Merges the ledgers into the stored receipt and saves it. Idempotent: an item already stored
/// (same id) keeps its state, so a rerun after a half-finished removal never resets progress.
pub fn import_legacy(env: &Env) -> Result<ImportSummary, Error> {
    let lock = store::acquire(&env.tally_dir)?;
    let found = read_legacy(env);
    let mut receipt = store::load(&env.tally_dir, env.now)?;
    let (mut added, mut already_present) = (0, 0);
    for item in found.items {
        if receipt.items.iter().any(|i| i.id == item.id) {
            already_present += 1;
        } else {
            receipt.items.push(item);
            added += 1;
        }
    }
    receipt.updated_at = iso8601(env.now);
    store::save(&lock, &mut receipt)?;
    Ok(ImportSummary { added, already_present, unknown_keys: found.unknown_keys, unreadable: found.unreadable })
}
