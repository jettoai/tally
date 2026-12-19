//! Where a hover card sits along the strip and how big it is. Points; the strip's own metrics
//! come in from the one place Swift states them.

pub const HEAD: f64 = 33.0;
pub const FOOT: f64 = 11.0;
/// Body rows plus the extra lines (folded rest, runs-dry) stop here.
pub const MAX_LINES: usize = 13;
pub const MAX_ROW: f64 = 18.0;
/// A card end closer than this to the strip's own end sits flush with it.
const SNAP: f64 = 36.0;
/// Least a card overhangs the strip's bottom when it runs on past it.
const MIN_OVERHANG: f64 = 14.0;
const BAR: f64 = 56.0;
const PERCENT: f64 = 30.0;
const GAP: f64 = 4.0;
const LEFT: f64 = 15.0;
const RIGHT: f64 = 11.0;
const TITLE_RIGHT: f64 = 21.0;
const TITLE_GAP: f64 = 6.0;

#[derive(Clone, Copy, Debug)]
pub struct Input {
    /// Lines in the card body (rows, folded line, runs-dry line).
    pub lines: usize,
    /// Strip bounds and ring centre. The first ring's card hangs from the top.
    pub strip_top: f64,
    pub strip_bottom: f64,
    pub centre_y: f64,
    pub first_ring: bool,
    /// Measured by Swift (only the system font knows): longest name, longest plan tag (0 for none),
    /// and the title's two runs.
    pub name_width: f64,
    pub tag_width: f64,
    pub title_width: f64,
    pub subtitle_width: f64,
    /// Account cards cap a name at 60 and the whole name column at 92.
    pub name_cap: f64,
    pub who_cap: f64,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Card {
    pub width: f64,
    pub top: f64,
    pub bottom: f64,
    pub row_height: f64,
}

pub fn card(i: Input) -> Card {
    let n = i.lines.max(1) as f64;
    let h = HEAD + 16.0 * n + FOOT;
    let tag = if i.tag_width > 0.0 { 5.0 + i.tag_width + 1.0 } else { 0.0 };
    let who = (i.name_width.min(i.name_cap).ceil() + tag).clamp(52.0, i.who_cap);
    let head = LEFT + i.title_width + TITLE_GAP + i.subtitle_width + TITLE_GAP + TITLE_RIGHT;
    let rows = LEFT + who + GAP + BAR + GAP + PERCENT + RIGHT;
    let width = 2.0 * (rows.max(head) / 2.0).ceil();
    let (t, b0) = (i.strip_top, i.strip_bottom);
    let mut a = if i.first_ring { t } else { (i.centre_y - h / 2.0).round() };
    let mut b = a + h;
    // An interior card can sit close to both ends on a compact strip. Snapping
    // to either end would make it slide past its ring and back on the next hover.
    if !i.first_ring && a >= t && b <= b0 {
        return Card { width, top: a, bottom: b, row_height: 16.0 };
    }
    if b0 - b < SNAP {
        b = b0;
        a = b0 - h;
    }
    if a - t < SNAP {
        a = t;
        b = if t + h > b0 {
            (t + h).max(b0 + MIN_OVERHANG)
        } else if b0 - t - h < SNAP {
            b0
        } else {
            t + h
        };
    }
    let row_height = ((b - a - HEAD - FOOT) / n).floor().min(MAX_ROW);
    // Both ends can snap even when the rows cannot fill the strip. Keep
    // the nearer end attached without leaving an empty tail below the rows.
    let filled = HEAD + row_height * n + FOOT;
    if a == t && b == b0 && b - a > filled {
        if !i.first_ring && i.centre_y > (t + b0) / 2.0 {
            a = b0 - filled;
        } else {
            b = t + filled;
        }
    }
    Card { width, top: a, bottom: b, row_height }
}
