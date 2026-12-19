mod common;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU8, Ordering};
use std::sync::Mutex;
use tally_session_send::machine::node_id;
use tally_session_send::machine_launch::{self as ml, Host, Planned, Step};
use tally_session_send::machine_send::{self as ms, Action, Begin, LaunchInfo, Lookup, Meta, Target};
use tally_session_send::registry::{self, Reading};

const NOW: i64 = 1_800_000_000_000;
// What the stand-in's `server_alive` answers: plainly gone, up, or could not be asked.
const GONE: u8 = 0;
const UP: u8 = 1;
const UNKNOWN: u8 = 2;
static N: AtomicU32 = AtomicU32::new(1);

/// A stand-in for the machine: plans sockets, counts starts, and publishes (or not) the window the real
/// supervisor would. `saw` is what the request ledger said at the moment `start` was called.
struct Fake {
    state: PathBuf,
    counter: PathBuf,
    plans: AtomicU32,
    starts: AtomicU32,
    alive: AtomicU8,
    /// How many times the server was asked about, and the ask on which the window gets published (0 = never).
    asks: AtomicU32,
    publish_at_ask: AtomicU32,
    publish_on_start: AtomicBool,
    start_fails: AtomicBool,
    watch: Mutex<Option<(String, String)>>,
    saw: Mutex<Option<Option<String>>>,
    /// A request id to ask `result` about from inside `start`, before the server is up; the answer lands in `asked`.
    ask_in_start: Mutex<Option<String>>,
    asked: Mutex<Option<Value>>,
    bindings: Mutex<HashMap<String, (u32, String)>>,
}

impl Fake {
    /// The supervisor `start` number `n` would have run (pid 5000+n); its sidecar and host binding.
    fn publish(&self, socket: &str, n: u32) {
        let r = Reading { supervisor_pid: 5000 + n, supervisor_start: format!("s{n}"), provider: "claude".into(), checkout: None, phase: "idle".into(), child_pid: Some(1), child_start: Some("c".into()), conversation_id: None };
        registry::publish(&self.state, &self.counter, &r).unwrap();
        self.bindings.lock().unwrap().insert(socket.into(), (5000 + n, format!("s{n}")));
    }
}

impl Host for Fake {
    fn plan(&self, _cwd: &str) -> Result<Planned, String> {
        let n = self.plans.fetch_add(1, Ordering::SeqCst) + 1;
        Ok(Planned { socket: format!("/hosts/{n}.sock"), session: format!("tally-{n}"), argv: vec!["tmux".into(), format!("{n}")] })
    }
    fn start(&self, argv: &[String]) -> Result<(), String> {
        let n = self.starts.fetch_add(1, Ordering::SeqCst) + 1;
        let socket = format!("/hosts/{}.sock", argv[1]);
        if let Some((node, id)) = self.watch.lock().unwrap().clone() {
            let seen = match ms::lookup_result(&self.counter, &node, &id, NOW).unwrap() {
                Lookup::Found(e) => Some(e.launch.and_then(|l| l.socket).unwrap_or_default()),
                _ => None,
            };
            *self.saw.lock().unwrap() = Some(seen);
        }
        if self.start_fails.load(Ordering::SeqCst) {
            return Err("no such file".into());
        }
        if let Some(id) = self.ask_in_start.lock().unwrap().clone() {
            let ctx = ml::Ctx { counter_dir: &self.counter, state_dir: &self.state, wait_ms: 0, poll_ms: 5 };
            *self.asked.lock().unwrap() = Some(serde_json::from_str(&ml::result_reply(&ctx, self, &id, None, NOW).unwrap()).unwrap());
            self.alive.store(UP, Ordering::SeqCst);
        }
        if self.publish_on_start.load(Ordering::SeqCst) {
            self.publish(&socket, n);
        }
        Ok(())
    }
    fn server_alive(&self, socket: &str) -> Option<bool> {
        let n = self.asks.fetch_add(1, Ordering::SeqCst) + 1;
        if n == self.publish_at_ask.load(Ordering::SeqCst) {
            self.publish(socket, 1);
        }
        match self.alive.load(Ordering::SeqCst) {
            GONE => Some(false),
            UP => Some(true),
            _ => None,
        }
    }
    fn supervisor_of(&self, socket: &str) -> Option<(u32, String)> {
        self.bindings.lock().unwrap().get(socket).cloned()
    }
}

struct Rig {
    state: PathBuf,
    counter: PathBuf,
    node: String,
    host: Fake,
}

impl Rig {
    fn new(tag: &str) -> Rig {
        let (state, counter) = (common::scratch(&format!("{tag}-state")), common::scratch(&format!("{tag}-counter")));
        let host = Fake {
            state: state.clone(),
            counter: counter.clone(),
            plans: 0.into(),
            starts: 0.into(),
            alive: UP.into(),
            asks: 0.into(),
            publish_at_ask: 0.into(),
            publish_on_start: true.into(),
            start_fails: false.into(),
            watch: Mutex::new(None),
            saw: Mutex::new(None),
            ask_in_start: Mutex::new(None),
            asked: Mutex::new(None),
            bindings: Mutex::new(HashMap::new()),
        };
        Rig { node: node_id(&counter).unwrap(), state, counter, host }
    }
    fn ctx(&self, wait_ms: u64) -> ml::Ctx<'_> {
        ml::Ctx { counter_dir: &self.counter, state_dir: &self.state, wait_ms, poll_ms: 5 }
    }
    fn payload(&self, id: &str, cwd: &str) -> String {
        json!({"nodeId": self.node, "requestId": id, "provider": "claude", "cwd": cwd}).to_string()
    }
    /// One whole launch call as `tally session machine launch` makes it.
    fn go(&self, payload: &str, refusal: Option<&str>, wait_ms: u64) -> Value {
        let c = self.ctx(wait_ms);
        let text = match ml::launch_begin(&c, &self.host, payload, NOW).unwrap() {
            Step::Reply(t) => t,
            Step::Preflight { .. } => ml::launch_run(&c, &self.host, payload, refusal, NOW).unwrap(),
        };
        serde_json::from_str(&text).unwrap()
    }
    fn result(&self, id: &str) -> Value {
        serde_json::from_str(&ml::result_reply(&self.ctx(0), &self.host, id, None, NOW).unwrap()).unwrap()
    }
    /// The document the ledger holds for `id` (None while the request has no final answer).
    fn stored(&self, id: &str) -> Option<String> {
        match ms::lookup_result(&self.counter, &self.node, id, NOW).unwrap() {
            Lookup::Found(e) => e.result,
            _ => panic!("no record"),
        }
    }
    fn ledger_exists(&self) -> bool {
        self.counter.join("machine-requests").exists()
    }
}

fn new_id() -> String {
    format!("{NOW}-aaaaaaaa-bbbb-4ccc-8ddd-{:012x}", N.fetch_add(1, Ordering::SeqCst))
}

/// A directory that is a Git checkout (`.git` directory), named `name` under a fresh scratch dir.
fn checkout(name: &str) -> String {
    let dir = common::scratch("co").join(name);
    std::fs::create_dir_all(dir.join(".git")).unwrap();
    dir.to_string_lossy().into_owned()
}

fn kind(d: &Value) -> &str {
    d["error"]["kind"].as_str().unwrap_or("")
}

#[test]
fn the_request_is_registered_with_its_server_before_the_server_is_started() {
    let r = Rig::new("order");
    let (id, cwd) = (new_id(), checkout("work"));
    *r.host.watch.lock().unwrap() = Some((r.node.clone(), id.clone()));
    let d = r.go(&r.payload(&id, &cwd), None, 1000);
    assert_eq!(*r.host.saw.lock().unwrap(), Some(Some("/hosts/1.sock".to_string())), "start ran before the ledger named the socket");
    let rec = registry::read(&r.state, 5001, "s1").unwrap();
    assert_eq!((d["state"].as_str(), d["error"].clone(), d["duplicate"].as_bool()), (Some("started"), Value::Null, Some(false)));
    assert_eq!(d["address"], rec.address);
    assert_eq!((d["supervisorPid"].as_u64(), d["supervisorStart"].as_str()), (Some(5001), Some("s1")));
    assert_eq!(d["bindingId"], rec.binding_id);
    assert_eq!((d["requestId"].as_str(), d["nodeId"].as_str(), d["provider"].as_str()), (Some(id.as_str()), Some(r.node.as_str()), Some("claude")));
}

#[test]
fn the_same_request_twice_opens_one_window_and_the_second_answer_is_the_first_window() {
    let r = Rig::new("twice");
    let (id, cwd) = (new_id(), checkout("work"));
    let a = r.go(&r.payload(&id, &cwd), None, 1000);
    let c = r.ctx(1000);
    assert!(matches!(ml::launch_begin(&c, &r.host, &r.payload(&id, &cwd), NOW).unwrap(), Step::Reply(_)), "a registered request was handed to a second caller to carry out");
    let b = r.go(&r.payload(&id, &cwd), None, 1000);
    // Even a caller that goes straight to the second phase starts nothing for a request that already has a server.
    let c = r.ctx(1000);
    let again: Value = serde_json::from_str(&ml::launch_run(&c, &r.host, &r.payload(&id, &cwd), None, NOW).unwrap()).unwrap();
    assert_eq!(again["address"], a["address"]);
    assert_eq!((r.host.starts.load(Ordering::SeqCst), r.host.plans.load(Ordering::SeqCst)), (1, 1));
    assert_eq!((a["duplicate"].clone(), b["duplicate"].clone()), (json!(false), json!(true)));
    let strip = |mut v: Value| {
        v.as_object_mut().unwrap().remove("duplicate");
        v
    };
    assert_eq!(strip(a.clone()), strip(b), "the second answer is the first window, field for field");
    assert_eq!(r.result(&id)["address"], a["address"], "a later lookup names the same window");
}

#[test]
fn one_id_for_another_cwd_provider_or_action_is_a_conflict_and_opens_nothing() {
    let r = Rig::new("conflict");
    let (id, cwd, other) = (new_id(), checkout("work"), checkout("other"));
    r.go(&r.payload(&id, &cwd), None, 1000);
    let d = r.go(&r.payload(&id, &other), None, 1000);
    assert_eq!((d["state"].as_str(), kind(&d)), (Some("not_started"), "request_conflict"));
    // The provider is part of what a request is: another provider under one id is another request.
    let meta = |provider: &str| Meta {
        target: Target { address: String::new(), supervisor_pid: 0, supervisor_start: String::new(), binding_id: String::new() },
        content_sha256: ms::content_digest(&format!("launch\n{provider}\n{cwd}")),
    };
    let info = |provider: &str| Some(LaunchInfo { provider: provider.into(), cwd: cwd.clone(), socket: None, session: None, server_started: false });
    let (id2, id3) = (new_id(), new_id());
    assert_eq!(ms::begin_action(&r.counter, &r.node, &id2, Action::Launch, &meta("claude"), info("claude"), NOW), Ok(Begin::Claimed));
    assert_eq!(ms::begin_action(&r.counter, &r.node, &id2, Action::Launch, &meta("codex"), info("codex"), NOW), Ok(Begin::Conflict));
    // One id space: an id that sent a line cannot open a window, and one that opened a window cannot send.
    let send_meta = Meta { target: Target { address: "t1".into(), supervisor_pid: 1, supervisor_start: "s".into(), binding_id: "b".into() }, content_sha256: "x".into() };
    assert_eq!(ms::begin_request(&r.counter, &r.node, &id3, &send_meta, NOW), Ok(Begin::Claimed));
    // Same digest, other action: a send naming the launch's own meta is still not that request.
    assert_eq!(ms::begin_request(&r.counter, &r.node, &id2, &meta("claude"), NOW), Ok(Begin::Conflict));
    assert_eq!(kind(&r.go(&r.payload(&id3, &cwd), None, 1000)), "request_conflict");
    let send = json!({"nodeId": r.node, "requestId": id, "line": "hi", "address": "t1", "supervisorPid": 1, "supervisorStart": "s", "bindingId": "b"}).to_string();
    let sctx = ms::Ctx { counter_dir: &r.counter, state_dir: &r.state, max_line_bytes: 200 };
    match ms::send_begin(&sctx, &send, NOW).unwrap() {
        ms::Step::Reply(t) => assert_eq!(serde_json::from_str::<Value>(&t).unwrap()["error"]["kind"], "request_conflict"),
        ms::Step::Deliver { .. } => panic!("an id that opened a window was used to type a line"),
    }
    assert_eq!(r.host.starts.load(Ordering::SeqCst), 1);
}

#[test]
fn a_request_that_is_wrong_before_anything_starts_leaves_no_record_and_no_server() {
    let r = Rig::new("refuse");
    let (id, cwd) = (new_id(), checkout("work"));
    let mut elsewhere = json!({"nodeId": "not-this-mac", "requestId": id, "provider": "claude", "cwd": cwd});
    assert_eq!(kind(&r.go(&elsewhere.to_string(), None, 0)), "node_mismatch");
    elsewhere["nodeId"] = r.node.clone().into();
    elsewhere["provider"] = "codex".into();
    assert_eq!(kind(&r.go(&elsewhere.to_string(), None, 0)), "unsupported_provider");
    elsewhere["provider"] = "claude".into();
    elsewhere["cwd"] = "work/relative".into();
    assert_eq!(kind(&r.go(&elsewhere.to_string(), None, 0)), "bad_request");
    elsewhere["cwd"] = cwd.into();
    elsewhere["requestId"] = "not-an-id".into();
    assert_eq!(kind(&r.go(&elsewhere.to_string(), None, 0)), "bad_request");
    assert_eq!(kind(&r.go("{", None, 0)), "bad_request");
    assert_eq!((r.host.plans.load(Ordering::SeqCst), r.host.starts.load(Ordering::SeqCst), r.ledger_exists()), (0, 0, false));
    let d = r.go(&r.payload(&format!("{}-aaaaaaaa-bbbb-4ccc-8ddd-000000000001", NOW - 2 * 3_600_000), &checkout("w")), None, 0);
    assert_eq!(kind(&d), "request_expired");
}

#[test]
fn the_five_kinds_of_cwd() {
    let r = Rig::new("cwd");
    let base = common::scratch("cwds");
    let (file, bare, worktree, spaced, inside) = (base.join("a file"), base.join("bare"), base.join("linked"), base.join("My Project"), base.join("repo/src/deep"));
    std::fs::write(&file, "x").unwrap();
    std::fs::create_dir_all(&bare).unwrap();
    std::fs::create_dir_all(&worktree).unwrap();
    std::fs::write(worktree.join(".git"), "gitdir: /elsewhere/.git/worktrees/linked\n").unwrap();
    std::fs::create_dir_all(spaced.join(".git")).unwrap();
    std::fs::create_dir_all(&inside).unwrap();
    std::fs::create_dir_all(base.join("repo/.git")).unwrap();
    let ask = |p: &Path| r.go(&r.payload(&new_id(), &p.to_string_lossy()), None, 1000);
    let (gone, notdir, nogit) = (ask(&base.join("missing")), ask(&file), ask(&bare));
    assert_eq!((kind(&gone), kind(&notdir), kind(&nogit)), ("checkout_not_found", "checkout_not_found", "not_a_checkout"));
    assert_eq!(r.host.starts.load(Ordering::SeqCst), 0);
    for ok in [&worktree, &spaced, &inside] {
        let d = ask(ok);
        assert_eq!(d["state"], "started", "{ok:?}: {d}");
    }
}

#[test]
fn a_server_with_no_window_yet_is_pending_and_a_later_lookup_finds_the_window() {
    let r = Rig::new("pending");
    r.host.publish_on_start.store(false, Ordering::SeqCst);
    let (id, cwd) = (new_id(), checkout("work"));
    let d = r.go(&r.payload(&id, &cwd), None, 0);
    assert_eq!((d["state"].as_str(), d["error"].clone(), d["address"].clone()), (Some("pending"), Value::Null, Value::Null));
    // Another window appears meanwhile: it is not this launch's.
    r.host.publish("/hosts/other.sock", 9);
    assert_eq!(r.result(&id)["state"], "pending", "another supervisor's window was taken for the launched one");
    r.host.publish("/hosts/1.sock", 1);
    let found = r.result(&id);
    assert_eq!((found["state"].as_str(), found["supervisorPid"].as_u64(), found["duplicate"].as_bool()), (Some("started"), Some(5001), Some(true)));
    r.host.alive.store(GONE, Ordering::SeqCst);
    r.host.bindings.lock().unwrap().clear();
    assert_eq!(r.result(&id)["state"], "started", "a started launch is never judged again");
    assert_eq!(r.host.starts.load(Ordering::SeqCst), 1, "asking never starts another window");
}

#[test]
fn a_server_that_died_without_a_window_is_not_started_and_stays_that_answer() {
    let r = Rig::new("dead");
    r.host.publish_on_start.store(false, Ordering::SeqCst);
    r.host.alive.store(GONE, Ordering::SeqCst);
    let (id, cwd) = (new_id(), checkout("work"));
    let d = r.go(&r.payload(&id, &cwd), None, 1000);
    assert_eq!((d["state"].as_str(), kind(&d)), (Some("not_started"), "launch_failed"));
    r.host.alive.store(UP, Ordering::SeqCst);
    assert_eq!(r.result(&id)["state"], "not_started", "a stored not_started is not re-judged");
    let r2 = Rig::new("nostart");
    r2.host.start_fails.store(true, Ordering::SeqCst);
    r2.host.alive.store(GONE, Ordering::SeqCst);
    let d = r2.go(&r2.payload(&new_id(), &checkout("work")), None, 1000);
    assert!(kind(&d) == "launch_failed" && d["error"]["message"].as_str().unwrap().contains("no such file"), "{d}");
}

#[test]
fn a_request_registered_and_never_planned_reads_as_unknown_not_as_not_started() {
    let r = Rig::new("unknown");
    let (id, cwd) = (new_id(), checkout("work"));
    let c = r.ctx(0);
    assert!(matches!(ml::launch_begin(&c, &r.host, &r.payload(&id, &cwd), NOW).unwrap(), Step::Preflight { .. }));
    for d in [r.result(&id), r.go(&r.payload(&id, &cwd), None, 0)] {
        assert_eq!((d["state"].as_str(), kind(&d), d["duplicate"].as_bool()), (Some("outcome_unknown"), "outcome_unknown", Some(true)), "{d} ledger: {:?}", std::fs::read_to_string(r.counter.join("machine-requests").join(format!("{id}.json"))));
    }
    assert_eq!(r.host.starts.load(Ordering::SeqCst), 0);
}

#[test]
fn a_launch_the_preflight_refused_says_so_with_its_sentence_and_the_same_id_gets_the_same_answer() {
    let r = Rig::new("preflight");
    let (id, cwd) = (new_id(), checkout("work"));
    let d = r.go(&r.payload(&id, &cwd), Some("--keep-running needs an eligible Claude account in Tally."), 1000);
    assert_eq!((d["state"].as_str(), kind(&d), d["error"]["message"].as_str()), (Some("not_started"), "launch_refused", Some("--keep-running needs an eligible Claude account in Tally.")));
    let again = r.go(&r.payload(&id, &cwd), None, 1000);
    assert_eq!((kind(&again), again["duplicate"].as_bool()), ("launch_refused", Some(true)));
    assert_eq!((r.host.plans.load(Ordering::SeqCst), r.host.starts.load(Ordering::SeqCst)), (0, 0), "a refused launch touched the host");
}

#[test]
fn a_send_record_from_before_launches_existed_reads_back_unchanged() {
    let r = Rig::new("old");
    let id = new_id();
    let doc = json!({"transport": {"written": "whole"}, "requestId": id, "nodeId": r.node, "written": "whole", "duplicate": false}).to_string();
    let old = json!({"version": 1, "requestId": id, "nodeId": r.node, "createdMs": NOW,
        "meta": {"target": {"address": "t1", "supervisorPid": 1, "supervisorStart": "s", "bindingId": "b"}, "contentSha256": "x"},
        "result": doc});
    std::fs::create_dir_all(r.counter.join("machine-requests")).unwrap();
    std::fs::write(r.counter.join("machine-requests").join(format!("{id}.json")), old.to_string()).unwrap();
    let via_send = serde_json::from_str::<Value>(&ms::result_reply(&r.counter, &id, None, NOW).unwrap()).unwrap();
    let via_launch = r.result(&id);
    assert_eq!(via_send, via_launch, "a send record reads the same through the launch-aware lookup");
    assert_eq!((via_send["written"].as_str(), via_send["duplicate"].as_bool()), (Some("whole"), Some(true)));
    let send_meta = Meta { target: Target { address: "t1".into(), supervisor_pid: 1, supervisor_start: "s".into(), binding_id: "b".into() }, content_sha256: "x".into() };
    assert!(matches!(ms::begin_request(&r.counter, &r.node, &id, &send_meta, NOW), Ok(Begin::Existing(e)) if e.action == Action::Send && e.launch.is_none()));
}

#[test]
fn of_many_launches_of_one_id_at_once_exactly_one_carries_it_out() {
    let r = Rig::new("race");
    let cwd = checkout("work");
    for _ in 0..20 {
        let id = new_id();
        let payload = r.payload(&id, &cwd);
        let c = r.ctx(0);
        let claimed = std::thread::scope(|s| {
            let tasks: Vec<_> = (0..8).map(|_| s.spawn(|| matches!(ml::launch_begin(&c, &r.host, &payload, NOW).unwrap(), Step::Preflight { .. }))).collect();
            tasks.into_iter().map(|t| t.join().unwrap()).filter(|&won| won).count()
        });
        assert_eq!(claimed, 1, "{claimed} callers were told to start a window for one request");
    }
}

#[test]
fn a_lookup_while_the_server_is_still_starting_says_unknown_and_the_launch_still_ends_started() {
    let r = Rig::new("starting");
    r.host.alive.store(GONE, Ordering::SeqCst);
    let (id, cwd) = (new_id(), checkout("work"));
    *r.host.ask_in_start.lock().unwrap() = Some(id.clone());
    let d = r.go(&r.payload(&id, &cwd), None, 1000);
    let asked = r.host.asked.lock().unwrap().clone().expect("start never ran");
    assert_eq!((asked["state"].as_str(), kind(&asked)), (Some("outcome_unknown"), "outcome_unknown"), "a server not yet up was judged gone: {asked}");
    assert_eq!(d["state"], "started", "{d}");
    assert_eq!(r.result(&id)["state"], "started", "the lookup stored an answer that the launch then lost");
}

#[test]
fn a_stored_answer_is_never_replaced_by_a_later_writer() {
    let r = Rig::new("once");
    let (id, cwd) = (new_id(), checkout("work"));
    let started = r.go(&r.payload(&id, &cwd), None, 1000);
    let late = json!({"state": "not_started", "error": {"kind": "launch_failed"}}).to_string();
    let kept = ms::record_result_once(&r.counter, &id, &late).unwrap().expect("a stored answer was overwritten");
    assert_eq!(serde_json::from_str::<Value>(&kept).unwrap()["address"], started["address"]);
    assert_eq!(r.result(&id)["state"], "started");
}

#[test]
fn a_server_that_was_started_and_later_gone_reads_unknown_and_is_not_stored() {
    let r = Rig::new("diedlater");
    r.host.publish_on_start.store(false, Ordering::SeqCst);
    let (id, cwd) = (new_id(), checkout("work"));
    assert_eq!(r.go(&r.payload(&id, &cwd), None, 0)["state"], "pending");
    r.host.alive.store(GONE, Ordering::SeqCst);
    for d in [r.result(&id), r.go(&r.payload(&id, &cwd), None, 0)] {
        assert_eq!((d["state"].as_str(), kind(&d), d["duplicate"].as_bool()), (Some("outcome_unknown"), "outcome_unknown", Some(true)), "{d}");
        assert!(d["error"]["message"].as_str().unwrap().contains("may have opened and ended"), "{d}");
    }
    assert_eq!(r.stored(&id), None, "a lookup stored an answer it cannot know");
    // The window turns out to be there (its supervisor publishes late): the same request is now started.
    r.host.publish("/hosts/1.sock", 1);
    let d = r.result(&id);
    assert_eq!((d["state"].as_str(), d["supervisorPid"].as_u64()), (Some("started"), Some(5001)), "{d}");
}

#[test]
fn a_server_that_cannot_be_asked_while_opening_is_waited_for_and_never_judged_gone() {
    let r = Rig::new("stall");
    r.host.publish_on_start.store(false, Ordering::SeqCst);
    r.host.alive.store(UNKNOWN, Ordering::SeqCst);
    // It answers late, inside the wait: the launch ends started, not at the first unanswered ask.
    r.host.publish_at_ask.store(4, Ordering::SeqCst);
    let (id, cwd) = (new_id(), checkout("work"));
    let d = r.go(&r.payload(&id, &cwd), None, 2000);
    assert_eq!((d["state"].as_str(), d["supervisorPid"].as_u64()), (Some("started"), Some(5001)), "{d}");
    assert!(r.host.asks.load(Ordering::SeqCst) >= 4);
    // It never answers within the wait: pending, nothing stored, and the window found afterwards is the answer.
    let r = Rig::new("stall2");
    r.host.publish_on_start.store(false, Ordering::SeqCst);
    r.host.alive.store(UNKNOWN, Ordering::SeqCst);
    let (id, cwd) = (new_id(), checkout("work"));
    let d = r.go(&r.payload(&id, &cwd), None, 100);
    assert_eq!((d["state"].as_str(), d["error"].clone()), (Some("pending"), Value::Null), "{d}");
    assert_eq!(r.stored(&id), None, "a server that could not be asked was recorded as an answer");
    assert_eq!(r.result(&id)["state"], "pending");
    assert_eq!(r.go(&r.payload(&id, &cwd), None, 0)["state"], "pending");
    assert_eq!(r.stored(&id), None);
    r.host.alive.store(UP, Ordering::SeqCst);
    r.host.publish("/hosts/1.sock", 1);
    let found = r.result(&id);
    assert_eq!((found["state"].as_str(), found["supervisorPid"].as_u64()), (Some("started"), Some(5001)), "{found}");
    assert_eq!(r.host.starts.load(Ordering::SeqCst), 1, "asking started another window");
}

#[test]
fn a_lookup_that_cannot_ask_the_server_says_pending_and_stores_nothing() {
    let r = Rig::new("lookupstall");
    r.host.publish_on_start.store(false, Ordering::SeqCst);
    let (id, cwd) = (new_id(), checkout("work"));
    assert_eq!(r.go(&r.payload(&id, &cwd), None, 0)["state"], "pending");
    r.host.alive.store(UNKNOWN, Ordering::SeqCst);
    let d = r.result(&id);
    assert_eq!((d["state"].as_str(), d["error"].clone(), d["duplicate"].as_bool()), (Some("pending"), Value::Null, Some(true)), "{d}");
    assert_eq!(r.stored(&id), None);
    r.host.alive.store(UP, Ordering::SeqCst);
    r.host.publish("/hosts/1.sock", 1);
    assert_eq!(r.result(&id)["state"], "started");
}

#[test]
fn a_request_on_record_is_answered_from_its_record_even_when_the_folder_is_out_of_sight() {
    let r = Rig::new("record");
    let (id, cwd) = (new_id(), checkout("work"));
    let a = r.go(&r.payload(&id, &cwd), None, 1000);
    assert_eq!(a["state"], "started");
    let gone = std::fs::canonicalize(&cwd).unwrap();
    let moved = gone.with_file_name("work-away");
    std::fs::rename(&gone, &moved).unwrap();
    let b = r.go(&r.payload(&id, &cwd), None, 1000);
    assert_eq!((b["state"].as_str(), b["address"].clone(), b["duplicate"].as_bool()), (Some("started"), a["address"].clone(), Some(true)), "{b}");
    // Another folder under the same id is another request, whether or not that folder exists.
    let missing = moved.with_file_name("never-there").to_string_lossy().into_owned();
    assert_eq!(kind(&r.go(&r.payload(&id, &missing), None, 1000)), "request_conflict");
    assert_eq!(kind(&r.go(&r.payload(&id, &checkout("other")), None, 1000)), "request_conflict");
    // No record: the folder is still checked first.
    assert_eq!(kind(&r.go(&r.payload(&new_id(), &cwd), None, 1000)), "checkout_not_found");
    assert_eq!(r.host.starts.load(Ordering::SeqCst), 1);
}
