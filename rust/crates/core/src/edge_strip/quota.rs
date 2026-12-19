//! What one ring says: the weighted weekly figure over the accounts that can be trusted, and
//! whether anything inside needs a look.
use super::{displayed, level_of, Level};

#[derive(Clone, Copy, Debug)]
pub struct Member {
    /// The plan's capacity multiple, from the one table in Swift (`FleetMath.memberWeights`).
    pub weight: f64,
    /// Weekly remaining, 0 to 100. None when the account reports no weekly window.
    pub weekly_left: Option<f64>,
    pub login_expired: bool,
    /// A held-over reading: never counted, shown as a dash.
    pub stale: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Reason {
    RunsDry,
    LoginExpired,
    LowAccount,
    /// No reading is fresh, so the ring has nothing to say but "look".
    NoFreshReading,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Ring {
    /// Weighted remaining as a whole percent. None: no figure (every member excluded, or the
    /// plans cannot be weighed, which is not guessed at).
    pub left: Option<u8>,
    /// Unrounded weighted remaining percentage for severity.
    pub remaining: Option<f64>,
    /// What the ring and its figure show: left or used by the display mode, together.
    pub shown: Option<u8>,
    pub attention: bool,
    pub reasons: Vec<Reason>,
    /// Index of the lowest fresh reading when there is a low-account warning.
    pub lowest: Option<usize>,
}

/// The same members the panel's weighted total counts: a held-over reading or a missing weekly window
/// stays out; a login that expired but still has a fresh reading counts (it turns the icon, not the sum).
fn countable(m: &Member) -> bool {
    !m.stale && m.weekly_left.is_some()
}

/// `weights_unknown`: some plan has no published multiple, so no honest combined figure exists.
pub fn ring(members: &[Member], runs_dry: bool, weights_unknown: bool, show_used: bool) -> Ring {
    let counted: Vec<&Member> = members.iter().filter(|m| countable(m)).collect();
    let total: f64 = counted.iter().map(|m| m.weight).sum();
    let left = if weights_unknown || total <= 0.0 {
        None
    } else {
        let sum: f64 = counted.iter().map(|m| m.weight * m.weekly_left.unwrap_or(0.0)).sum();
        Some((sum / total).clamp(0.0, 100.0))
    };
    let mut reasons = Vec::new();
    if runs_dry && !weights_unknown {
        reasons.push(Reason::RunsDry);
    }
    if members.iter().any(|m| m.login_expired) {
        reasons.push(Reason::LoginExpired);
    }
    let lowest = members.iter().enumerate()
        .filter(|(_, m)| countable(m))
        .filter_map(|(i, m)| m.weekly_left.map(|left| (i, left)))
        .filter(|(_, left)| level_of(*left) == Level::Critical)
        .min_by(|a, b| a.1.total_cmp(&b.1))
        .map(|(i, _)| i);
    if lowest.is_some() {
        reasons.push(Reason::LowAccount);
    }
    if !members.is_empty() && counted.is_empty() && !members.iter().any(|m| m.login_expired) {
        reasons.push(Reason::NoFreshReading);
    }
    Ring {
        left: left.map(|v| v.round() as u8),
        remaining: left,
        shown: left.map(|v| displayed(v.round(), show_used)),
        attention: !reasons.is_empty(),
        reasons,
        lowest,
    }
}
