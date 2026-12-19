use std::{collections::BTreeMap, path::PathBuf};
use tally_session_send::automation;

fn sample(home: &std::path::Path, event: &str, args: &[String]) -> Result<(), String> {
    if !automation::EVENTS.contains(&event) {
        return Err(format!(
            "unknown event. Choose from {}",
            automation::EVENTS.join(", ")
        ));
    }
    let mut run = false;
    let mut provider = None;
    let mut it = args.iter();
    while let Some(flag) = it.next() {
        match flag.as_str() {
            "--run" if !run => run = true,
            "--provider" if provider.is_none() => match it.next().map(String::as_str) {
                Some(p @ ("claude" | "codex")) => provider = Some(p),
                _ => return Err("expected claude or codex".into()),
            },
            _ => return Err(format!("invalid argument: {flag}")),
        }
    }
    let mut fields = BTreeMap::from([(
        "provider".to_string(),
        provider.unwrap_or("claude").to_string(),
    )]);
    if event == "account.low" {
        for (k, v) in [
            ("account_id", "example"),
            ("window", "weekly"),
            ("cycle", "2000000000"),
            ("threshold", "10"),
            ("remaining_percent", "10"),
        ] {
            fields.insert(k.into(), v.into());
        }
    } else {
        fields.insert("session".into(), "12345".into());
        if event.starts_with("wait.") {
            fields.insert("event_id".into(), "42".into());
        }
        let relaunched = matches!(event, "session.relaunched" | "account.switched");
        if relaunched || event == "session.relaunch-refused" {
            for (k, v) in [
                ("from_account_id", "example"),
                ("to_account_id", "example-2"),
                ("reason", "manual-switch"),
            ] {
                fields.insert(k.into(), v.into());
            }
        }
        if relaunched {
            for (k, v) in [
                ("account_id", "example-2"),
                ("state", "spawned"),
                ("child_pid", "12346"),
                ("resumed", "true"),
            ] {
                fields.insert(k.into(), v.into());
            }
        } else if event == "session.relaunch-refused" {
            fields.insert("state".into(), "held".into());
            fields.insert("kind".into(), "pre-spawn".into());
        }
    }
    if run {
        automation::dispatch_test(home, event, fields).map(|n| println!("Ran {n} hooks"))
    } else {
        automation::check(home)?;
        println!(
            "{}",
            serde_json::json!({"version":1,"test":true,"kind":event,"fields":fields})
        );
        Ok(())
    }
}

pub fn run(args: &[String]) -> i32 {
    let Some(home) = std::env::var_os("HOME").map(PathBuf::from) else {
        eprintln!("HOME is not set");
        return 1;
    };
    let result = match args {
        [cmd] if cmd == "list" => automation::list(&home).map(|items| {
            for item in items {
                println!("{item}");
            }
        }),
        [cmd] if cmd == "check" => {
            automation::check(&home).map(|n| println!("{n} hooks configured"))
        }
        [cmd, event, rest @ ..] if cmd == "test" => sample(&home, event, rest),
        _ => {
            Err("usage: ty hooks list|check|test <event> [--run] [--provider claude|codex]".into())
        }
    };
    match result {
        Ok(()) => 0,
        Err(e) => {
            eprintln!("hooks: {e}");
            1
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    /// `ty hooks test <event> --run` hands the sample to a script; return what the script read.
    fn sample_payload(event: &str) -> serde_json::Value {
        let home = std::env::temp_dir().join(format!("tally-ty-hooks-{}-{}", std::process::id(), event));
        let _ = std::fs::remove_dir_all(&home);
        std::fs::create_dir_all(home.join(".tally")).unwrap();
        let (script, output) = (home.join("hook"), home.join("output"));
        std::fs::write(&script, format!("#!/bin/sh\ncat > '{}'\n", output.display())).unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::write(home.join(".tally/hooks.json"), format!(r#"{{"hooks":[{{"on":"{event}","run":"~/hook"}}]}}"#)).unwrap();
        sample(&home, event, &["--run".to_string()]).unwrap();
        let v = serde_json::from_slice(&std::fs::read(&output).unwrap()).unwrap();
        std::fs::remove_dir_all(&home).unwrap();
        v
    }

    #[test]
    fn the_relaunch_samples_show_the_new_fields() {
        for event in ["session.relaunched", "account.switched"] {
            let f = &sample_payload(event)["fields"];
            for key in ["from_account_id", "to_account_id", "reason", "child_pid", "resumed", "account_id", "state"] {
                assert!(f.get(key).is_some(), "{event} sample lacks {key}: {f}");
            }
        }
        let f = &sample_payload("session.relaunch-refused")["fields"];
        assert_eq!((f["kind"].as_str(), f["state"].as_str(), f["reason"].as_str()), (Some("pre-spawn"), Some("held"), Some("manual-switch")));
    }
}
