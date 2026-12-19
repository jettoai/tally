//! One variable and one argument out of a process's `KERN_PROCARGS2` buffer. The environment of an
//! agent holds credentials, so nothing here builds a map of it: a caller names one key and gets that
//! value, or names argument 1 and gets a yes/no from a test it supplies.
//!
//! The buffer is an argument count, the executed path, NUL padding, that many arguments, then the
//! environment. The count is the only thing separating the two halves (a command line that mentions
//! a variable is not an environment), so the walk below uses it. Same layout and rule as
//! `environmentValue(procargs:key:)` in Tally/Core/SupervisorVersionStamp.swift.

#[derive(Clone, PartialEq, Eq, Debug)]
pub enum Env {
    Value(String),
    /// The environment was read and has no such key (or an empty one: an empty value is not an answer).
    Absent,
    /// The kernel would not say (another user's process, a platform binary, a process that ended).
    Unreadable,
}

type Fields<'a> = Vec<&'a [u8]>;

/// (arguments, environment entries) of a procargs buffer; None when it is not shaped like one.
fn split(buf: &[u8]) -> Option<(Fields<'_>, Fields<'_>)> {
    let argc = i32::from_ne_bytes(buf.get(..4)?.try_into().ok()?);
    let argc = usize::try_from(argc).ok()?;
    let parts: Vec<&[u8]> = buf[4..].split(|b| *b == 0).collect();
    // parts[0] is the executed path; the padding after it is a run of empty fields.
    let mut at = 1;
    while parts.get(at).is_some_and(|p| p.is_empty()) {
        at += 1;
    }
    let env_at = at.checked_add(argc)?;
    (env_at <= parts.len()).then(|| (parts[at..env_at].to_vec(), parts[env_at..].to_vec()))
}

pub fn value(buf: &[u8], key: &str) -> Env {
    let Some((_, env)) = split(buf) else { return Env::Unreadable };
    let prefix = format!("{key}=");
    match env.iter().find(|e| e.starts_with(prefix.as_bytes())) {
        Some(e) if e.len() > prefix.len() => Env::Value(String::from_utf8_lossy(&e[prefix.len()..]).into_owned()),
        _ => Env::Absent,
    }
}

/// Whether argument 1 (the script of an interpreter, the verb of a service) satisfies `test`. Option
/// words in front of it do not count as it: Gemini relaunches itself as `node --no-warnings=DEP0040
/// /opt/homebrew/bin/gemini`.
pub fn arg1_matches(buf: &[u8], test: &dyn Fn(&str) -> bool) -> bool {
    split(buf)
        .and_then(|(args, _)| args.iter().skip(1).find(|a| !a.starts_with(b"-")).map(|a| test(&String::from_utf8_lossy(a))))
        .unwrap_or(false)
}

/// The executed path and argument 0, nothing past them.
pub fn head(buf: &[u8]) -> Option<(String, String)> {
    let path = buf.get(4..)?.split(|b| *b == 0).next()?;
    let (args, _) = split(buf)?;
    Some((String::from_utf8_lossy(path).into_owned(), String::from_utf8_lossy(args.first()?).into_owned()))
}

/// The raw buffer of `pid`, sized first and then filled; None for anything the kernel refuses.
#[cfg(target_os = "macos")]
pub fn read_procargs(pid: u32) -> Option<Vec<u8>> {
    let mut mib = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid as libc::c_int];
    let mut size = 0usize;
    // SAFETY: sysctl with a null buffer only reports the size; the second call writes at most `size` bytes.
    unsafe {
        if libc::sysctl(mib.as_mut_ptr(), 3, std::ptr::null_mut(), &mut size, std::ptr::null_mut(), 0) != 0 || size == 0 {
            return None;
        }
        let mut buf = vec![0u8; size];
        if libc::sysctl(mib.as_mut_ptr(), 3, buf.as_mut_ptr().cast(), &mut size, std::ptr::null_mut(), 0) != 0 || size == 0 {
            return None;
        }
        buf.truncate(size);
        Some(buf)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// argc, path, padding, args, env: the layout the kernel documents.
    fn buf(path: &str, args: &[&str], env: &[&str]) -> Vec<u8> {
        let mut b = (args.len() as i32).to_ne_bytes().to_vec();
        for s in std::iter::once(&path).chain(std::iter::once(&"")).chain(args.iter()).chain(env.iter()) {
            b.extend_from_slice(s.as_bytes());
            b.push(0);
        }
        b
    }

    #[test]
    fn a_key_is_read_from_the_environment_and_never_from_the_arguments() {
        let b = buf("/bin/x", &["x", "TALLY_SUPERVISOR_PID=9"], &["A=1", "TALLY_SUPERVISOR_PID=42", "EMPTY="]);
        assert_eq!(value(&b, "TALLY_SUPERVISOR_PID"), Env::Value("42".into()));
        assert_eq!(value(&b, "A"), Env::Value("1".into()));
        assert_eq!(value(&b, "EMPTY"), Env::Absent);
        assert_eq!(value(&b, "NOPE"), Env::Absent);
        let only_in_args = buf("/bin/x", &["x", "K=v"], &["A=1"]);
        assert_eq!(value(&only_in_args, "K"), Env::Absent);
    }

    #[test]
    fn a_buffer_that_is_not_procargs_is_unreadable() {
        assert_eq!(value(&[1, 0], "K"), Env::Unreadable);
        assert_eq!(value(&[9, 0, 0, 0, b'x', 0], "K"), Env::Unreadable);
    }

    #[test]
    fn the_head_is_the_saved_path_and_argument_zero_and_never_the_environment() {
        let b = buf("/opt/homebrew/bin/codex", &["codex", "app-server"], &["TOKEN=secret"]);
        assert_eq!(head(&b), Some(("/opt/homebrew/bin/codex".into(), "codex".into())));
        assert_eq!(head(&[1, 0]), None);
        assert_eq!(head(&buf("/bin/x", &[], &["A=1"])), None);
    }

    #[test]
    fn only_argument_one_is_offered_to_the_test() {
        let b = buf("/usr/bin/node", &["node", "/p/@anthropic-ai/claude-code/cli.js", "--x"], &["K=v"]);
        assert!(arg1_matches(&b, &|a| a.ends_with("claude-code/cli.js")));
        assert!(!arg1_matches(&b, &|a| a == "--x"));
        assert!(!arg1_matches(&buf("/usr/bin/node", &["node"], &[]), &|_| true));
        // Node's own options in front of the script are not the script (recorded on Gemini 0.35.3).
        let flagged = buf("/usr/bin/node", &["node", "--no-warnings=DEP0040", "/opt/homebrew/bin/gemini"], &[]);
        assert!(arg1_matches(&flagged, &|a| a.ends_with("/bin/gemini")));
        assert!(!arg1_matches(&flagged, &|a| a.starts_with("--no-warnings")));
    }
}
