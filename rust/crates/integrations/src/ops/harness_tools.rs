//! Taking the Harness tools (the inbox and status-line hooks and the `tally-harness` skill) out of
//! the Claude and Codex homes: a port of `HarnessTools.remove` (Tally/Core/Harness/HarnessTools.swift)
//! with the pieces of `HarnessIO`, `HarnessInstallation` and `HarnessInventory` it leans on.
//!
//! The receipt `<root>/tools/manifest.json` is rewritten with phase `removing` first, every file is
//! undone on its own, and only when all of them were is the receipt retired to `removed-<uuid>.json`.
//! Any failure leaves the receipt in place so the removal can be run again.
use super::harness_io::{canonical, data, locked, reject_symlink, replace, sha256_hex, IoError};
use super::settings_hooks::dict_array;
use crate::json::foundation::{write, Style};
use crate::json::scan::parse_foundation;
use crate::json::value::{key_eq, Json, Number};
use crate::receipt::schema::new_uuid;
use serde::Deserialize;
use std::collections::{HashMap, HashSet};
use std::fs;

pub mod engine;

#[derive(Debug)]
pub enum Error {
    Io(IoError),
    /// `HarnessInstallFailure` kinds this path can raise.
    HomesNotAbsolute,
    InvalidToolsReceipt,
    BackupMismatch,
    SkillModified,
    HookStructureChanged,
    HookGroupStructureChanged,
    TallyHookModified,
    /// The batch id given for the archive name is not a plain token.
    BadBatchId,
    /// Every failure of the per-file pass, in file order.
    RemovalIncomplete(Vec<Error>),
    /// `HarnessError("Expected a JSON object.")`.
    ExpectedObject,
    /// Whatever Foundation would have thrown: undecodable JSON, an unreadable file.
    Foundation,
    /// A value the Foundation writer was not measured for (BLINDSPOTS.md).
    Unsupported,
}

impl From<IoError> for Error {
    fn from(e: IoError) -> Self {
        Error::Io(e)
    }
}

impl Error {
    /// The class the parity oracle prints for the same Swift error.
    pub fn name(&self) -> String {
        match self {
            Error::Io(IoError::Symlink) => "harness:symlink".into(),
            Error::Io(IoError::Changed) => "harness:changed".into(),
            Error::Io(IoError::NotRegular) => "harness:not-regular".into(),
            Error::Io(IoError::Busy) => "harness:busy".into(),
            Error::Io(IoError::LockOpen) => "lock-open".into(),
            Error::Io(IoError::Io(_)) | Error::Foundation | Error::Unsupported => "foundation-error".into(),
            Error::HomesNotAbsolute => "homes-not-absolute".into(),
            Error::InvalidToolsReceipt => "invalid-tools-receipt".into(),
            Error::BackupMismatch => "backup-mismatch".into(),
            Error::SkillModified => "skill-modified".into(),
            Error::HookStructureChanged => "hook-structure-changed".into(),
            Error::HookGroupStructureChanged => "hook-group-structure-changed".into(),
            Error::TallyHookModified => "tally-hook-modified".into(),
            Error::BadBatchId => "bad-batch-id".into(),
            Error::ExpectedObject => "harness:expected-object".into(),
            Error::RemovalIncomplete(causes) => {
                format!("removal-incomplete[{}]", causes.iter().map(Error::name).collect::<Vec<_>>().join(","))
            }
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Config {
    claude_homes: Vec<String>,
    codex_homes: Vec<String>,
    skills_root: String,
    state_root: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct FileRec {
    path: String,
    kind: String,
    before_hash: Option<String>,
    after_hash: String,
    backup: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Registration {
    provider: String,
    path: String,
    event: String,
    command: String,
    definition_hash: String,
}

#[derive(Deserialize)]
struct Receipt {
    schema: i64,
    phase: String,
    configuration: Config,
    files: Vec<FileRec>,
    registrations: Vec<Registration>,
}

// The rest decodes `HarnessManifest` (one per shared harness installation), only to tell which
// skill files another installation owns.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Location {
    scope: String,
    source_home: String,
    target_home: String,
    project: Option<String>,
    shared_skills: String,
    state_root: String,
    identifier: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
#[allow(dead_code)] // every field must decode, as in Codable, even those never read
struct Hook {
    id: String,
    source: String,
    event: String,
    group: i64,
    handler: i64,
    matcher: String,
    definition_hash: String,
    timeout: f64,
    disposition: String,
    reason: String,
}

#[derive(Deserialize)]
#[allow(dead_code)]
struct Link {
    source: String,
    target: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
#[allow(dead_code)]
struct Manifest {
    schema: i64,
    generation: String,
    phase: String,
    location: Location,
    executable: String,
    hooks: Vec<Hook>,
    registrations: Vec<Registration>,
    files: Vec<FileRec>,
    links: Vec<Link>,
    observations: HashMap<String, String>,
    #[serde(rename = "selectedHookIDs")]
    selected_hook_ids: Option<Vec<String>>,
    selected_skill_names: Option<Vec<String>>,
    retired_skill_names: Option<Vec<String>>,
}

fn valid_path(p: &str) -> bool {
    p.starts_with('/') && !p.contains('\0') && !p.contains('\n')
}

/// `HarnessLocation.init`'s checks (the canonical forms it also computes are not needed here).
fn location_is_valid(l: &Location) -> bool {
    if !["user", "project"].contains(&l.scope.as_str())
        || ![&l.source_home, &l.target_home, &l.shared_skills, &l.state_root].into_iter().all(|p| valid_path(p))
    {
        return false;
    }
    let project = match (l.scope.as_str(), &l.project) {
        ("project", Some(p)) if valid_path(p) => Some(canonical(p)),
        ("project", _) => return false,
        _ => None,
    };
    let (source, target) = match &project {
        Some(p) => (format!("{p}/.claude"), format!("{p}/.codex")),
        None => (canonical(&l.source_home), canonical(&l.target_home)),
    };
    source != target
}

/// `HarnessInstallation.loadManifest`, with every failure folded into None the way
/// `installations(in:)` does with `try?`.
fn load_manifest(path: &str) -> Option<Manifest> {
    reject_symlink(path).ok()?;
    let manifest: Manifest = serde_json::from_slice(&data(path).ok()??).ok()?;
    let id = &manifest.location.identifier;
    let sound = location_is_valid(&manifest.location)
        && manifest.schema == 1
        && id.chars().count() == 64
        && id.chars().all(|c| "0123456789abcdef".contains(c))
        && format!("{}/{}/manifest.json", manifest.location.state_root, id) == path;
    sound.then_some(manifest)
}

/// Skill files that a shared harness installation under `root` also owns.
fn shared_skills(root: &str) -> HashSet<String> {
    let Ok(entries) = fs::read_dir(root) else { return HashSet::new() };
    let mut names: Vec<String> = entries.filter_map(|e| e.ok()?.file_name().into_string().ok()).collect();
    names.sort();
    names
        .iter()
        .filter_map(|n| load_manifest(&format!("{root}/{n}/manifest.json")))
        .flat_map(|m| m.files)
        .filter(|f| f.kind == "shared-skill")
        .map(|f| f.path)
        .collect()
}

fn receipt(root: &str) -> Result<Option<Receipt>, Error> {
    let path = format!("{root}/tools/manifest.json");
    reject_symlink(&path)?;
    let Some(bytes) = data(&path)? else { return Ok(None) };
    let receipt: Receipt = serde_json::from_slice(&bytes).map_err(|_| Error::Foundation)?;
    let c = &receipt.configuration;
    let paths: Vec<&String> =
        c.claude_homes.iter().chain(&c.codex_homes).chain([&c.skills_root, &c.state_root]).collect();
    if c.claude_homes.is_empty() || c.codex_homes.is_empty() || paths.len() > 202 || !paths.iter().all(|p| valid_path(p))
    {
        return Err(Error::HomesNotAbsolute);
    }
    if receipt.schema != 1 || format!("{}/tools/manifest.json", c.state_root) != path {
        return Err(Error::InvalidToolsReceipt);
    }
    Ok(Some(receipt))
}

fn text(s: &str) -> Json {
    Json::String(s.to_string())
}

fn list(items: &[String]) -> Json {
    Json::Array(items.iter().map(|s| text(s)).collect())
}

/// `HarnessIO.encode(receipt)`: what `JSONEncoder` writes for the receipt, absent optionals omitted.
fn encode(r: &Receipt) -> Result<Vec<u8>, Error> {
    let c = &r.configuration;
    let configuration = Json::Object(vec![
        ("claudeHomes".into(), list(&c.claude_homes)),
        ("codexHomes".into(), list(&c.codex_homes)),
        ("skillsRoot".into(), text(&c.skills_root)),
        ("stateRoot".into(), text(&c.state_root)),
    ]);
    let files = r.files.iter().map(|f| {
        let mut m = vec![
            ("path".to_string(), text(&f.path)),
            ("kind".to_string(), text(&f.kind)),
            ("afterHash".to_string(), text(&f.after_hash)),
        ];
        if let Some(h) = &f.before_hash {
            m.push(("beforeHash".into(), text(h)));
        }
        if let Some(b) = &f.backup {
            m.push(("backup".into(), text(b)));
        }
        Json::Object(m)
    });
    let registrations = r.registrations.iter().map(|g| {
        Json::Object(vec![
            ("provider".into(), text(&g.provider)),
            ("path".into(), text(&g.path)),
            ("event".into(), text(&g.event)),
            ("command".into(), text(&g.command)),
            ("definitionHash".into(), text(&g.definition_hash)),
        ])
    });
    let value = Json::Object(vec![
        ("schema".into(), Json::Number(Number::parse(&r.schema.to_string()).ok_or(Error::Unsupported)?)),
        ("phase".into(), text(&r.phase)),
        ("configuration".into(), configuration),
        ("files".into(), Json::Array(files.collect())),
        ("registrations".into(), Json::Array(registrations.collect())),
    ]);
    write(&value, Style::PrettyEncoder).map_err(|_| Error::Unsupported)
}

/// `HarnessIO.object`: parse failures and scalars are Foundation errors, other containers are not
/// an object.
fn object(bytes: &[u8]) -> Result<Json, Error> {
    match parse_foundation(bytes).ok_or(Error::Foundation)? {
        v @ Json::Object(_) => Ok(v),
        Json::Array(_) => Err(Error::ExpectedObject),
        _ => Err(Error::Foundation),
    }
}

/// `HarnessIO.json`: compact, keys sorted, slashes not escaped.
fn compact(value: &Json) -> Result<Vec<u8>, Error> {
    write(value, Style::CompactSerialization).map_err(|_| Error::Unsupported)
}

fn set(members: &mut Vec<(String, Json)>, key: &str, value: Json) {
    match members.iter_mut().find(|(k, _)| key_eq(k, key)) {
        Some(slot) => slot.1 = value,
        None => members.push((key.to_string(), value)),
    }
}

/// `HarnessInventory.definition`: the hash of what the event, the group's matcher and the handler say.
fn definition(event: &str, group: &Json, handler: &Json) -> Result<String, Error> {
    let value = Json::Object(vec![
        ("event".into(), text(event)),
        ("matcher".into(), group.get("matcher").cloned().unwrap_or_else(|| text(""))),
        ("handler".into(), handler.clone()),
    ]);
    Ok(sha256_hex(&compact(&value)?))
}

/// `HarnessInstallation.removingRegistrations`: our handlers out of every recorded event; an empty
/// group keeps its place so the indexes of other groups stay put.
fn removing_registrations(
    document: &Json,
    path: &str,
    registrations: &[Registration],
) -> Result<(Json, usize), Error> {
    let mut matched = 0;
    let Json::Object(mut result) = document.clone() else { return Err(Error::ExpectedObject) };
    let Some(Json::Object(mut hooks)) = document.get("hooks").cloned() else { return Err(Error::HookStructureChanged) };
    for registration in registrations.iter().filter(|r| r.path == path) {
        let Some(at) = hooks.iter().position(|(k, _)| key_eq(k, &registration.event)) else { continue };
        let Some(mut groups) = dict_array(&hooks[at].1).map(<[Json]>::to_vec) else { continue };
        for index in 0..groups.len() {
            let Some(handlers) = groups[index].get("hooks").and_then(dict_array) else {
                return Err(Error::HookGroupStructureChanged);
            };
            let mut retained = Vec::new();
            for handler in handlers {
                if matches!(handler.get("command"), Some(Json::String(c)) if *c == registration.command) {
                    if definition(&registration.event, &groups[index], handler)? != registration.definition_hash {
                        return Err(Error::TallyHookModified);
                    }
                    matched += 1;
                } else {
                    retained.push(handler.clone());
                }
            }
            if let Json::Object(group) = &mut groups[index] {
                set(group, "hooks", Json::Array(retained));
            }
        }
        hooks[at].1 = Json::Array(groups);
    }
    set(&mut result, "hooks", Json::Object(hooks));
    Ok((Json::Object(result), matched))
}

/// What undoing one file came to.
enum Undo {
    /// Our content is gone (file removed, restored from its backup, or our hooks taken out).
    Removed,
    /// Nothing of ours was left to undo.
    Absent,
    /// A skill file another installation also owns.
    Shared,
}

/// One file of the receipt, undone on its own so that a failure does not stop the others.
/// `leave_clean`: a config file that no longer registers any of our hooks is left as it is, instead
/// of being rewritten (`remove` rewrites it, and the parity oracle pins that).
fn undo_file(file: &FileRec, receipt: &Receipt, shared: &HashSet<String>, leave_clean: bool) -> Result<Undo, Error> {
    let skill = file.kind == "tools-skill";
    if skill && shared.contains(&file.path) {
        return Ok(Undo::Shared);
    }
    reject_symlink(&file.path)?;
    let Some(current) = data(&file.path)? else { return Ok(Undo::Absent) };
    let current_hash = sha256_hex(&current);
    if !skill && Some(&current_hash) == file.before_hash.as_ref() {
        return Ok(Undo::Absent);
    }
    let mut original = None;
    if let Some(backup) = &file.backup {
        original = data(backup)?;
        if original.as_deref().map(sha256_hex) != file.before_hash {
            return Err(Error::BackupMismatch);
        }
    }
    if skill {
        // Mutation: remove a skill file somebody edited.
        if !cfg!(feature = "mutant-hashguard") && current_hash != file.after_hash {
            return Err(Error::SkillModified);
        }
        replace(&file.path, Some(&current), None)?;
        let folder = file.path.rsplit_once('/').map_or("/", |(d, _)| d);
        if fs::read_dir(folder).is_ok_and(|mut d| d.next().is_none()) {
            let _ = fs::remove_dir(folder);
        }
    } else {
        let (value, matched) = removing_registrations(&object(&current)?, &file.path, &receipt.registrations)?;
        if leave_clean && matched == 0 && current_hash != file.after_hash {
            return Ok(Undo::Absent);
        }
        let replacement = if current_hash == file.after_hash { original } else { Some(compact(&value)?) };
        replace(&file.path, Some(&current), replacement.as_deref())?;
    }
    Ok(Undo::Removed)
}

/// Writes the retired copy `removed-<name>.json` and then drops the live receipt. A copy that is
/// already there with the same bytes (an earlier run stopped between the two) is kept as it is.
fn retire(root: &str, live: &str, receipt: &Receipt, name: &str) -> Result<(), Error> {
    let archived = format!("{root}/tools/removed-{name}.json");
    let bytes = encode(receipt)?;
    if data(&archived)?.as_deref() != Some(bytes.as_slice()) {
        replace(&archived, None, Some(&bytes))?;
    }
    replace(live, data(live)?.as_deref(), None)?;
    Ok(())
}

/// `HarnessTools.remove(root)` without a configuration to match against.
// ponytail: the `expected:` configuration check of the Swift signature is not ported; uninstall
// removes whatever the receipt says, add the comparison when a caller wants to pin one.
pub fn remove(root: &str) -> Result<(), Error> {
    locked(root, || remove_locked(root))?
}

fn remove_locked(root: &str) -> Result<(), Error> {
    let Some(mut receipt) = receipt(root)? else { return Ok(()) };
    let path = format!("{}/tools/manifest.json", receipt.configuration.state_root);
    receipt.phase = "removing".into();
    replace(&path, data(&path)?.as_deref(), Some(&encode(&receipt)?))?;
    let shared = shared_skills(root);
    let failures: Vec<Error> = receipt.files.iter().filter_map(|f| undo_file(f, &receipt, &shared, false).err()).collect();
    if !failures.is_empty() {
        return Err(Error::RemovalIncomplete(failures));
    }
    retire(root, &path, &receipt, &new_uuid().to_uppercase())
}
