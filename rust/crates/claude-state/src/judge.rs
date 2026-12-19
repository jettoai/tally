use crate::*;

fn version_verified(version: Option<&str>) -> bool {
    let Some(v) = version else { return false };
    let mut parts = v.split('.').map(|p| p.parse::<u32>());
    match (parts.next(), parts.next(), parts.next()) {
        (Some(Ok(a)), Some(Ok(b)), Some(Ok(c))) => (a, b, c) >= MIN_REGISTRY_VERSION,
        _ => false,
    }
}

fn registry_evidence(r: &Registry) -> Evidence {
    Evidence {
        source: "registry".into(),
        observed_at: r.observed_at,
        changed_at: r.status_updated_at,
        expires_at: Some(r.observed_at + REGISTRY_MAX_AGE),
    }
}

/// The frame a registry `waiting` reading names, or `Unknown` for an unlabelled build or a
/// `waitingFor` this code does not know.
fn registry_frame(r: &Registry) -> Frame {
    if !version_verified(r.version.as_deref()) {
        return Frame::Unknown;
    }
    match r.waiting_for.as_deref() {
        Some("permission prompt") => Frame::Permission,
        Some("input needed") => Frame::Question,
        Some("dialog open") => Frame::LocalMenu,
        _ => Frame::Unknown,
    }
}

fn judge_login(inputs: &Inputs) -> Login {
    let events = || inputs.logins.iter().filter(|e| e.stamp == inputs.identity.stamp);
    let mut latest: Option<Login> = None;
    for failure in events().filter(|e| e.kind == LoginKind::Failed) {
        let cleared_at = events()
            .filter(|e| e.kind == LoginKind::Succeeded && e.account == failure.account)
            .map(|e| e.at)
            .fold(f64::NEG_INFINITY, f64::max);
        let last_at = events()
            .filter(|e| e.kind == LoginKind::Failed && e.account == failure.account)
            .map(|e| e.at)
            .fold(f64::NEG_INFINITY, f64::max);
        if last_at <= cleared_at {
            continue;
        }
        let first_at = events()
            .filter(|e| e.kind == LoginKind::Failed && e.account == failure.account && e.at > cleared_at)
            .map(|e| e.at)
            .fold(f64::INFINITY, f64::min);
        let newer = match &latest {
            Some(Login::Failed { last_at: other, .. }) => last_at > *other,
            _ => true,
        };
        if newer {
            latest = Some(Login::Failed { account: failure.account.clone(), first_at, last_at });
        }
    }
    latest.unwrap_or(Login::NoFailure)
}

/// Judge one window. Generation and revision stay 0 here; `Tracker` owns them.
pub fn evaluate(inputs: &Inputs) -> Snapshot {
    let stamp = &inputs.identity.stamp;
    let now = inputs.now;
    // A reading speaks only for its own pid and only while fresh.
    let live = inputs
        .registry
        .as_ref()
        .filter(|r| r.pid == stamp.child_pid && now - r.observed_at <= REGISTRY_MAX_AGE);

    let (foreground, background) = match live {
        Some(r) => {
            let (fg, bg) = match r.status.as_str() {
                "busy" | "waiting" => (Foreground::Running, Background::Unknown),
                "idle" => (Foreground::Idle, Background::Unknown),
                // `shell`: Claude is back at the prompt only for a background shell; the foreground
                // claim is not made.
                "shell" => (Foreground::Unknown, Background::Present),
                _ => (Foreground::Unknown, Background::Unknown),
            };
            (
                Axis { value: fg, evidence: Some(registry_evidence(r)) },
                Axis { value: bg, evidence: Some(registry_evidence(r)) },
            )
        }
        None => (
            Axis { value: Foreground::Unknown, evidence: None },
            Axis { value: Background::Unknown, evidence: None },
        ),
    };

    // The roster speaks for background work; `shell` only lights "present" and never adds to its count.
    let mut background = background;
    let mut background_count = None;
    let mut background_tasks = vec![];
    if let Some(r) = &inputs.background {
        background_tasks = r.tasks.clone();
        let roster_evidence = || Evidence { source: "roster".into(), observed_at: r.as_of, changed_at: None, expires_at: None };
        match r.presence {
            Presence::Present => {
                background = Axis { value: Background::Present, evidence: Some(roster_evidence()) };
                background_count = r.count;
            }
            // Zero is believed only if the registry does not contradict it.
            Presence::None if background.value == Background::Present => {}
            Presence::None => {
                background = Axis { value: Background::None, evidence: Some(roster_evidence()) };
                background_count = r.count;
            }
            Presence::Unknown => {}
        }
    }

    let mut intervention: Axis<Option<Intervention>> = Axis { value: None, evidence: None };
    // Which evidence made the intervention call, set in the same branch that makes it.
    let mut intervention_reason = "";
    if let Some(r) = live.filter(|r| r.status == "waiting") {
        let frame = registry_frame(r);
        intervention_reason = match frame {
            Frame::Permission => "registry_permission_confirmed",
            Frame::Question => "registry_question_confirmed",
            Frame::LocalMenu => "registry_local_menu",
            Frame::Unknown => "registry_dialog_unlabelled",
        };
        intervention = Axis {
            value: Some(Intervention { frame, confirmed: true }),
            evidence: Some(registry_evidence(r)),
        };
    } else if let Some(since) = inputs.open_question {
        intervention_reason = "transcript_question";
        intervention = Axis {
            value: Some(Intervention { frame: Frame::Question, confirmed: true }),
            evidence: Some(Evidence { source: "transcript".into(), observed_at: now, changed_at: Some(since), expires_at: None }),
        };
    } else if let Some(n) = inputs
        .notice
        .as_ref()
        .filter(|n| n.stamp == *stamp && crate::notice::is_dialog(&n.kind))
    {
        // The registry writes `waiting` the moment a dialog opens and leaves it the moment it closes,
        // so a reading that changed after the notice says the dialog is already gone.
        let closed = live.and_then(|r| r.status_updated_at).is_some_and(|c| c >= n.at);
        if !closed && now - n.at <= UNCONFIRMED_NOTICE_TTL {
            intervention_reason = "notice_unconfirmed";
            intervention = Axis {
                value: Some(Intervention { frame: Frame::Unknown, confirmed: false }),
                evidence: Some(Evidence {
                    source: "notice".into(),
                    observed_at: n.at,
                    changed_at: Some(n.at),
                    expires_at: Some(n.at + UNCONFIRMED_NOTICE_TTL),
                }),
            };
        }
    }

    let mut logins = inputs.logins.clone();
    if let Some(n) = inputs.notice.as_ref().filter(|n| n.kind == "auth_success") {
        logins.push(LoginEvent {
            kind: LoginKind::Succeeded,
            at: n.at,
            account: inputs.identity.config_home.clone(),
            stamp: n.stamp.clone(),
        });
    }
    let login_value = judge_login(&Inputs { logins, ..inputs.clone() });

    let dialog_possible = intervention.value.is_some();
    let waiting_on_person = matches!(
        &intervention.value,
        Some(Intervention { frame: Frame::Permission | Frame::Question, confirmed: true })
    );
    let composer = if dialog_possible || foreground.value == Foreground::Running {
        Composer::Unavailable
    } else if foreground.value == Foreground::Idle {
        Composer::Available
    } else {
        Composer::Unknown
    };

    // The card and the reason it was chosen come out of one match, so they cannot drift apart.
    let (card, reason_code) = match &intervention.value {
        Some(Intervention { frame: Frame::Permission, confirmed: true }) => (Card::Permission, intervention_reason),
        Some(Intervention { frame: Frame::Question, confirmed: true }) => (Card::Question, intervention_reason),
        _ if matches!(login_value, Login::Failed { .. }) => (Card::LoginFailed, "login_failed"),
        // Frame type unknown, local menu or unconfirmed: say so instead of a calm label.
        Some(_) => (Card::Unknown, intervention_reason),
        None if background.value == Background::Present => (Card::RunningWithBackground, "background_present"),
        None => match foreground.value {
            Foreground::Running => (Card::Running, "registry_busy"),
            Foreground::Idle => (Card::IdleReady, "registry_idle"),
            Foreground::Unknown => (
                Card::Unknown,
                match (live, &inputs.registry) {
                    (Some(_), _) => "registry_status_unrecognized",
                    (None, Some(_)) => "evidence_stale",
                    (None, None) => "evidence_unavailable",
                },
            ),
        },
    };

    Snapshot {
        schema_version: SCHEMA_VERSION,
        window_generation: 0,
        conversation_generation: 0,
        revision: 0,
        child_pid: stamp.child_pid,
        proc_start: stamp.proc_start.clone(),
        conversation_id: stamp.conversation_id.clone(),
        config_home: inputs.identity.config_home.clone(),
        foreground,
        background,
        background_count,
        background_tasks,
        intervention,
        login: Axis { value: login_value, evidence: None },
        composer: Axis { value: composer, evidence: None },
        waiting_on_person,
        dialog_possible,
        card,
        reason_code,
    }
}
