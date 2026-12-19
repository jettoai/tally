//! UniFFI surface of the edge strip's rules (rust/crates/core/src/edge_strip): what a ring says,
//! which rows a hover card keeps, where the card sits, and how hovering moves between cards.
//! Swift hands facts in and draws what comes back; it decides none of these.
use tally_core::edge_strip::{self as es, fold, hover, layout, quota};

#[derive(uniffi::Record, Clone, Copy, Debug)]
pub struct FfiEdgeOrigin {
    pub x: f64,
    pub y: f64,
}

/// Right-aligned window origin in screen coordinates, inside the visible display area.
#[uniffi::export]
pub fn edge_origin(
    right: f64,
    bottom: f64,
    height: f64,
    window_width: f64,
    window_height: f64,
    centre_from_top: f64,
    fraction: f64,
) -> FfiEdgeOrigin {
    let (x, y) = es::placement::origin(
        right, bottom, height, window_width, window_height, centre_from_top, fraction,
    );
    FfiEdgeOrigin { x, y }
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiEdgeLevel {
    Normal,
    Warning,
    Critical,
}

impl From<es::Level> for FfiEdgeLevel {
    fn from(l: es::Level) -> Self {
        match l {
            es::Level::Normal => FfiEdgeLevel::Normal,
            es::Level::Warning => FfiEdgeLevel::Warning,
            es::Level::Critical => FfiEdgeLevel::Critical,
        }
    }
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiEdgeReason {
    RunsDry,
    LoginExpired,
    LowAccount,
    NoFreshReading,
}

#[derive(uniffi::Record, Clone, Debug)]
pub struct FfiEdgeMember {
    pub weight: f64,
    pub weekly_left: Option<f64>,
    pub login_expired: bool,
    pub stale: bool,
}

#[derive(uniffi::Record, Clone, Debug)]
pub struct FfiEdgeRing {
    pub left: Option<u8>,
    pub remaining: Option<f64>,
    pub shown: Option<u8>,
    pub attention: bool,
    pub reasons: Vec<FfiEdgeReason>,
    pub lowest: Option<u32>,
}

/// One provider's ring: the weighted weekly figure and whether anything inside needs a look.
#[uniffi::export]
pub fn edge_ring(members: Vec<FfiEdgeMember>, runs_dry: bool, weights_unknown: bool, show_used: bool) -> FfiEdgeRing {
    let m: Vec<quota::Member> = members
        .iter()
        .map(|m| quota::Member { weight: m.weight, weekly_left: m.weekly_left, login_expired: m.login_expired, stale: m.stale })
        .collect();
    let r = quota::ring(&m, runs_dry, weights_unknown, show_used);
    FfiEdgeRing {
        left: r.left,
        remaining: r.remaining,
        shown: r.shown,
        attention: r.attention,
        lowest: r.lowest.map(|i| i as u32),
        reasons: r
            .reasons
            .iter()
            .map(|x| match x {
                quota::Reason::RunsDry => FfiEdgeReason::RunsDry,
                quota::Reason::LoginExpired => FfiEdgeReason::LoginExpired,
                quota::Reason::LowAccount => FfiEdgeReason::LowAccount,
                quota::Reason::NoFreshReading => FfiEdgeReason::NoFreshReading,
            })
            .collect(),
    }
}

#[derive(uniffi::Record, Clone, Debug)]
pub struct FfiEdgeRowIn {
    pub left: Option<f64>,
    pub login_expired: bool,
}

#[derive(uniffi::Record, Clone, Debug)]
pub struct FfiEdgeRowOut {
    pub remaining: Option<f64>,
    pub index: u32,
    pub level: Option<FfiEdgeLevel>,
    pub shown: Option<u8>,
}

#[derive(uniffi::Record, Clone, Debug)]
pub struct FfiEdgeRest {
    pub count: u32,
    pub min: Option<u8>,
    pub max: Option<u8>,
}

#[derive(uniffi::Record, Clone, Debug)]
pub struct FfiEdgePlan {
    pub rows: Vec<FfiEdgeRowOut>,
    pub rest: Option<FfiEdgeRest>,
}

/// The most lines a card body holds (rows, the folded line and the runs-dry line together).
#[uniffi::export]
pub fn edge_max_lines() -> u32 {
    layout::MAX_LINES as u32
}

/// Which rows a card keeps, with each row's level and figure; `room` is the lines left for rows.
#[uniffi::export]
pub fn edge_plan_rows(rows: Vec<FfiEdgeRowIn>, room: u32, show_used: bool) -> FfiEdgePlan {
    let input: Vec<fold::RowIn> = rows.iter().map(|r| fold::RowIn { left: r.left, login_expired: r.login_expired }).collect();
    let p = fold::plan(&input, room as usize, show_used);
    FfiEdgePlan {
        rows: p
            .rows
            .iter()
            .map(|r| FfiEdgeRowOut { remaining: r.remaining, index: r.index as u32, level: r.level.map(Into::into), shown: r.shown })
            .collect(),
        rest: p.rest.map(|r| FfiEdgeRest { count: r.count as u32, min: r.min, max: r.max }),
    }
}

#[derive(uniffi::Record, Clone, Debug)]
pub struct FfiEdgeCardInput {
    pub lines: u32,
    pub strip_top: f64,
    pub strip_bottom: f64,
    pub centre_y: f64,
    pub first_ring: bool,
    pub name_width: f64,
    pub tag_width: f64,
    pub title_width: f64,
    pub subtitle_width: f64,
    pub name_cap: f64,
    pub who_cap: f64,
}

#[derive(uniffi::Record, Clone, Debug)]
pub struct FfiEdgeCard {
    pub width: f64,
    pub top: f64,
    pub bottom: f64,
    pub row_height: f64,
}

/// A card's width, top, bottom and row height along the strip.
#[uniffi::export]
pub fn edge_card_layout(i: FfiEdgeCardInput) -> FfiEdgeCard {
    let c = layout::card(layout::Input {
        lines: i.lines as usize,
        strip_top: i.strip_top,
        strip_bottom: i.strip_bottom,
        centre_y: i.centre_y,
        first_ring: i.first_ring,
        name_width: i.name_width,
        tag_width: i.tag_width,
        title_width: i.title_width,
        subtitle_width: i.subtitle_width,
        name_cap: i.name_cap,
        who_cap: i.who_cap,
    });
    FfiEdgeCard { width: c.width, top: c.top, bottom: c.bottom, row_height: c.row_height }
}

#[derive(uniffi::Record, Clone, Copy, Debug, Default)]
pub struct FfiEdgeHoverState {
    pub shown: Option<u8>,
    pub pinned: Option<u8>,
    pub pending: Option<u8>,
}

#[derive(uniffi::Enum, Clone, Copy, Debug)]
pub enum FfiEdgeHoverEvent {
    RingEntered { ring: u8 },
    PointerStays,
    PointerLeft,
    OpenTimerFired,
    CloseTimerFired,
    RingClicked { ring: u8 },
    Escape,
}

#[derive(uniffi::Enum, Clone, Copy, Debug)]
pub enum FfiEdgeWait {
    Cancel,
    Open { ms: u32 },
    Close { ms: u32 },
}

#[derive(uniffi::Record, Clone, Copy, Debug)]
pub struct FfiEdgeHoverStep {
    pub state: FfiEdgeHoverState,
    pub wait: FfiEdgeWait,
}

/// The next hover state and what the caller's one timer does.
#[uniffi::export]
pub fn edge_hover_step(state: FfiEdgeHoverState, event: FfiEdgeHoverEvent) -> FfiEdgeHoverStep {
    let s = hover::State { shown: state.shown, pinned: state.pinned, pending: state.pending };
    let e = match event {
        FfiEdgeHoverEvent::RingEntered { ring } => hover::Event::RingEntered(ring),
        FfiEdgeHoverEvent::PointerStays => hover::Event::PointerStays,
        FfiEdgeHoverEvent::PointerLeft => hover::Event::PointerLeft,
        FfiEdgeHoverEvent::OpenTimerFired => hover::Event::OpenTimerFired,
        FfiEdgeHoverEvent::CloseTimerFired => hover::Event::CloseTimerFired,
        FfiEdgeHoverEvent::RingClicked { ring } => hover::Event::RingClicked(ring),
        FfiEdgeHoverEvent::Escape => hover::Event::Escape,
    };
    let (n, w) = hover::step(s, e);
    FfiEdgeHoverStep {
        state: FfiEdgeHoverState { shown: n.shown, pinned: n.pinned, pending: n.pending },
        wait: match w {
            hover::Wait::Cancel => FfiEdgeWait::Cancel,
            hover::Wait::Open(ms) => FfiEdgeWait::Open { ms },
            hover::Wait::Close(ms) => FfiEdgeWait::Close { ms },
        },
    }
}

#[derive(uniffi::Enum, Clone, Copy, Debug)]
pub enum FfiDockEdge { Left, Right, Top, Bottom }

impl From<FfiDockEdge> for es::placement::DockEdge {
    fn from(edge: FfiDockEdge) -> Self {
        match edge { FfiDockEdge::Left => Self::Left, FfiDockEdge::Right => Self::Right,
            FfiDockEdge::Top => Self::Top, FfiDockEdge::Bottom => Self::Bottom }
    }
}
impl From<es::placement::DockEdge> for FfiDockEdge {
    fn from(edge: es::placement::DockEdge) -> Self {
        match edge { es::placement::DockEdge::Left => Self::Left, es::placement::DockEdge::Right => Self::Right,
            es::placement::DockEdge::Top => Self::Top, es::placement::DockEdge::Bottom => Self::Bottom }
    }
}

#[uniffi::export]
pub fn edge_snap(x: f64, y: f64, width: f64, height: f64, previous: FfiDockEdge, release: bool) -> Option<FfiDockEdge> {
    es::placement::snap(x, y, width, height, previous.into(), release).map(Into::into)
}
