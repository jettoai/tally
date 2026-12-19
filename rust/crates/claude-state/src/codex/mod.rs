//! Per-window Codex state judged from what Codex itself reports (window-state, Codex side).
//! See judge.rs for the rules; osc.rs and rollout.rs read the two sources.

pub mod image_watch;
pub mod interrupt;
mod judge;
pub mod launch_args;
pub mod launch_facts;
mod osc;
mod rollout;
mod turn;

pub use judge::{self_update_quiet, Approval, Approvals, ChildStamp, Observation, Verdict, Window, BACKGROUND_UNKNOWN, NO_STATUS, SIGN_IN};
pub use osc::{Kind, OscParser, Report, Status};
pub use rollout::{AgentEdge, Rollout};
pub use turn::{judge_codex_turn, CodexTurn};
