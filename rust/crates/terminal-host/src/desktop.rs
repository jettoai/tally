//! Herdr desktop v0.1.21, src/control.rs. Core and Tally allocate independent terminal numbers.
//! Only focus a pane in the local space of the running app, never a similarly named remote pane.
use crate::{claude_start::channel, herdr_core as core, host::Native};
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Read, Write};
use std::os::unix::net::UnixStream;
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::time::Duration;

pub mod spaces;

const LIMIT: Duration = Duration::from_millis(800);

/// Only for a reconnect menu. An explicit choice that is unavailable must not silently
/// select another app. The caller still lists the usable alternatives.
pub fn preferred<'a>(preference: &'a str, previous: Option<&'a str>, system: Option<&'a str>, available: &[String]) -> Option<&'a str> {
    let usable = |id: &&str| available.iter().any(|app| app == id);
    match preference {
        "auto" => previous.filter(usable).or_else(|| system.filter(usable)),
        "system" => system.filter(usable),
        id => Some(id).filter(usable),
    }
}

/// A private, one-use document opened by the chosen terminal. Never paste into a live
/// composer. Only the app's helper and the registry address enter the script.
pub fn attach_document(helper: &Path, address: &str) -> Option<String> {
    if !helper.is_absolute() || !helper.is_file() || !address.starts_with('t') || address.len() < 2
        || !address.bytes().all(|c| c.is_ascii_alphanumeric()) { return None }
    let executable = helper.to_str()?.replace('\'', "'\\''");
    let path = std::env::temp_dir().join(format!("tally-{}.command", crate::random_hex(16).ok()?));
    let name = path.to_str()?.to_owned();
    let mut file = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o700).open(&path).ok()?;
    if writeln!(file, "#!/bin/sh\n/bin/rm -f -- \"$0\" || exit 1\nexec '{executable}' attach {address}").is_err() {
        let _ = std::fs::remove_file(path);
        return None;
    }
    Some(name)
}

pub struct Desktop<'a> {
    pub home: &'a Path,
    pub pid: u32,
}

impl Desktop<'_> {
    fn request(&self, command: Value) -> Option<Value> {
        if self.pid == 0 { return None }
        let mut socket = UnixStream::connect(self.home.join(".config/herdr-app/herdr-app.sock")).ok()?;
        let (uid, pid) = channel::peer(&socket)?;
        // SAFETY: geteuid has no arguments or memory preconditions.
        if pid != self.pid || uid != unsafe { libc::geteuid() } { return None }
        socket.set_read_timeout(Some(LIMIT)).ok()?;
        socket.set_write_timeout(Some(LIMIT)).ok()?;
        writeln!(socket, "{command}").ok()?;
        let mut line = Vec::new();
        BufReader::new(socket.take(2 << 20)).read_until(b'\n', &mut line).ok()?;
        if line.last() != Some(&b'\n') { return None }
        let reply: Value = serde_json::from_slice(&line).ok()?;
        (reply.get("error").is_none() && !reply.is_null()).then_some(reply)
    }

    pub fn pane(&self, n: &Native, supervisor: u32, focus: bool) -> Option<String> {
        let terminal = n.terminal.as_deref()?;
        let socket = self.home.join(".local/state/herdr-core/default/default.sock");
        if !n.core_bound() || Path::new(n.socket.as_deref()?) != socket { return None }
        let (mut conn, hello) = core::connect_within(&socket, false, LIMIT).ok()?;
        let verify = |conn: &mut core::Conn| {
            let t = core::Terminal::from_json(&conn.get_raw(terminal).ok()?)?;
            core::verify_core(n, &hello.core_id, &t, supervisor, &core::REAL).ok()
        };
        verify(&mut conn)?;
        let pane = focus_pane(terminal, focus, |msg| self.request(msg))?;
        verify(&mut conn)?;
        Some(pane)
    }

    pub fn focused(&self, pane: &str) -> bool {
        self.request(json!({"status":true})).is_some_and(|s| s["focused_pane"] == pane)
    }

}

fn local_pane(list: &Value, terminal: &str) -> Option<String> {
    let mut found = None;
    for space in list["spaces"].as_array()? {
        if space.get("machine") != Some(&Value::Null) { continue }
        for tab in space["tabs"].as_array()? {
            for item in tab["terminals"].as_array()? {
                if item["terminal"] != terminal { continue }
                if found.is_some() { return None }
                found = Some(item["pane"].as_str().filter(|p| !p.is_empty())?.to_owned());
            }
        }
    }
    found
}

fn focus_pane(terminal: &str, focus: bool, mut request: impl FnMut(Value) -> Option<Value>) -> Option<String> {
    let pane = local_pane(&request(json!({"ls":true}))?, terminal)?;
    if focus {
        request(json!({"do":"pane.focus","args":{"pane":pane}}))?;
        if request(json!({"status":true}))?["focused_pane"] != pane
            || local_pane(&request(json!({"ls":true}))?, terminal)? != pane { return None }
    }
    Some(pane)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preference_never_guesses_from_the_install_order() {
        let available = ["ghostty".to_string(), "herdr".to_string(), "terminal".to_string()];
        let pick = |pref, front| preferred(pref, Some(front), Some("terminal"), &available);
        assert_eq!(pick("auto", "herdr"), Some("herdr"));
        assert_eq!(pick("auto", "browser"), Some("terminal"));
        assert_eq!(pick("ghostty", "herdr"), Some("ghostty"));
        assert_eq!(pick("system", "herdr"), Some("terminal"));
        assert_eq!(pick("missing", "herdr"), None);
        assert_eq!(preferred("auto", None, Some("editor"), &available), None);
    }

    #[test]
    fn command_is_one_use_and_carries_only_the_validated_target() {
        use std::os::unix::fs::MetadataExt;
        let helper = Path::new("/bin/echo");
        assert!(attach_document(helper, "t7; exit").is_none());
        let doc = attach_document(helper, "t2n").unwrap();
        assert_eq!(std::fs::metadata(&doc).unwrap().mode() & 0o077, 0);
        let run = std::process::Command::new(&doc).output().unwrap();
        assert!(run.status.success());
        assert_eq!(run.stdout, b"attach t2n\n");
        assert!(!Path::new(&doc).exists());
    }

    fn space(machine: Value, pane: &str) -> Value {
        json!({"id":"s1","machine":machine,"active":true,"tabs":[{"terminals":[{"terminal":"t7","pane":pane}]}]})
    }

    #[test]
    fn focus_only_the_verified_local_pane_and_confirm_the_result() {
        let list = json!({"spaces":[space(json!("remote"),"other"),space(Value::Null,"p9")]});
        let mut sent = vec![];
        let result = focus_pane("t7", true, |m| {
            sent.push(m.clone());
            if m["ls"] == true { Some(list.clone()) } else { Some(json!({"focused_pane":"p9"})) }
        });
        assert_eq!(result.as_deref(), Some("p9"));
        assert_eq!(sent, [json!({"ls":true}), json!({"do":"pane.focus","args":{"pane":"p9"}}), json!({"status":true}), json!({"ls":true})]);
        assert!(focus_pane("t7", true, |m| Some(if m["ls"] == true { list.clone() } else { json!({"focused_pane":"other"}) })).is_none());
    }

    #[test]
    fn ambiguous_remote_or_missing_panes_never_cause_a_focus_request() {
        let local = space(Value::Null, "p1");
        for spaces in [json!([]), json!([space(json!("vps"),"p1")]), json!([local,local])] {
            assert!(focus_pane("t7", true, |msg| {
                assert_eq!(msg, json!({"ls":true}));
                Some(json!({"spaces":spaces}))
            }).is_none());
        }
    }
}
