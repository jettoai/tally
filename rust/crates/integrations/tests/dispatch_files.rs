#![cfg(unix)]
//! The per-file outcomes of the file removals the engine dispatches to (package 7e): skill files,
//! shim scripts, the `.zshenv` block and the CLI link. Every "kept" assertion reads the file back.
use std::fs;
use std::path::{Path, PathBuf};
use tally_integrations::ops::owned_files::{remove_outcome, ErrorKind, Outcome};
use tally_integrations::ops::{cli_link, shim_zshenv, skill_files};
use tally_integrations::receipt::schema::new_uuid;

fn scratch(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("tally-dispatch-files-{name}-{}", new_uuid()));
    fs::create_dir_all(&dir).unwrap();
    fs::canonicalize(&dir).unwrap()
}

#[test]
fn a_skill_file_is_removed_only_when_it_is_ours_and_a_foreign_one_stays_as_it_was() {
    let dir = scratch("skill");
    let ours = dir.join("skills/tally/SKILL.md");
    let foreign = dir.join("skills/other/SKILL.md");
    for (f, text) in [(&ours, "x\ntally-skill v3\n"), (&foreign, "my own skill\n")] {
        fs::create_dir_all(f.parent().unwrap()).unwrap();
        fs::write(f, text).unwrap();
    }
    let o = remove_outcome(&ours, skill_files::is_ours, true);
    assert!(matches!(o, Outcome::Removed), "{o:?}");
    assert!(!ours.exists() && !ours.parent().unwrap().exists(), "the emptied folder goes with it");
    let o = remove_outcome(&foreign, skill_files::is_ours, true);
    assert!(matches!(o, Outcome::KeptForeign), "{o:?}");
    assert_eq!(fs::read_to_string(&foreign).unwrap(), "my own skill\n");
    let o = remove_outcome(&ours, skill_files::is_ours, true);
    assert!(matches!(o, Outcome::Absent), "{o:?}");
    let binary = dir.join("skills/bin/SKILL.md");
    fs::create_dir_all(binary.parent().unwrap()).unwrap();
    fs::write(&binary, [0xff, 0xfe, 0x00]).unwrap();
    let o = remove_outcome(&binary, skill_files::is_ours, true);
    assert!(matches!(o, Outcome::Failed(ref e) if e.kind == ErrorKind::Unreadable), "{o:?}");
    assert_eq!(fs::read(&binary).unwrap(), [0xff, 0xfe, 0x00]);
}

#[test]
fn a_shim_script_without_our_header_is_kept_and_the_block_waits_for_every_shim() {
    let dir = scratch("shim");
    let bin = dir.join("bin");
    fs::create_dir_all(&bin).unwrap();
    let (claude, codex, zshenv) = (bin.join("claude"), bin.join("codex"), dir.join(".zshenv"));
    fs::write(&claude, "#!/bin/sh\n# tally-shim v2\nexec true\n").unwrap();
    fs::write(&codex, "#!/bin/sh\necho somebody else's codex wrapper\n").unwrap();
    let block = "export A=1\n# >>> tally integration >>>\nexport PATH=\"$HOME/.tally/bin:$PATH\"\n# <<< tally integration <<<\n\n\n";
    fs::write(&zshenv, block).unwrap();

    let o = shim_zshenv::remove_script_outcome(&claude);
    assert!(matches!(o, Outcome::Removed), "{o:?}");
    let o = shim_zshenv::remove_script_outcome(&codex);
    assert!(matches!(o, Outcome::KeptForeign), "{o:?}");
    assert_eq!(fs::read_to_string(&codex).unwrap(), "#!/bin/sh\necho somebody else's codex wrapper\n");
    // A shim file of either name still there, ours or not, keeps the block.
    let o = shim_zshenv::strip_block_outcome(&bin, &zshenv);
    assert!(matches!(o, Outcome::KeptForeign), "{o:?}");
    assert_eq!(fs::read_to_string(&zshenv).unwrap(), block);
    fs::remove_file(&codex).unwrap();
    let o = shim_zshenv::strip_block_outcome(&bin, &zshenv);
    assert!(matches!(o, Outcome::Removed), "{o:?}");
    assert_eq!(fs::read_to_string(&zshenv).unwrap(), "export A=1\n");
    let o = shim_zshenv::remove_script_outcome(&claude);
    assert!(matches!(o, Outcome::Absent), "{o:?}");
}

#[test]
fn the_zshenv_block_is_left_byte_for_byte_when_there_is_none_or_it_cannot_be_judged() {
    let dir = scratch("zshenv");
    let bin = dir.join("bin");
    fs::create_dir_all(&bin).unwrap();
    let zshenv = dir.join(".zshenv");
    // No block: not rewritten, so the trailing blank lines a strip would trim stay.
    fs::write(&zshenv, "x=1\n\n\n").unwrap();
    let o = shim_zshenv::strip_block_outcome(&bin, &zshenv);
    assert!(matches!(o, Outcome::Absent), "{o:?}");
    assert_eq!(fs::read_to_string(&zshenv).unwrap(), "x=1\n\n\n");
    let half = "x=1\n# >>> tally integration >>>\nexport PATH=1\n";
    fs::write(&zshenv, half).unwrap();
    let o = shim_zshenv::strip_block_outcome(&bin, &zshenv);
    assert!(matches!(o, Outcome::Failed(ref e) if e.kind == ErrorKind::HalfOpenBlock), "{o:?}");
    assert_eq!(fs::read_to_string(&zshenv).unwrap(), half);
    fs::write(&zshenv, [b'x', 0xff, 0xfe]).unwrap();
    let o = shim_zshenv::strip_block_outcome(&bin, &zshenv);
    assert!(matches!(o, Outcome::Failed(ref e) if e.kind == ErrorKind::Unreadable), "{o:?}");
    assert_eq!(fs::read(&zshenv).unwrap(), [b'x', 0xff, 0xfe]);
    fs::remove_file(&zshenv).unwrap();
    let o = shim_zshenv::strip_block_outcome(&bin, &zshenv);
    assert!(matches!(o, Outcome::Absent), "{o:?}");
}

#[test]
fn the_cli_link_goes_only_when_it_is_a_link_to_our_destination() {
    let dir = scratch("clilink");
    let ours_target = dir.join("Tally.app/tally");
    let is_ours = |dest: &Path| dest.starts_with(dir.join("Tally.app"));
    let link = dir.join("tally");
    let o = cli_link::remove_outcome(&link, is_ours);
    assert!(matches!(o, Outcome::Absent), "{o:?}");
    std::os::unix::fs::symlink(&ours_target, &link).unwrap(); // dangling is fine
    let o = cli_link::remove_outcome(&link, is_ours);
    assert!(matches!(o, Outcome::Removed), "{o:?}");
    assert!(fs::symlink_metadata(&link).is_err());
    std::os::unix::fs::symlink("/opt/homebrew/bin/tally", &link).unwrap();
    let o = cli_link::remove_outcome(&link, is_ours);
    assert!(matches!(o, Outcome::KeptForeign), "{o:?}");
    assert_eq!(fs::read_link(&link).unwrap(), Path::new("/opt/homebrew/bin/tally"));
    fs::remove_file(&link).unwrap();
    fs::write(&link, "a real file").unwrap();
    let o = cli_link::remove_outcome(&link, is_ours);
    assert!(matches!(o, Outcome::KeptForeign), "{o:?}");
    assert_eq!(fs::read_to_string(&link).unwrap(), "a real file");
}
