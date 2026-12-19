//! The old `~/.tally/manifest.json` after the unified receipt moved on. The Swift app still reads
//! that file, so a finished removal is projected back into it, but only as far as it can be
//! proven safe: the file is read the way Foundation reads it (the importer's reader), a document
//! that cannot be read or is ambiguous is refused with its bytes untouched, and only the paths the
//! receipt says are gone (Removed, Absent) leave an entry. Everything else stays: unknown keys,
//! entries of an unknown shape, and paths added after the import.
use super::{classify, iso8601, Item, Env};
use crate::json::encoding::to_utf8;
use crate::json::foundation::{write, Style, Unsupported};
use crate::json::scan::{parse, parse_foundation};
use crate::json::value::{key_eq, Json};
use crate::receipt::{schema::new_uuid, schema::State, store};
use std::io::Write as _;
use std::path::Path;

#[derive(Debug)]
pub enum ProjectError {
    /// The manifest is there but is not a JSON object Foundation reads.
    Unreadable,
    /// Two keys are equal (also under Unicode equivalence), or the strict parser cannot rule that
    /// out (a form only Foundation reads, such as a trailing comma): Swift and this code could
    /// disagree about which entry a key means.
    Ambiguous,
    /// The file changed between the read and the replacement.
    SourceChanged,
    Unsupported(Unsupported),
    Io(std::io::Error),
}

impl From<std::io::Error> for ProjectError {
    fn from(e: std::io::Error) -> Self {
        ProjectError::Io(e)
    }
}

fn strings(paths: &[String]) -> Json {
    Json::Array(paths.iter().map(|p| Json::String(p.clone())).collect())
}

/// Swift reads an absent, unreadable or non-object manifest as an empty one. Only the byte-parity
/// primitive `write_manifest` keeps that; the projector goes through `manifest_members`.
fn members_of(existing: Option<&[u8]>) -> Vec<(String, Json)> {
    match existing.and_then(parse).map(|p| p.value) {
        Some(Json::Object(m)) => m,
        _ => Vec::new(),
    }
}

/// The members of a manifest that is safe to edit, or the reason it is not.
fn manifest_members(bytes: &[u8]) -> Result<Vec<(String, Json)>, ProjectError> {
    let Some(Json::Object(members)) = parse_foundation(bytes) else { return Err(ProjectError::Unreadable) };
    match to_utf8(bytes).and_then(|utf8| parse(&utf8).map(|p| p.has_dup)) {
        Some(false) => Ok(members),
        _ => Err(ProjectError::Ambiguous),
    }
}

fn edit(members: &mut Vec<(String, Json)>, component: &str, paths: Option<&[String]>, now: i64, version: &str) {
    members.retain(|(k, _)| !key_eq(k, component));
    if let Some(paths) = paths {
        let entry = vec![
            ("paths".to_string(), strings(paths)),
            ("installedAt".to_string(), Json::String(iso8601(now))),
            ("appVersion".to_string(), Json::String(version.to_string())),
        ];
        members.push((component.to_string(), Json::Object(entry)));
    }
}

/// What `IntegrationsStore.writeManifest(component, paths:, to:, now:, version:)` leaves in the
/// file: `paths: None` drops the component, anything else rewrites its entry (stamped with `now`
/// and `version`); every other key is carried over. Written through Foundation's pretty
/// serialisation, never serde_json (which orders keys and formats numbers differently). This is
/// Swift's primitive, unreadable input included (the parity runner compares it byte for byte);
/// the receipt goes through `project_manifest`, which refuses what Swift would overwrite.
pub fn write_manifest(existing: Option<&[u8]>, component: &str, paths: Option<&[String]>, now: i64,
                      version: &str) -> Result<Vec<u8>, Unsupported> {
    let mut members = members_of(existing);
    edit(&mut members, component, paths, now, version);
    write(&Json::Object(members), Style::PrettySerialization)
}

fn maps_to(item: &Item, key: &str) -> bool {
    let Some(source) = &item.source else { return false };
    source.legacy.split(',').any(|s| s == format!("manifest.json#{key}"))
        || (key == "codexSessionHooks" && source.legacy == "codex-session-hooks.json")
}

fn string_paths(entry: &Json) -> Option<Vec<String>> {
    let Some(Json::Array(a)) = entry.get("paths") else { return None };
    a.iter().map(|p| if let Json::String(s) = p { Some(s.clone()) } else { None }).collect()
}

/// `existing` after the receipt moved on: for every known component key it holds, each recorded
/// path whose item is Removed or Absent is taken out of the CURRENT `paths` (so a path added
/// after the import stays), a key left with none is dropped, and a key whose paths are unchanged
/// is not rewritten (its `installedAt` stays). Unknown keys, and entries whose `paths` is not a
/// list of strings, are never touched. `Ok(None)` when nothing has to change.
pub fn project_manifest(existing: &[u8], items: &[Item], now: i64, version: &str)
    -> Result<Option<Vec<u8>>, ProjectError> {
    let mut members = manifest_members(existing)?;
    let keys: Vec<String> = members.iter().map(|(k, _)| k.clone()).filter(|k| classify(k).is_some()).collect();
    let mut changed = false;
    for key in keys {
        let Some(recorded) = members.iter().find(|(k, _)| *k == key).and_then(|(_, e)| string_paths(e)) else { continue };
        let gone: Vec<&str> = items.iter().filter(|i| maps_to(i, &key) && matches!(i.state, State::Removed | State::Absent))
            .map(|i| i.target.as_str()).collect();
        let left: Vec<String> = recorded.iter().filter(|p| !gone.contains(&p.as_str())).cloned().collect();
        if left == recorded { continue }
        edit(&mut members, &key, (!left.is_empty()).then_some(&left[..]), now, version);
        changed = true;
    }
    if !changed { return Ok(None) }
    write(&Json::Object(members), Style::PrettySerialization).map(Some).map_err(ProjectError::Unsupported)
}

/// Replaces `path` with `new` only if it still holds `original`, the bytes the edit was computed
/// from (checked again right before the rename; a write between that check and the rename is the
/// known gap). Temp file beside it, fsync, rename, fsync of the directory; the mode is kept.
pub fn replace_if_unchanged(path: &Path, original: &[u8], new: &[u8]) -> Result<(), ProjectError> {
    let dir = path.parent().expect("manifest path has a parent");
    let tmp = dir.join(format!("manifest.json.tmp-{}", new_uuid()));
    let staged = (|| {
        let mut file = std::fs::OpenOptions::new().create_new(true).write(true).open(&tmp)?;
        file.write_all(new)?;
        file.set_permissions(std::fs::metadata(path)?.permissions())?;
        file.sync_all()?;
        if std::fs::read(path)? != original {
            return Ok(false);
        }
        std::fs::rename(&tmp, path).map(|()| true)
    })();
    match staged {
        Ok(true) => Ok(std::fs::File::open(dir)?.sync_all()?),
        Ok(false) => { let _ = std::fs::remove_file(&tmp); Err(ProjectError::SourceChanged) }
        Err(e) => { let _ = std::fs::remove_file(&tmp); Err(e.into()) }
    }
}

/// Projects the receipt into `<tally dir>/manifest.json`; the held lock proves the receipt is not
/// moving underneath. `Ok(false)`: the file is absent or nothing had to change.
pub fn project_manifest_file(_lock: &store::Lock, env: &Env, items: &[Item]) -> Result<bool, ProjectError> {
    let path = env.tally_dir.join("manifest.json");
    let bytes = match std::fs::read(&path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(false),
        other => other?,
    };
    let Some(new) = project_manifest(&bytes, items, env.now, &env.version)? else { return Ok(false) };
    replace_if_unchanged(&path, &bytes, &new).map(|()| true)
}
