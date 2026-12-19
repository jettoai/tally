//! Account row rules the Swift stores call through UniFFI: what happens to a nickname when its
//! account is removed and found again (labels.rs), which state a row is in (rows.rs) and which
//! answer to a read is still current (ledger.rs), what a row says while one account is being read and
//! whether it can be (operations.rs), what a row keeps of a failed or finished login renewal and
//! the cooldown after one (renewal.rs). Pure and I/O free: the host does the filesystem
//! and Keychain existence checks and hands the facts in. claude_usage.rs tells an account with no
//! plan from one whose read merely came back empty.
pub mod adoption;
pub mod claude_usage;
pub mod conversation_last_ran;
pub mod conversation_pin;
pub mod eligibility;
pub mod labels;
pub mod launch_homes;
pub mod ledger;
pub mod login_claim;
pub mod operations;
pub mod pending_removal;
pub mod removed_homes;
pub mod renewal;
pub mod roster;
pub mod rows;
