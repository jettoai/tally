//! Read-only policy queries. No backend, shell, credentials or session state.
use std::ffi::OsString;
use tally_session_send::approval::{Adapter, Outcome};

pub const HELP: &str = "usage: ty approval <provider> [--check ask|deny [--interactive]] [--json]

Show the provider's approval capabilities. Use --check to preview one hook
decision. The default assumes no interactive prompt. --interactive models
a host with a user present. No prompt opens and no permission is granted.
Examples:
  ty approval codex --json
  ty approval claude --check ask --interactive --json";

#[derive(Debug, PartialEq)]
pub struct Query {
    pub provider: String,
    pub json: bool,
    pub check: Option<String>,
    pub interactive: bool,
}

pub fn parse(args: &[OsString]) -> Option<Query> {
    let mut args = args.iter();
    let provider = args.next()?.to_str()?;
    if provider.len() > 64
        || !provider.starts_with(|c: char| c.is_ascii_lowercase())
        || !provider
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
    {
        return None;
    }
    let mut query = Query {
        provider: provider.into(),
        json: false,
        check: None,
        interactive: false,
    };
    while let Some(arg) = args.next() {
        match arg.to_str()? {
            "--json" if !query.json => query.json = true,
            "--interactive" if !query.interactive => query.interactive = true,
            "--check" if query.check.is_none() => {
                let decision = args.next()?.to_str()?;
                if !matches!(decision, "ask" | "deny") {
                    return None;
                }
                query.check = Some(decision.to_owned());
            }
            _ => return None,
        }
    }
    (!query.interactive || query.check.is_some()).then_some(query)
}

impl Query {
    pub fn print(&self) {
        let adapter = Adapter::for_provider(&self.provider);
        let c = adapter.capabilities();
        let mut value = serde_json::json!({
            "provider": self.provider, "sourceAsk": c.source_ask, "nativeDialog": c.native_dialog,
            "reminder": c.reminder, "evidence": c.evidence, "autoApprove": false,
            "readOnly": true, "granted": false
        });
        if let Some(decision) = &self.check {
            let action = match adapter.route(decision, "", self.interactive, None) {
                Outcome::Prompt(_) => "native_prompt",
                Outcome::Deny(_) if decision == "ask" => "block_and_explain",
                Outcome::Deny(_) => "deny",
            };
            value["preview"] = serde_json::json!({
                "decision": decision, "interactive": self.interactive, "action": action
            });
        }
        if self.json {
            println!("{value}");
        } else {
            println!("{} approval support (read only)", self.provider);
            println!(
                "  Source ask    {}\n  Native dialog {}\n  Reminders     {}\n  Evidence      {}",
                c.source_ask, c.native_dialog, c.reminder, c.evidence
            );
            if let Some(action) = value["preview"]["action"].as_str() {
                println!("  Preview       {action}");
            }
            println!("No permission granted.");
        }
    }
}
