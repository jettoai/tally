//! Only the backend that observed this submission's turn can report completion.
use crate::{backend, result, ty_submit, ty_wait, ErrorKind};
use serde_json::{json, Value};
use std::ffi::OsString;
use std::os::unix::process::CommandExt;
use std::process::{self, Command, Stdio};

const JOB: &str = "TALLY_TY_PENDING_REQUEST";

pub fn save(doc: &Value, exit: i32) {
    if doc["transport"]["state"] != "dry-run"
        && doc["requestId"].is_string()
        && ty_wait::record(doc, exit).is_err()
    {
        eprintln!("ty: request history unavailable. Check the result before retrying.");
    }
}

fn finish(doc: Value, exit: i32, json: bool, job: Option<&str>) -> ! {
    if let Some(id) = job {
        let _ = ty_wait::finish(id, &doc, exit);
    } else {
        save(&doc, exit);
        if json {
            println!("{doc}")
        } else if let Some(msg) = doc["error"]["message"].as_str() {
            eprintln!("ty: {msg}")
        } else {
            println!(
                "{}  {}  receipt {}  turn {}  request {}",
                doc["target"]["address"].as_str().unwrap_or("-"),
                doc["transport"]["state"].as_str().unwrap_or("unknown"),
                doc["receipt"]["state"].as_str().unwrap_or("unconfirmed"),
                doc["completion"]["state"]
                    .as_str()
                    .unwrap_or("not_requested"),
                doc["requestId"].as_str().unwrap_or("-")
            );
        }
    }
    process::exit(exit)
}
fn failure(kind: ErrorKind, msg: &str) -> Value {
    serde_json::to_value(result::refused(kind, msg.into(), "type", vec![], None)).unwrap()
}

fn launch(p: &ty_submit::Plan) -> ! {
    let Ok(id) = ty_wait::begin() else {
        finish(
            failure(
                ErrorKind::TargetUnavailable,
                "Cannot create a private request record. Nothing sent.",
            ),
            1,
            p.json,
            None,
        )
    };
    // Re-enter the regular submit path by short address, never by a mutable project name.
    // No prompt is written to disk. Only a request ID crosses through the environment.
    let seconds = &p.argv[p.argv.iter().position(|s| s == "--timeout").unwrap() + 1];
    let child = std::env::current_exe().and_then(|exe| {
        Command::new(exe)
            .args([
                "submit",
                &p.address,
                "--json",
                "--wait",
                "--timeout",
                seconds,
                "--",
                p.argv.last().unwrap(),
            ])
            .env(JOB, &id)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .process_group(0)
            .spawn()
    });
    if child.is_err() {
        let doc = failure(
            ErrorKind::TargetUnavailable,
            "Could not start the submission. Nothing sent.",
        );
        let _ = ty_wait::finish(&id, &doc, 1);
        finish(doc, 1, p.json, None)
    }
    if p.json {
        println!(
            "{}",
            json!({"requestId":id,"status":"pending","target":{"address":p.address,"provider":p.provider}})
        );
    } else {
        println!("Pending  ty wait {id}");
    }
    process::exit(0)
}

pub fn submit(args: &[OsString]) -> ! {
    let json = args
        .iter()
        .take_while(|s| *s != "--")
        .any(|s| s == "--json");
    let job = std::env::var(JOB).ok();
    let p = ty_submit::prepare(args).unwrap_or_else(|(kind, msg)| {
        finish(failure(kind, msg), kind.exit_code(), json, job.as_deref())
    });
    if p.dry {
        let target = result::TargetInfo::local(Some(p.address), Some(p.provider), None);
        finish(
            serde_json::to_value(result::looked(Some(target), "type", "dry-run")).unwrap(),
            0,
            p.json,
            None,
        )
    }
    if p.asynchronous {
        launch(&p);
    }
    let out = backend()
        .env_remove(JOB)
        .args(&p.argv)
        .stdin(Stdio::null())
        .stderr(Stdio::inherit())
        .output();
    if let Ok(out) = out {
        let code = out.status.code().unwrap_or(1);
        if let Ok(doc) = serde_json::from_slice::<Value>(&out.stdout) {
            if doc["transport"]["kind"] == "type"
                && (doc["target"]["address"] == p.address
                    || (code != 0 && !doc["error"].is_null() && doc["target"].is_null()))
            {
                finish(doc, code, p.json, job.as_deref());
            }
        }
    }
    finish(
        json!({"error":{"kind":"unconfirmed","message":"Missing or mismatched submission result. Check the target before retrying."},"receipt":{"state":"unconfirmed"}}),
        1,
        p.json,
        job.as_deref(),
    )
}

pub fn claude(command: &[String], json: bool) -> ! {
    let out = backend()
        .args(command)
        .stdin(Stdio::null())
        .stderr(Stdio::inherit())
        .output();
    let Ok(out) = out else {
        eprintln!("ty: could not start the native message backend.");
        process::exit(1);
    };
    let exit = out.status.code().unwrap_or(1);
    if let Ok(doc) = serde_json::from_slice::<Value>(&out.stdout) {
        save(&doc, exit);
        if !json {
            if let Some(msg) = doc["error"]["message"].as_str() {
                eprintln!("ty: {msg}");
            } else {
                println!(
                    "{}  {}  receipt {}  request {}",
                    doc["target"]["address"].as_str().unwrap_or("-"),
                    doc["transport"]["state"].as_str().unwrap_or("unknown"),
                    doc["receipt"]["state"].as_str().unwrap_or("unconfirmed"),
                    doc["requestId"].as_str().unwrap_or("-")
                );
            }
            process::exit(exit);
        }
    } else if exit == 0 {
        eprintln!("ty: receipt unavailable. Check the window before retrying.");
        process::exit(1);
    }
    use std::io::Write;
    let _ = std::io::stdout().write_all(&out.stdout);
    process::exit(exit)
}
