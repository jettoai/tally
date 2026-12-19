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
