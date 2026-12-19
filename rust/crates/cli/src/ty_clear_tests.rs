use super::*;

#[test]
fn isolated_supervisor_only_receives_a_current_idle_clear() {
    isolated_clear("claude", None);
}

#[test]
fn isolated_codex_clear_requires_the_same_conversation_and_reopen_policy() {
    isolated_clear("codex", Some("claude"));
}

// The 2026-12-19 window: no declared default, so the supervisor reopens it as a fresh Codex window.
#[test]
fn isolated_codex_clear_with_no_project_default_is_admitted_and_still_guards_the_policy() {
    isolated_clear("codex", None);
}

fn isolated_clear(provider: &'static str, project_default: Option<&'static str>) {
    let original = match project_default {
        Some(d) => format!(r#"{{"defaults":{{"/repo":"{d}"}}}}"#),
        None => r#"{"defaults":{}}"#.to_owned(),
    };
    let pid = std::process::id();
    let start = start_text(pid).unwrap();
    let root = std::env::temp_dir().join(format!("ty-clear-{provider}-{}-{pid}-{start}", project_default.unwrap_or("none")));
    fs::create_dir(&root).unwrap();
    let dir = root.join("supervisor-state");
    let input = root.join("input");

    let reading = registry::Reading {
        supervisor_pid: pid,
        supervisor_start: start.clone(),
        provider: provider.into(),
        checkout: Some("/repo".into()),
        phase: "idle".into(),
        child_pid: Some(pid),
        child_start: Some(start.clone()),
        conversation_id: (provider == "claude").then(|| "thread".into()),
    };
    let rec = registry::publish(&dir, &root.join("counter"), &reading).unwrap();
    let plan = Plan {
        root: root.clone(),
        pid,
        child: pid,
        address: rec.address.clone(),
        provider: provider.into(),
        account: "one".into(),
        conversation: "thread".into(),
        binding: rec.binding_id.clone(),
        default: project_default.map(Into::into),
        project: "/repo".into(),
        since: Value::Null,
    };
    let policy = root.join("project-policies.json");
    if provider == "codex" {
        let generation = start.parse::<i64>().unwrap();
        fs::write(&policy, &original).unwrap();
        fs::write(
            dir.join(format!("{pid}.monitoring")),
            json!({
                "provider":"codex","supervisorPID":pid,"supervisorStart":generation,
                "childPID":pid,"childStart":generation,"inputTTY":"/dev/ttys001",
                "nonce":"fixture","home":root
            })
            .to_string(),
        )
        .unwrap();
        fs::write(dir.join(pid.to_string()), format!("monitoring:{start}")).unwrap();
        fs::write(
            dir.join(format!("{pid}.codex-binding")),
            br#"{"sessionID":"thread"}"#,
        )
        .unwrap();
    }
    let state = |account: &str, activity: &str| {
        fs::write(dir.join(format!("{pid}.state")),
        json!({"project":"/repo","supervisorVersion":"0.85.150","background":"absent","childPid":pid,"accountID":account,"state":activity,"quiet":true}).to_string()).unwrap()
    };
    state("one", "idle");
    assert_eq!(plan.execute().unwrap_err(), BUSY);
    tasks::publish(&dir, pid, &start, Some(vec![])).unwrap();
    state("two", "idle");
    assert_eq!(plan.execute().unwrap_err(), STALE);
    state("one", "working");
    assert_eq!(plan.execute().unwrap_err(), BUSY);
    state("one", "idle");
    fs::write(
        root.join("project-policies.json"),
        br#"{"defaults":{"/repo":"codex"}}"#,
    )
    .unwrap();
    assert_eq!(plan.execute().unwrap_err(), STALE);
    if provider == "codex" {
        fs::write(&policy, &original).unwrap();
    } else {
        fs::remove_file(&policy).unwrap();
    }
    assert!(!input
        .join(store::Kind::Exact.slot_name(&pid.to_string()))
        .exists());
    let state_dir = dir.clone();
    let owner = start.clone();
    let observer = std::thread::spawn(move || {
        let until = Instant::now() + Duration::from_secs(3);
        loop {
            if let Some(claim) = store::claim(&input, store::Kind::Exact, &pid.to_string()) {
                let b: Value = serde_json::from_slice(claim.bytes()).unwrap();
                let pin: request::Pin = serde_json::from_value(b["pin"].clone()).unwrap();
                assert_eq!(
                    pin.binding_id,
                    format!("{}{}", guarded_clear::PREFIX, rec.binding_id)
                );
                assert!(!store::withdraw(
                    &input,
                    store::Kind::Exact,
                    &pid.to_string(),
                    claim.bytes()
                ));
                let check = || {
                    request::verify(
                        &state_dir,
                        &pin,
                        Clock::system().wall_ms(),
                        Some(&owner),
                        Some(&owner),
                    )
                };
                check().unwrap();
                tasks::publish(&state_dir, pid, &owner, None).unwrap();
                assert!(check().is_err());
                tasks::publish(&state_dir, pid, &owner, Some(vec![])).unwrap();
                check().unwrap();
                assert_eq!(b["pin"]["address"], rec.address);
                assert_eq!(b["composerOnly"], true);
                assert_eq!(b["life"], 1);
                assert_eq!(b["intent"], "clear");
                assert_eq!(b["text"], "/clear");
                let outcome = if provider == "codex" {
                    let binding = state_dir.join(format!("{pid}.codex-binding"));
                    fs::write(&binding, br#"{"sessionID":"other"}"#).unwrap();
                    assert!(check().is_err());
                    fs::write(&binding, br#"{"sessionID":"thread"}"#).unwrap();
                    fs::write(&policy, br#"{"defaults":{"/repo":"codex"}}"#).unwrap();
                    assert!(check().is_err());
                    fs::write(&policy, &original).unwrap();
                    check().unwrap();
                    "reopened-provider"
                } else {
                    let _permit = claim
                        .begin_write(&Clock::system(), pin.deadline_ms)
                        .unwrap();
                    check().unwrap();
                    "submitted"
                };
                let reply = json!({"epoch":b["epoch"],"outcome":outcome});
                claim
                    .report(reply.to_string().as_bytes(), provider == "claude")
                    .unwrap();
                break;
            }
            assert!(Instant::now() < until);
            std::thread::sleep(Duration::from_millis(10));
        }
    });
    assert_eq!(
        plan.execute().unwrap(),
        if provider == "codex" {
            "reopen-requested"
        } else {
            "submitted"
        }
    );
    observer.join().unwrap();
    let changed = registry::Reading {
        conversation_id: Some("different".into()),
        ..reading
    };
    registry::publish(&dir, &root.join("counter"), &changed).unwrap();
    assert_eq!(plan.execute().unwrap_err(), STALE);
    fs::remove_dir_all(root).unwrap();
}

// The 2026-12-19 window: a Codex session in a project that declared no default provider.
#[test]
fn a_codex_window_with_no_project_default_is_not_unsupported() {
    assert!(!reopen_unsupported("codex", None));
    assert!(!reopen_unsupported("codex", Some("claude")));
    assert!(!reopen_unsupported("codex", Some("codex")));
    assert!(!reopen_unsupported("claude", None));
    assert!(reopen_unsupported("gemini", None));
}
