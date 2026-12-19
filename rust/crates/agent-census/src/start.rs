//! `tally start --provider gemini`: where Gemini is installed and the argv that runs it. Gemini is not
//! one of Tally's supervised providers (no account, no supervisor), so the launch is a plain exec in
//! the terminal already in use; what Tally adds is that a missing executable says so plainly and
//! that `tally session list --all` can then tell what the window is doing.

use std::os::unix::fs::PermissionsExt;
use std::path::Path;

/// `gemini` as the first executable named so in an absolute `PATH` entry (symlinks followed, the
/// current directory never searched), then `args` as given.
pub fn gemini_argv(path_var: &str, args: &[String]) -> Result<Vec<String>, String> {
    let runnable = |p: &std::path::PathBuf| p.metadata().is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0);
    let found = path_var.split(':').filter(|d| d.starts_with('/')).map(|d| Path::new(d).join("gemini")).find(runnable);
    match found {
        Some(path) => Ok(std::iter::once(path.to_string_lossy().into_owned()).chain(args.iter().cloned()).collect()),
        None => Err("gemini is not installed: no executable named gemini in PATH. Install Gemini CLI, then run `tally start --provider gemini` again.".into()),
    }
}

/// What `tally start <args>` does first: the launch of the directory's own provider, Gemini run as is,
/// or a plain refusal (`code` is the exit code).
#[derive(Debug, PartialEq, Eq)]
pub enum StartPlan {
    Project,
    Gemini(Vec<String>),
    Refused { message: String, code: i32 },
}

/// `args` are the words after `start`; `path_var` is the PATH Gemini is looked up in.
pub fn plan_start(path_var: &str, args: &[String]) -> StartPlan {
    let Some(gemini_args) = tally_terminal_host::launch_args::gemini_start_args(args) else { return StartPlan::Project };
    match gemini_argv(path_var, &gemini_args) {
        Ok(argv) => StartPlan::Gemini(argv),
        Err(message) => StartPlan::Refused { message, code: 1 },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn start_plans_gemini_only_for_the_provider_flag_and_says_when_it_is_missing() {
        let dir = scratch("plan");
        let words = |s: &str| s.split_whitespace().map(String::from).collect::<Vec<_>>();
        let path = dir.display().to_string();
        assert_eq!(plan_start(&path, &words("--provider codex")), StartPlan::Project);
        assert_eq!(plan_start(&path, &words("--model --provider gemini")), StartPlan::Project);
        let StartPlan::Refused { message, code } = plan_start(&path, &words("--provider gemini")) else { panic!("no gemini yet") };
        assert!(message.contains("gemini is not installed") && code == 1, "{message} {code}");
        put(&dir, 0o755);
        let want = [dir.join("gemini").to_string_lossy().into_owned(), "--model".into(), "x".into()];
        assert_eq!(plan_start(&path, &words("--provider gemini -- --model x")), StartPlan::Gemini(want.to_vec()));
    }

    fn scratch(name: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("tally-start-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d
    }

    fn put(dir: &Path, mode: u32) {
        fs::write(dir.join("gemini"), "#!/bin/sh\n").unwrap();
        fs::set_permissions(dir.join("gemini"), fs::Permissions::from_mode(mode)).unwrap();
    }

    #[test]
    fn the_first_runnable_gemini_on_an_absolute_path_entry_runs_with_the_arguments_as_given() {
        let (plain, runnable) = (scratch("plain"), scratch("runnable"));
        put(&plain, 0o644);
        put(&runnable, 0o755);
        let path = format!("{}:relative/dir:{}", plain.display(), runnable.display());
        let args = vec!["--model".to_string(), "x y".to_string()];
        let argv = gemini_argv(&path, &args).unwrap();
        assert_eq!(argv, [runnable.join("gemini").to_string_lossy().into_owned(), "--model".into(), "x y".into()]);
    }

    #[test]
    fn a_missing_gemini_is_an_error_that_names_gemini() {
        let dir = scratch("empty");
        let err = gemini_argv(&dir.display().to_string(), &[]).unwrap_err();
        assert!(err.contains("gemini is not installed") && err.contains("PATH"), "{err}");
        assert!(gemini_argv("", &[]).is_err());
    }

    #[test]
    fn a_directory_called_gemini_and_a_relative_entry_are_not_gemini() {
        let dir = scratch("dirnamed");
        fs::create_dir(dir.join("gemini")).unwrap();
        fs::set_permissions(dir.join("gemini"), fs::Permissions::from_mode(0o755)).unwrap();
        assert!(gemini_argv(&dir.display().to_string(), &[]).is_err());
        // The cargo test directory is the current one: a relative `.` entry must not reach its files.
        assert!(gemini_argv(".:src:../agent-census", &[]).is_err());
    }
}
