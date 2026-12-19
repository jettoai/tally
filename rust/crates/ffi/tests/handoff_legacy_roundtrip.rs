//! The old stores as the REAL core writers produce them (`conversation_pin::save`, `conversation_last_ran::record`),
//! imported into the snapshot, exported to a clean home and read back by the REAL core readers. The
//! hand-written fixtures of terminal-host/tests/handoff_legacy.rs cannot catch a drift of the old file
//! format; this can.
use std::path::PathBuf;
use tally_core::accounts::{conversation_last_ran as lr, conversation_pin as cp};
use tally_terminal_host::handoff::legacy::{export, import};
use tally_terminal_host::handoff::Snapshot;

const ID: &str = "fe24867f-0cdd-464c-ba72-20c9edd44375";
const OTHER: &str = "0a1b2c3d-1111-2222-3333-444455556666";
const NOW: u64 = 1_800_000_000_000;

fn root(tag: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("hl-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(d.join("proj")).unwrap();
    std::fs::canonicalize(d).unwrap()
}

#[test]
fn what_core_wrote_comes_back_to_core_unchanged() {
    let r = root("a");
    let cwd = r.join("proj").to_str().unwrap().to_string();
    let home = r.join("old");
    let pins = cp::dir(&home);
    let state = r.join("claude.json");
    std::fs::write(&state, r#"{"oauthAccount":{"emailAddress":"a@example.test"}}"#).unwrap();
    cp::save(&pins, "claude", &cwd, ID, "B", Some(&state), "11:100").unwrap();
    cp::save(&pins, "claude", &cwd, ID, "C", Some(&state), "11:200").unwrap();
    lr::record(&pins, "claude", &cwd, ID, "C", Some(&state), 777).unwrap();
    cp::save(&pins, "claude", &cwd, OTHER, "B", None, "12:300").unwrap();
    let want_pin = cp::load(&pins, "claude", &cwd, ID).unwrap();
    let want_other = cp::load(&pins, "claude", &cwd, OTHER).unwrap();
    let want_ran = match lr::lookup(&pins, "claude", &cwd, ID) {
        lr::Lookup::Found(x) => x,
        other => panic!("{other:?}"),
    };

    let mut snap = Snapshot::empty("g".into());
    let rep = import(&home.join(".tally"), &mut snap, NOW, &|_| false);
    assert_eq!((rep.pins, rep.last_ran, rep.unreadable.len(), rep.suspect_pins.len()), (2, 1, 0, 0), "{rep:?}");

    let out = r.join("new");
    export(&snap, &out.join(".tally")).unwrap();
    let back = cp::dir(&out);
    assert_eq!(cp::load(&back, "claude", &cwd, ID), Some(want_pin), "core reads the exported pin as the one it wrote");
    assert_eq!(cp::load(&back, "claude", &cwd, OTHER), Some(want_other));
    match lr::lookup(&back, "claude", &cwd, ID) {
        lr::Lookup::Found(x) => assert_eq!(x, want_ran),
        other => panic!("{other:?}"),
    }
    assert!(cp::has_request(&back, "claude", &cwd, "11:200"), "served requests survive the round trip");
}

/// The last-ran rule exists twice (core's file store, the snapshot); this ties the two: every
/// combination of an older or newer or equal generation, the same or another account and identity.
#[test]
fn the_snapshot_orders_last_ran_reports_exactly_as_core_does() {
    use tally_core::accounts::conversation_last_ran::{judge_report, LastRan};
    use tally_terminal_host::handoff::ConvKey;
    let key = ConvKey::new("claude", "/work/a", ID);
    let mut checked = 0;
    for old_gen in [None, Some(5u64)] {
        for new_gen in [3u64, 5, 7] {
            for same_account in [true, false] {
                for same_identity in [true, false] {
                    let uuid = Some("u-1".to_string());
                    let new_uuid = if same_identity { uuid.clone() } else { Some("u-2".to_string()) };
                    let new_account = if same_account { "A" } else { "B" };
                    let core_old = old_gen.map(|g| LastRan { version: 1, provider: "claude".into(), cwd: "/work/a".into(), conversation: ID.into(), account: "A".into(), identity_uuid: uuid.clone(), identity_email: None, generation: g, started_ms: 1 });
                    let core = judge_report(core_old.as_ref(), new_account, &new_uuid, &None, new_gen);
                    let mut snap = Snapshot::empty("g".into());
                    if let Some(g) = old_gen {
                        snap.report_ran(&key, "A", uuid.clone(), None, g, NOW);
                    }
                    let ours = snap.report_ran(&key, new_account, new_uuid, None, new_gen, NOW);
                    assert_eq!(format!("{core:?}"), format!("{ours:?}"), "old {old_gen:?} new {new_gen} same account {same_account} same identity {same_identity}");
                    checked += 1;
                }
            }
        }
    }
    assert_eq!(checked, 24);
}
