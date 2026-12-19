//! Stand-in hook command for the harness checks. Reads one hook event (JSON) on stdin.
//!   decide-second  deny when tool_input.file_path ends with second.txt, else ask (hookSpecificOutput form)
//!   block-second   {"decision":"block","reason":"second"} for second.txt, else {}
//!   log <path>     append the event, compact, as one line to <path>
//!   block-raw      {"decision":"block","reason":"raw patch"} when tool_input.command is truthy, else {}
use serde_json::{json, Value};
use std::io::{Read, Write};

fn truthy(value: &Value) -> bool {
    match value {
        Value::Null => false,
        Value::Bool(flag) => *flag,
        Value::Number(number) => number.as_f64().is_some_and(|n| n != 0.0),
        Value::String(text) => !text.is_empty(),
        Value::Array(items) => !items.is_empty(),
        Value::Object(map) => !map.is_empty(),
    }
}

fn is_second(event: &Value) -> bool {
    event["tool_input"]["file_path"].as_str().expect("tool_input.file_path").ends_with("second.txt")
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut raw = String::new();
    std::io::stdin().read_to_string(&mut raw).expect("read stdin");
    let event: Value = serde_json::from_str(&raw).expect("stdin is not JSON");
    let out = match args.first().map(String::as_str) {
        Some("decide-second") => {
            let decision = if is_second(&event) { "deny" } else { "ask" };
            json!({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": decision, "permissionDecisionReason": decision}})
        }
        Some("block-second") if is_second(&event) => json!({"decision": "block", "reason": "second"}),
        Some("block-second") => json!({}),
        Some("block-raw") if truthy(&event["tool_input"]["command"]) => json!({"decision": "block", "reason": "raw patch"}),
        Some("block-raw") => json!({}),
        Some("log") => {
            let path = args.get(1).expect("log needs a path");
            let mut file = std::fs::OpenOptions::new().create(true).append(true).open(path).expect("open log");
            writeln!(file, "{event}").expect("write log");
            return;
        }
        other => {
            eprintln!("hook_fixture: unknown mode {other:?}");
            std::process::exit(64);
        }
    };
    println!("{out}");
}
