//! Codex interrupt-key gate (src/codex/launch_facts.rs, K1). Every fixture is a real file in a scratch
//! tree; the expected values are literals from the plan's K1 table.
use claude_state::codex::launch_facts::{keymap, Keymap, KeymapInput, RunningExecutableVersion};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;

const REMAP: &str = "[tui.keymap.chat]\ninterrupt_turn = []\n";

struct Tree {
    root: PathBuf,
}

impl Tree {
    fn new(name: &str) -> Tree {
        let root = std::env::temp_dir().join(format!("tally-launch-facts-{}-{name}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        Tree { root }
    }

    fn put(&self, rel: &str, text: &str) -> PathBuf {
        let path = self.root.join(rel);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, text).unwrap();
        path
    }

    fn path(&self, rel: &str) -> PathBuf {
        self.root.join(rel)
    }
}

impl Drop for Tree {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

fn read(t: &Tree, args: &[&str], dirs: &[&str]) -> Keymap {
    let argv: Vec<String> = args.iter().map(|a| a.to_string()).collect();
    let directories: Vec<PathBuf> = dirs.iter().map(|d| t.path(d)).collect();
    let system = [t.path("etc/config.toml"), t.path("etc/managed_config.toml")];
    let managed = [t.path("managed/com.openai.codex.plist")];
    keymap(&KeymapInput { argv: &argv, home: &t.path("home"), directories: &directories, system_files: &system, managed_markers: &managed })
}

fn clean(t: &Tree) -> Keymap {
    read(t, &[], &["repo/pkg"])
}

#[test]
fn no_file_anywhere_is_the_default() {
    let t = Tree::new("none");
    assert_eq!(clean(&t), Keymap::Default);
}

#[test]
fn comments_and_unrelated_strings_are_not_keys() {
    let t = Tree::new("noise");
    t.put("home/config.toml", "# [tui.keymap.chat]\r\n# interrupt_turn = []\r\n[tui]\r\ntheme = \"keymap\"\r\nnote = \"interrupt_turn\"\r\n");
    t.put("repo/.codex/config.toml", "[tui.other]\nkeymaps_doc = \"x\"\n");
    assert_eq!(clean(&t), Keymap::Default);
}

/// One source at a time, each alone enough.
#[test]
fn each_source_alone_customizes_the_key() {
    let cases: [(&str, &str, &[&str], &[&str]); 6] = [
        ("account CRLF", "home/config.toml", &[], &["repo/pkg"]),
        ("selected profile", "home/work.config.toml", &["-p", "work"], &["repo/pkg"]),
        ("project dir between the real cwd and the checkout root", "repo/pkg/.codex/config.toml", &[], &["repo/pkg/sub/deeper"]),
        ("system config", "etc/config.toml", &[], &["repo/pkg"]),
        ("managed config", "etc/managed_config.toml", &[], &["repo/pkg"]),
        ("checkout root above the cwd", "repo/.codex/config.toml", &[], &["repo/pkg"]),
    ];
    for (name, file, args, dirs) in cases {
        let t = Tree::new("source");
        let text = if name == "account CRLF" { "# by hand\r\n[tui.keymap.chat]\r\ninterrupt_turn = []\r\n".to_string() } else { REMAP.to_string() };
        t.put(file, &text);
        assert_eq!(read(&t, args, dirs), Keymap::Customized, "{name}");
        assert_eq!(read(&Tree::new("empty"), args, dirs), Keymap::Default, "{name}: control without the file");
    }
}

#[test]
fn a_working_root_option_moves_the_project_config_walk() {
    let t = Tree::new("cd");
    t.put("repo/pkg/moved/.codex/config.toml", REMAP);
    assert_eq!(read(&t, &[], &["repo/pkg"]), Keymap::Default);
    assert_eq!(read(&t, &["-C", "moved"], &["repo/pkg"]), Keymap::Customized);
    assert_eq!(read(&t, &["--cd=moved"], &["repo/pkg"]), Keymap::Customized);
}

#[test]
fn a_config_override_naming_the_key_customizes_it() {
    let t = Tree::new("override");
    for args in [
        &["-c", "tui.keymap.chat.interrupt_turn=\"f12\""][..],
        &["-c", "interrupt_turn=[]"],
        &["--config=tui={keymap={chat={interrupt_turn=[]}}}"],
        &["-ctui.keymap.chat.interrupt_turn=[]"],
    ] {
        assert_eq!(read(&t, args, &["repo/pkg"]), Keymap::Customized, "{args:?}");
    }
    assert_eq!(read(&t, &["-c", "model=\"gpt-6\"", "-c", "tui.theme=\"dark\""], &["repo/pkg"]), Keymap::Default);
}

#[test]
fn what_cannot_be_read_is_unknown_never_the_default() {
    let t = Tree::new("unknown");
    t.put("home/config.toml", "[tui\nbroken");
    assert_eq!(clean(&t), Keymap::Unknown, "invalid TOML");
    let t = Tree::new("unreadable");
    let file = t.put("repo/.codex/config.toml", "[tui]\n");
    fs::set_permissions(&file, fs::Permissions::from_mode(0o000)).unwrap();
    assert_eq!(clean(&t), Keymap::Unknown, "exists but cannot be read");
    fs::set_permissions(&file, fs::Permissions::from_mode(0o600)).unwrap();
    let t = Tree::new("managed");
    t.put("managed/com.openai.codex.plist", "present");
    assert_eq!(clean(&t), Keymap::Unknown, "a managed preference is present and unreadable here");
    let t = Tree::new("profile");
    for args in [&["-p"][..], &["--profile="], &["-p", "../elsewhere"], &["-p", ".hidden"]] {
        assert_eq!(read(&t, args, &["repo/pkg"]), Keymap::Unknown, "{args:?}");
    }
}

#[test]
fn only_the_live_images_own_version_output_is_a_running_version() {
    let ok = RunningExecutableVersion::parse("codex-cli 0.174.0\n").unwrap();
    assert_eq!(ok.as_str(), "0.174.0");
    assert!(ok.permits_interrupt());
    assert!(RunningExecutableVersion::parse("codex-cli 0.174.9-alpha.1").unwrap().permits_interrupt());
    assert!(!RunningExecutableVersion::parse("codex-cli 0.175.0").unwrap().permits_interrupt());
    assert!(!RunningExecutableVersion::parse("codex-cli 0.173.9").unwrap().permits_interrupt());
    for not_evidence in ["", "v22.1.0", "node 0.174.0", "codex-cli", "codex-cli 0.174", "codex-cli 0.174.0 extra", "codex-cli x.y.z", "codex 0.174.0"] {
        assert_eq!(RunningExecutableVersion::parse(not_evidence), None, "{not_evidence:?}");
    }
}

#[test]
fn a_clean_launch_with_a_profile_flag_after_a_bare_delimiter_reads_no_profile() {
    let t = Tree::new("delimiter");
    t.put("home/work.config.toml", REMAP);
    assert_eq!(read(&t, &["resume", "id", "--", "-pwork"], &["repo/pkg"]), Keymap::Default);
    assert_eq!(read(&t, &["resume", "id", "-pwork"], &["repo/pkg"]), Keymap::Customized);
}
