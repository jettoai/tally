use std::{
    ffi::OsString,
    fs,
    os::unix::fs::symlink,
    path::{Path, PathBuf},
    process::Stdio,
};

pub const HELP: &str = "usage: ty install|doctor|repair|uninstall [--json] [--dry-run]\nUse ty uninstall --all to also remove verified Tally adaptations in user and project settings. In Codex, review hooks with /hooks.";

fn bundle(exe: &Path) -> bool {
    exe.parent().is_some_and(|p| {
        p.file_name().is_some_and(|n| n == "Helpers")
            && p.parent().is_some_and(|c| {
                c.file_name().is_some_and(|n| n == "Contents")
                    && c.parent()
                        .is_some_and(|a| a.extension().is_some_and(|e| e == "app"))
            })
    })
}
fn present(p: &Path) -> bool {
    fs::symlink_metadata(p).is_ok()
}
fn points_to(path: &Path, dest: &Path) -> bool {
    // Only the exact absolute links we create are ours. A chain of third-party
    // symlinks can resolve to the same program without belonging to this app.
    fs::read_link(path).is_ok_and(|value| value == dest)
}
fn status(p: &Path, exe: &Path, legacy: &Path) -> &'static str {
    if points_to(p, legacy) {
        "legacy"
    } else if points_to(p, exe) {
        "managed"
    } else if present(p) {
        "conflict"
    } else {
        "absent"
    }
}
fn path_blocked(bin: &Path, name: &str) -> bool {
    use std::os::unix::fs::PermissionsExt;
    std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default()).any(|dir| {
        dir.is_absolute()
            && dir != bin
            && fs::metadata(dir.join(name))
                .is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
    })
}
pub fn run(verb: &str, args: &[OsString]) {
    let json = args.iter().any(|v| v == "--json");
    let dry = args.iter().any(|v| v == "--dry-run");
    let all = args.iter().any(|v| v == "--all");
    if args
        .iter()
        .any(|v| v != "--json" && v != "--dry-run" && v != "--all")
        || (all && verb != "uninstall")
        || args.iter().filter(|v| *v == "--all").count() > 1
        || args.iter().filter(|v| *v == "--json").count() > 1
        || args.iter().filter(|v| *v == "--dry-run").count() > 1
    {
        if json {
            println!("{}", serde_json::json!({"error":"invalid arguments"}));
        } else {
            eprintln!("{HELP}");
        }
        std::process::exit(2);
    }
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute() && p != Path::new("/"))
        .unwrap_or_else(|| {
            eprintln!("ty: invalid HOME");
            std::process::exit(1)
        });
    let bin = home.join(".local/bin");
    let link = bin.join("ty");
    let alias = bin.join("tally");
    let legacy = home.join(".local/share/tally/ty-cli/ty");
    let sub = match (dry, all) {
        (true, _) => "doctor",
        (false, true) => "uninstall-all",
        _ => verb,
    };
    let output = super::backend()
        .args(["harness", "tools", &format!("lifecycle-{sub}")])
        .stdin(Stdio::null())
        .output();
    let out = match output {
        Ok(o) => o,
        Err(e) => {
            eprintln!("ty: backend failed: {e}");
            std::process::exit(1)
        }
    };
    if !out.status.success() {
        eprint!("{}", String::from_utf8_lossy(&out.stderr));
        std::process::exit(out.status.code().filter(|n| *n > 0).unwrap_or(1));
    }
    let mut doc: serde_json::Value = match serde_json::from_slice(&out.stdout) {
        Ok(v) => v,
        Err(_) => {
            eprintln!("ty: unsupported backend response; update Tally.");
            std::process::exit(1)
        }
    };
    if !matches!(
        doc.get("state").and_then(|v| v.as_str()),
        Some("installed" | "incomplete" | "not-installed")
    ) || doc.get("changes").is_some_and(|v| !v.is_array())
        || !doc.is_object()
    {
        eprintln!("ty: unsupported backend response; update Tally.");
        std::process::exit(1);
    }
    if !dry
        && ((matches!(verb, "install" | "repair") && doc["state"] != "installed")
            || (verb == "uninstall" && doc["state"] != "not-installed"))
    {
        eprintln!("ty: backend did not complete {verb}. Run ty doctor.");
        std::process::exit(1);
    }
    if all && !dry && doc["retainedAdaptations"].as_u64() != Some(0) {
        eprintln!("ty: some adaptations remain. Review ty doctor before retrying.");
        std::process::exit(1);
    }
    if doc.get("changes").is_none() {
        doc["changes"] = serde_json::json!([]);
    }
    let exe = std::env::current_exe()
        .and_then(fs::canonicalize)
        .unwrap_or_else(|_| {
            eprintln!("ty: cannot identify executable");
            std::process::exit(1)
        });
    let mut s = status(&link, &exe, &legacy);
    let alias_status = || {
        if points_to(&alias, &exe) {
            "managed"
        } else if points_to(&alias, Path::new("ty")) && points_to(&link, &legacy) {
            "legacy"
        } else if present(&alias) {
            "conflict"
        } else {
            "absent"
        }
    };
    let mut a = alias_status();
    if bundle(&exe) && matches!(verb, "install" | "repair") {
        if s == "absent" && path_blocked(&bin, "ty") {
            s = "conflict";
        }
        if a == "absent" && (path_blocked(&bin, "tally") || s == "conflict" || s == "legacy") {
            a = "conflict";
        }
    }
    if bundle(&exe) && !dry && (verb == "install" || verb == "repair") {
        if s == "absent" || a == "absent" {
            if let Err(e) = fs::create_dir_all(&bin) {
                eprintln!("ty: cannot create shortcut directory: {e}");
                std::process::exit(1);
            }
            let mut created = Vec::new();
            for (path, state, target) in [(&link, s, exe.as_path()), (&alias, a, exe.as_path())] {
                if state == "absent" {
                    if let Err(e) = symlink(target, path) {
                        for (p, t) in created {
                            if points_to(p, t) {
                                let _ = fs::remove_file(p);
                            }
                        }
                        eprintln!("ty: cannot create shortcut: {e}");
                        std::process::exit(1);
                    }
                    created.push((path, target));
                }
            }
            s = status(&link, &exe, &legacy);
            if a != "conflict" {
                a = alias_status();
            }
        }
    } else if bundle(&exe) && !dry && verb == "uninstall" {
        for (path, target) in [(&alias, &exe), (&link, &exe)] {
            if points_to(path, target) && fs::remove_file(path).is_err() {
                eprintln!("ty: cannot remove shortcut {}", path.display());
                std::process::exit(1);
            }
        }
        s = status(&link, &exe, &legacy);
        a = alias_status();
    }
    let in_path =
        std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default()).any(|dir| dir == bin);
    doc["binOnPath"] = in_path.into();
    doc["dryRun"] = dry.into();
    doc["includeAdaptations"] = all.into();
    doc["shortcut"] = s.into();
    doc["alias"] = a.into();
    if json {
        println!("{doc}");
    } else {
        println!(
            "Tally integration: {}. Shortcut: {s}, alias: {a}.",
            doc["state"].as_str().unwrap()
        );
        if s == "conflict" || a == "conflict" {
            eprintln!("Existing command or PATH conflict. Inspect ~/.local/bin and PATH; resolve it manually, then run ty repair.");
        }
        if doc["retainedAdaptations"].as_u64().unwrap_or(0) > 0 {
            println!("Separate adaptations are present. Review ty uninstall --all --dry-run before removing them.");
        }
        if !in_path && s == "managed" {
            println!("Use ~/.local/bin/ty or add ~/.local/bin to PATH.");
        }
        if dry {
            println!("Preview only. No changes made.");
        }
        if doc["state"] == "incomplete" {
            println!("Run ty repair to restore missing files.");
        }
        if doc["state"] == "installed" {
            println!("In Codex, use /hooks to inspect hooks.");
        }
    }
}
