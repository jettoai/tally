//! Which rows a hover card keeps when there are more accounts than it has room for.
use super::{displayed, level_of, Level};

#[derive(Clone, Copy, Debug)]
pub struct RowIn {
    /// Weekly remaining; None for a login-expired or held-over reading (no bar, no figure).
    pub left: Option<f64>,
    pub login_expired: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct RowOut {
    /// Index into the input.
    pub index: usize,
    pub level: Option<Level>,
    pub shown: Option<u8>,
    pub remaining: Option<f64>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Rest {
    pub count: usize,
    /// Smallest and largest displayed figure among the folded rows; None unless all of them have one.
    pub min: Option<u8>,
    pub max: Option<u8>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Plan {
    pub rows: Vec<RowOut>,
    pub rest: Option<Rest>,
}

/// Up to `room` lines: all rows when they fit, else the `room - 1` with least left (a login that
/// expired counts as least) and one folded line for the others. Display order never changes.
pub fn plan(rows: &[RowIn], room: usize, show_used: bool) -> Plan {
    let room = room.max(2);
    let rank = |r: &RowIn| if r.login_expired { -1.0 } else { r.left.unwrap_or(101.0) };
    let keep: Vec<usize> = if rows.len() <= room {
        (0..rows.len()).collect()
    } else {
        let mut order: Vec<usize> = (0..rows.len()).collect();
        order.sort_by(|&a, &b| rank(&rows[a]).total_cmp(&rank(&rows[b])));
        let mut k: Vec<usize> = order[..room - 1].to_vec();
        k.sort_unstable();
        k
    };
    let out = keep
        .iter()
        .map(|&i| RowOut {
            index: i,
            level: rows[i].left.map(level_of),
            shown: rows[i].left.map(|l| displayed(l, show_used)),
            remaining: rows[i].left,
        })
        .collect();
    let folded: Vec<u8> = (0..rows.len())
        .filter(|i| !keep.contains(i))
        .filter_map(|i| rows[i].left.map(|l| displayed(l, show_used)))
        .collect();
    let count = rows.len() - keep.len();
    let rest = (count > 0).then(|| Rest {
        count,
        // A range only when every folded row has a figure; a missing reading is never a 0%.
        min: if folded.len() == count { folded.iter().copied().min() } else { None },
        max: if folded.len() == count { folded.iter().copied().max() } else { None },
    });
    Plan { rows: out, rest }
}
