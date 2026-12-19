//! Reads the lifecycle reports Codex prints on its own terminal output (OSC 7501), byte by byte.
//!
//! Codex 0.174 writes `ESC ] 7501 ; state=<s> : app=codex [: kind=<k>] [: id=<id>] ESC \` for a state
//! change and `ESC ] 7501 ; state=clear [: id=<id>] ESC \` to withdraw one (see
//! codex-rs/tui/src/terminal_program_status.rs, rust-v0.174.0). This reads only that: no screen
//! text, no guessing. A report is recognised only at a real control-sequence boundary, so the same
//! characters inside another string (a DCS, an APC, another OSC) or as plain text are not one.
//!
//! The parser sees the child's output only. It never writes anything.

/// Longest OSC body kept. A longer one is dropped whole (Codex's longest report is ~70 bytes).
const MAX_BODY: usize = 256;

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum Kind {
    Permission,
    Question,
    Auth,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum Status {
    Idle,
    Working,
    Blocked(Kind),
    Done,
    Error,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Report {
    /// `id` is the dialog record that owns the report; `None` is the root (chat) record.
    Set { status: Status, id: Option<String> },
    /// Withdraws the record `id` names, or the root record when `None`.
    Clear { id: Option<String> },
}

#[derive(Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
enum Mode {
    Ground,
    Esc,
    /// Inside an OSC body.
    Osc,
    /// ESC seen inside an OSC body: `\` ends it, anything else abandons it.
    OscEsc,
    /// Inside a string this parser does not read (DCS, APC, PM, SOS) up to its ST.
    Foreign,
    ForeignEsc,
    /// Inside an OSC body that outgrew `MAX_BODY`, up to its end.
    Overflow,
    OverflowEsc,
}

#[derive(serde::Serialize, serde::Deserialize)]
pub struct OscParser {
    mode: Mode,
    body: Vec<u8>,
}

impl Default for OscParser {
    fn default() -> Self {
        Self { mode: Mode::Ground, body: Vec::new() }
    }
}

impl OscParser {
    /// Whether the last byte fed ended any control sequence: nothing is half read.
    pub fn at_boundary(&self) -> bool {
        self.mode == Mode::Ground
    }

    pub fn feed(&mut self, bytes: &[u8]) -> Vec<Report> {
        let mut out = vec![];
        for &b in bytes {
            self.step(b, &mut out);
        }
        out
    }

    fn step(&mut self, b: u8, out: &mut Vec<Report>) {
        match self.mode {
            Mode::Ground => {
                if b == 0x1b {
                    self.mode = Mode::Esc;
                }
            }
            Mode::Esc => {
                self.mode = match b {
                    b']' => self.start_osc(),
                    b'P' | b'_' | b'^' | b'X' => Mode::Foreign,
                    0x1b => Mode::Esc,
                    _ => Mode::Ground,
                };
            }
            Mode::Osc => match b {
                0x07 => self.finish(out),
                0x1b => self.mode = Mode::OscEsc,
                0x18 | 0x1a => self.mode = Mode::Ground,
                _ if self.body.len() >= MAX_BODY => self.mode = Mode::Overflow,
                _ => self.body.push(b),
            },
            Mode::OscEsc => {
                if b == b'\\' {
                    self.finish(out);
                } else {
                    // `ESC ]` inside an OSC body is a fresh introducer (a terminal restarts the string).
                    self.mode = if b == b']' { self.start_osc() } else { Mode::Ground };
                }
            }
            Mode::Foreign => match b {
                0x1b => self.mode = Mode::ForeignEsc,
                0x18 | 0x1a => self.mode = Mode::Ground,
                _ => {}
            },
            Mode::ForeignEsc => self.mode = if b == b'\\' { Mode::Ground } else { Mode::Foreign },
            Mode::Overflow => match b {
                0x07 | 0x18 | 0x1a => self.mode = Mode::Ground,
                0x1b => self.mode = Mode::OverflowEsc,
                _ => {}
            },
            Mode::OverflowEsc => self.mode = if b == b'\\' { Mode::Ground } else { Mode::Overflow },
        }
    }

    fn start_osc(&mut self) -> Mode {
        self.body.clear();
        Mode::Osc
    }

    fn finish(&mut self, out: &mut Vec<Report>) {
        self.mode = Mode::Ground;
        if let Some(report) = parse_body(&self.body) {
            out.push(report);
        }
    }
}

/// `7501;state=...:app=codex:...`. Anything else, or a report missing a field it needs, is not one.
fn parse_body(body: &[u8]) -> Option<Report> {
    let text = std::str::from_utf8(body).ok()?;
    let rest = text.strip_prefix("7501;")?;
    let (mut state, mut app, mut kind, mut id) = (None, None, None, None);
    for field in rest.split(':') {
        let (key, value) = field.split_once('=')?;
        match key {
            "state" => state = Some(value),
            "app" => app = Some(value),
            "kind" => kind = Some(value),
            "id" => id = Some(value.to_string()),
            _ => {}
        }
    }
    let state = state?;
    if state == "clear" {
        return Some(Report::Clear { id });
    }
    if app != Some("codex") {
        return None;
    }
    let status = match (state, kind) {
        ("idle", _) => Status::Idle,
        ("working", _) => Status::Working,
        ("done", _) => Status::Done,
        ("error", _) => Status::Error,
        ("blocked", Some("permission")) => Status::Blocked(Kind::Permission),
        ("blocked", Some("question")) => Status::Blocked(Kind::Question),
        ("blocked", Some("auth")) => Status::Blocked(Kind::Auth),
        _ => return None,
    };
    Some(Report::Set { status, id })
}
