//! `tally-swiftc`: the swiftc the Swift test suites see first in PATH (tests/bin/swiftc execs it).
//!
//! A suite compiles hundreds of files with one swiftc call, which the driver runs as one front end
//! per file, from scratch, every time. For a call with many sources and a main.swift this keeps one
//! object per file in `rust/target/swift-suites/<dir>` and lets the driver rebuild only what changed.
//! Every other call goes straight to /usr/bin/swiftc, as does `TALLY_SWIFTC_PLAIN=1`.
//! The static library is not a source the driver compares, so the link step always runs again.

use std::fs::{self, File};
use std::os::unix::process::ExitStatusExt;
use std::path::PathBuf;
use std::process::{Command, ExitCode};

const REAL: &str = "/usr/bin/swiftc"; // the xcrun entry: it also sets the SDK
const MIN_FILES: usize = 25;
const ENV_KEYS: [&str; 3] = ["MACOSX_DEPLOYMENT_TARGET", "SDKROOT", "DEVELOPER_DIR"];

#[derive(Debug, PartialEq)]
struct Job {
    files: Vec<String>,
    rest: Vec<String>,
    out: String,
    header: Option<String>,
    main: String,
}

/// None means "hand the call over unchanged".
fn plan(args: &[String]) -> Option<Job> {
    let (mut files, mut rest, mut out, mut header, mut main, mut named) = (vec![], vec![], None, None, None, false);
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "-o" => out = it.next().cloned(),
            "-import-objc-header" | "-module-name" => {
                let v = it.next()?;
                if a == "-import-objc-header" {
                    header = Some(v.clone());
                } else {
                    named = true;
                }
                rest.extend([a.clone(), v.clone()]);
            }
            "-wmo" | "-incremental" | "-output-file-map" | "-c" => return None,
            s if s.starts_with("-emit-") => return None,
            s if s.ends_with(".swift") => {
                if s.ends_with("/main.swift") {
                    main = Some(s.to_string());
                }
                files.push(s.to_string());
            }
            _ => rest.push(a.clone()),
        }
    }
    let (out, main) = (out?, main?);
    if files.len() < MIN_FILES {
        return None;
    }
    if !named {
        let module: String = out.rsplit('/').next()?.chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '_' }).collect();
        rest.extend(["-module-name".into(), module]);
    }
    Some(Job { files, rest, out, header, main })
}

fn obj_name(file: &str) -> String {
    file.replace(['/', '+'], "_")
}

fn map_json(store: &str, files: &[String]) -> String {
    let mut s = format!("{{\"\":{{\"swift-dependencies\":\"{store}/all.swiftdeps\"}}");
    for f in files {
        let o = format!("{store}/{}", obj_name(f));
        s += &format!(",\n\"{f}\":{{\"object\":\"{o}.o\",\"swift-dependencies\":\"{o}.swiftdeps\"}}");
    }
    s + "\n}\n"
}

/// Everything that is not a source file and still decides the result. Kept as full text: a changed
/// compiler, flag, file list, bridging header, C header or SDK variable starts the store over.
fn key_text(job: &Job) -> String {
    let version = Command::new(REAL).arg("--version").output().map(|o| [o.stdout, o.stderr].concat()).unwrap_or_default();
    key_from(&version, |key| std::env::var(key).unwrap_or_default(), job)
}

/// The pure part of `key_text`: the compiler version and the SDK variables come in as arguments, so a
/// test needs neither a swiftc run nor a changed process environment.
fn key_from(version: &[u8], env: impl Fn(&str) -> String, job: &Job) -> String {
    let mut k = String::from_utf8_lossy(version).into_owned();
    k += &format!("{:?}\n{:?}\n", job.rest, job.files);
    for key in ENV_KEYS {
        k += &format!("{key}={}\n", env(key));
    }
    let mut headers: Vec<PathBuf> = fs::read_dir("rust/include").into_iter().flatten().flatten().map(|e| e.path()).collect();
    headers.sort();
    headers.extend(job.header.iter().map(PathBuf::from));
    for h in headers {
        k += &format!("{}\n{}\n", h.display(), fs::read_to_string(&h).unwrap_or_default());
    }
    k
}

fn exit_code(s: std::process::ExitStatus) -> ExitCode {
    ExitCode::from(s.code().unwrap_or_else(|| 128 + s.signal().unwrap_or(0)) as u8)
}

fn build(job: &Job, store: &str) -> std::io::Result<ExitCode> {
    let key = key_text(job);
    if fs::read_to_string(format!("{store}/key")).ok().as_deref() != Some(&key) {
        let _ = fs::remove_dir_all(store);
        fs::create_dir_all(store)?;
        fs::write(format!("{store}/map.json"), map_json(store, &job.files))?;
    }
    let bin = format!("{store}/bin");
    let _ = fs::remove_file(&bin);
    let jobs = std::env::var("TALLY_SWIFT_JOBS").unwrap_or_else(|_| "8".into());
    let status = Command::new(REAL)
        .args(["-incremental", "-enable-batch-mode", "-j", &jobs, "-output-file-map", &format!("{store}/map.json")])
        .args(&job.rest)
        .args(["-o", &bin])
        .args(&job.files)
        .status()?;
    if status.success() {
        // The key lands only after a good build: a store whose first build failed starts over next time.
        fs::write(format!("{store}/key"), &key)?;
        fs::copy(&bin, &job.out)?;
    }
    Ok(exit_code(status))
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let plain = std::env::var_os("TALLY_SWIFTC_PLAIN").is_some_and(|v| !v.is_empty());
    let job = if plain { None } else { plan(&args) };
    let Some(job) = job else {
        return Command::new(REAL).args(&args).status().map_or(ExitCode::from(1), exit_code);
    };
    let cwd = std::env::current_dir().unwrap_or_default();
    let shared = format!("{}/rust/target/swift-suites/{}", cwd.display(), job.main.rsplit_once('/').map_or("", |d| d.0).replace('/', "_"));
    let _ = fs::create_dir_all(format!("{shared}/.."));
    // A file lock is released by the system when the process dies; a second run of the same suite in
    // this tree builds apart in a temp directory and keeps nothing.
    let lock = File::create(format!("{shared}.lock")).ok().filter(|f| f.try_lock().is_ok());
    let (store, apart) = match &lock {
        Some(_) => (shared, false),
        None => (format!("{}/tally-swiftc-{}", std::env::temp_dir().display(), std::process::id()), true),
    };
    let result = build(&job, &store);
    if apart {
        let _ = fs::remove_dir_all(&store);
    }
    result.unwrap_or_else(|e| {
        eprintln!("tally-swiftc: {e}");
        ExitCode::from(1)
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(list: &[&str]) -> Vec<String> {
        list.iter().map(|s| s.to_string()).collect()
    }

    fn many(extra: &[&str]) -> Vec<String> {
        let mut v: Vec<String> = (0..MIN_FILES - 1).map(|i| format!("t/f{i}.swift")).collect();
        v.push("t/main.swift".into());
        v.extend(extra.iter().map(|s| s.to_string()));
        v
    }

    #[test]
    fn big_call_with_main_and_out_is_taken() {
        let job = plan(&many(&["-o", "/x/run", "-I", "inc"])).unwrap();
        assert_eq!((job.files.len(), job.out.as_str(), job.main.as_str()), (MIN_FILES, "/x/run", "t/main.swift"));
        assert_eq!(job.rest, args(&["-I", "inc", "-module-name", "run"]));
    }

    #[test]
    fn calls_that_choose_their_own_build_pass_through() {
        for flag in ["-wmo", "-incremental", "-c", "-emit-module", "-emit-library"] {
            assert!(plan(&many(&["-o", "/x/run", flag])).is_none(), "{flag}");
        }
        assert!(plan(&many(&["-output-file-map", "m.json", "-o", "/x/run"])).is_none());
    }

    #[test]
    fn small_calls_and_calls_without_out_or_main_pass_through() {
        assert!(plan(&args(&["-o", "/x/run", "t/main.swift", "t/a.swift"])).is_none());
        assert!(plan(&many(&[])).is_none(), "no -o");
        let no_main: Vec<String> = (0..MIN_FILES).map(|i| format!("t/f{i}.swift")).chain(["-o".into(), "/x/r".into()]).collect();
        assert!(plan(&no_main).is_none());
    }

    #[test]
    fn a_named_module_is_kept_and_a_header_is_remembered() {
        let job = plan(&many(&["-o", "/x/run", "-module-name", "M", "-import-objc-header", "h.h"])).unwrap();
        assert_eq!(job.header.as_deref(), Some("h.h"));
        assert_eq!(job.rest.iter().filter(|a| *a == "-module-name").count(), 1);
    }

    #[test]
    fn key_changes_with_flags_files_and_environment() {
        let a = plan(&many(&["-o", "/x/run"])).unwrap();
        let b = plan(&many(&["-o", "/x/run", "-O"])).unwrap();
        let mut c = plan(&many(&["-o", "/x/run"])).unwrap();
        c.files.pop();
        let key = |job: &Job, version: &[u8], sdk: &str| key_from(version, |k| if k == "SDKROOT" { sdk.into() } else { String::new() }, job);
        let base = key(&a, b"swift 6", "");
        assert_ne!(base, key(&b, b"swift 6", ""));
        assert_ne!(base, key(&c, b"swift 6", ""));
        assert_eq!(base, key(&a, b"swift 6", ""));
        assert_ne!(base, key(&a, b"swift 7", ""));
        assert_ne!(base, key(&a, b"swift 6", "/somewhere/else"));
    }

    #[test]
    fn map_names_one_object_per_file() {
        let m = map_json("/s", &args(&["a/b+c.swift"]));
        assert!(m.contains("\"a/b+c.swift\":{\"object\":\"/s/a_b_c.swift.o\""), "{m}");
    }
}
