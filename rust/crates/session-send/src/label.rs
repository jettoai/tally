//! A window's NAME: `<checkout>/<provider>`, the last component of the directory it was launched in
//! and its provider. A convenience over the short address, which stays the one key: a name is
//! suffixed `#<address>` (or `#p<supervisor pid>` without one) on every row while two or more rows
//! share it, sleeping rows included so a name does not change when a window sleeps or wakes, and a
//! row whose directory is unknown (`?/<provider>`) is always suffixed. Resolution is
//! `resolve::match_label`; a name that matches two windows is refused, never picked.

use crate::resolve::Candidate;
use std::collections::HashMap;

/// The last component of a directory, case kept; None for one with no component (`/`, empty).
pub fn checkout_name(dir: &str) -> Option<&str> {
    dir.trim_end_matches('/').rsplit('/').next().filter(|s| !s.is_empty())
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Label {
    /// `<checkout>/<provider>`, the name before any suffix.
    pub base: String,
    /// What the row is shown as: `base`, or `base#<suffix>` when the base is shared or unknown.
    pub shown: String,
}

fn base(c: &Candidate) -> String {
    let checkout = c.directory.as_deref().and_then(checkout_name).unwrap_or("?");
    format!("{checkout}/{}", c.provider.as_deref().unwrap_or("?"))
}

/// What the row is suffixed with: its address, else `p<supervisor pid>`, else `?`.
fn suffix(c: &Candidate) -> String {
    match (&c.address, c.supervisor_pid) {
        (Some(a), _) => a.clone(),
        (None, Some(p)) => format!("p{p}"),
        (None, None) => "?".into(),
    }
}

/// Whether a written suffix names this row: either spelling it could have been shown with.
pub fn answers_to(c: &Candidate, written: &str) -> bool {
    c.address.as_deref() == Some(written) || c.supervisor_pid.is_some_and(|p| written == format!("p{p}"))
}

/// The name of every row, in roster order.
pub fn labels(cands: &[Candidate]) -> Vec<Label> {
    let bases: Vec<String> = cands.iter().map(base).collect();
    let mut count: HashMap<&str, usize> = HashMap::new();
    for b in &bases {
        *count.entry(b).or_default() += 1;
    }
    cands
        .iter()
        .zip(&bases)
        .map(|(c, b)| {
            let shared = count[b.as_str()] >= 2 || c.directory.as_deref().and_then(checkout_name).is_none();
            let shown = if shared { format!("{b}#{}", suffix(c)) } else { b.clone() };
            Label { base: b.clone(), shown }
        })
        .collect()
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Parsed {
    pub checkout: String,
    pub provider: String,
    pub suffix: Option<String>,
}

impl Parsed {
    pub fn base(&self) -> String {
        format!("{}/{}", self.checkout, self.provider)
    }
}

/// A written name: split at the LAST `/` (a checkout may hold `#`, never `/`), then the rest at its
/// first `#`. None for anything without a `/` (that is an address) or with an empty part.
pub fn parse(text: &str) -> Option<Parsed> {
    let (checkout, rest) = text.rsplit_once('/')?;
    let (provider, suffix) = match rest.split_once('#') {
        Some((p, s)) => (p, Some(s)),
        None => (rest, None),
    };
    if checkout.is_empty() || provider.is_empty() || suffix.is_some_and(str::is_empty) {
        return None;
    }
    Some(Parsed { checkout: checkout.into(), provider: provider.into(), suffix: suffix.map(Into::into) })
}

pub fn valid(text: &str) -> bool {
    parse(text).is_some()
}
