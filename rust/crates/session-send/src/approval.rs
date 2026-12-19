//! Approval routing and wait evidence. A hook decision is never proof that a
//! native dialog opened. Only the provider can display it and take the answer.
mod reason;
use sha2::{Digest, Sha256};

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Adapter {
    Claude,
    Codex,
    Unsupported,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Signal {
    ClaudeNotice,
    CodexOsc,
    Hook,
    Unverified,
}

#[derive(Debug, PartialEq, Eq)]
pub struct Capabilities {
    pub source_ask: &'static str,
    pub native_dialog: bool,
    pub reminder: bool,
    pub evidence: &'static str,
}

/// Only blocking source outcomes enter here. This API cannot grant permission.
#[derive(Debug, PartialEq, Eq)]
pub enum Outcome {
    Deny(String),
    Prompt(String),
}

impl Adapter {
    pub fn for_provider(provider: &str) -> Self {
        match provider {
            "claude" => Self::Claude,
            "codex" => Self::Codex,
            _ => Self::Unsupported,
        }
    }

    fn confirmation(self) -> Option<Signal> {
        match self {
            Self::Claude => Some(Signal::ClaudeNotice),
            Self::Codex => Some(Signal::CodexOsc),
            Self::Unsupported => None,
        }
    }

    fn can_prompt(self) -> bool {
        self == Self::Claude
    }

    pub fn capabilities(self) -> Capabilities {
        let evidence = self.confirmation();
        Capabilities {
            source_ask: if self.can_prompt() {
                "native_prompt"
            } else {
                "block_and_explain"
            },
            native_dialog: evidence.is_some(),
            reminder: evidence.is_some(),
            evidence: match evidence {
                Some(Signal::ClaudeNotice) => "claude_notice",
                Some(Signal::CodexOsc) => "codex_osc",
                _ => "unsupported",
            },
        }
    }

    /// The host supplies the target and interactivity, never the hook payload.
    /// Preserve hard denials. A headless invocation cannot answer a prompt.
    pub fn route(
        self,
        decision: &str,
        reason: &str,
        interactive: bool,
        bash: Option<&str>,
    ) -> Outcome {
        match decision {
            "deny" => Outcome::Deny(reason.into()),
            "ask" if interactive && self.can_prompt() => Outcome::Prompt(reason.into()),
            "ask" => {
                let digest = bash
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(|s| format!("{:x}", Sha256::digest(s.as_bytes())))
                    .unwrap_or_default();
                Outcome::Deny(reason::denial(reason, digest.get(..12).unwrap_or_default()))
            }
            _ => Outcome::Deny("Unsupported approval decision.".into()),
        }
    }

    pub fn confidence(self, signal: Signal) -> &'static str {
        if self.confirmation() == Some(signal) {
            "confirmed"
        } else {
            "suspected"
        }
    }

    pub fn should_remind(self, kind: &str, confidence: &str) -> bool {
        self.confirmation().is_some()
            && confidence == "confirmed"
            && matches!(kind, "permission" | "question")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_only_prompt_is_an_interactive_claude_ask() {
        for provider in ["claude", "codex", "gemini", "unknown", "", "Claude"] {
            let adapter = Adapter::for_provider(provider);
            let profile = adapter.capabilities();
            assert_eq!(
                profile.native_dialog,
                matches!(provider, "claude" | "codex")
            );
            for interactive in [true, false] {
                let hard = adapter.route("deny", "hard denial", interactive, None);
                assert_eq!(hard, Outcome::Deny("hard denial".into()));
                for invalid in ["allow", "defer", "approve", ""] {
                    assert!(matches!(
                        adapter.route(invalid, "", interactive, None),
                        Outcome::Deny(_)
                    ));
                }
                match adapter.route("ask", "Review write", interactive, None) {
                    Outcome::Prompt(reason) => {
                        assert!(interactive && provider == "claude");
                        assert_eq!(profile.source_ask, "native_prompt");
                        assert_eq!(reason, "Review write");
                    }
                    Outcome::Deny(reason) => {
                        assert!(!interactive || provider != "claude");
                        assert!(
                            reason.contains("[needs-approval]") && reason.contains("Review write")
                        );
                    }
                }
            }
        }
    }

    #[test]
    fn a_hook_or_another_providers_signal_cannot_trigger_a_reminder() {
        for adapter in [Adapter::Claude, Adapter::Codex, Adapter::Unsupported] {
            for signal in [
                Signal::ClaudeNotice,
                Signal::CodexOsc,
                Signal::Hook,
                Signal::Unverified,
            ] {
                let confidence = adapter.confidence(signal);
                let confirmed = matches!(
                    (adapter, signal),
                    (Adapter::Claude, Signal::ClaudeNotice) | (Adapter::Codex, Signal::CodexOsc)
                );
                assert_eq!(adapter.should_remind("permission", confidence), confirmed);
                assert_eq!(adapter.should_remind("question", confidence), confirmed);
                assert!(!adapter.should_remind("unknown", confidence));
            }
        }
    }
}
