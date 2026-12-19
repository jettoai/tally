//! Abstract-interpret sp over one function's arm64 disassembly (llvm-objdump text), from one start address.
//!
//! A value is (base, const offset, dynamic allocations): base is the entry sp (S0), the entry x19 or x29,
//! a plain constant (C) or "unknown" (the sp was set from something that cannot be followed); the dynamic
//! list holds the address of each `sub`-from-sp by a run-time size that nothing has given back yet. The
//! walk starts with sp = S0+0 and x19/x29 symbolic, follows both sides of every branch in FIFO order, and
//! reports the sp on every arrival back at the start (back edges), joins where two paths disagree on sp,
//! reachable indirect branches and sp values it could not follow.
use crate::asm::*;
use std::collections::{BTreeSet, HashMap, HashSet, VecDeque};

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Debug)]
enum Base {
    S0,
    X19,
    X29,
    C,
    Unknown,
}

#[derive(Clone, PartialEq, Eq, PartialOrd, Ord, Debug)]
enum Dyn {
    Addr(i128),
    And(u64),
}

#[derive(Clone, PartialEq, Eq, PartialOrd, Ord, Debug)]
struct Val {
    base: Base,
    off: i128,
    dyns: Vec<Dyn>,
}

impl Val {
    fn new(base: Base, off: i128, dyns: Vec<Dyn>) -> Val {
        Val { base, off, dyns }
    }
    fn entry_sp() -> Val {
        Val::new(Base::S0, 0, vec![])
    }
    /// The same text the Python original printed, e.g. `('S0', -16, (4294967304,))`; the report lines and the
    /// slot extraction are built on it.
    fn repr(&self) -> String {
        let base = match self.base {
            Base::S0 => "S0",
            Base::X19 => "X19",
            Base::X29 => "X29",
            Base::C => "C",
            Base::Unknown => "?",
        };
        let items: Vec<String> = self
            .dyns
            .iter()
            .map(|d| match d {
                Dyn::Addr(n) => n.to_string(),
                Dyn::And(a) => format!("('and', {a})"),
            })
            .collect();
        let tuple = match items.len() {
            0 => "()".to_string(),
            1 => format!("({},)", items[0]),
            _ => format!("({})", items.join(", ")),
        };
        format!("('{base}', {}, {tuple})", self.off)
    }
}

#[derive(Clone, PartialEq)]
struct State {
    sp: Val,
    regs: HashMap<u32, Val>,
    mem: HashMap<(u8, i128), Val>,
}

#[derive(Default)]
struct Flags {
    indirect: bool,
    sp_unknown: bool,
}

struct Prog<'a> {
    lines: HashMap<u64, (&'a str, &'a str)>,
    nxt: HashMap<u64, u64>,
    lo: u64,
    hi: u64,
}

/// What the walk from one head found.
#[derive(Debug, Default)]
pub struct Outcome {
    pub backedges: usize,
    pub unbalanced: usize,
    pub conflicts: usize,
    pub indirect: usize,
    pub unknown: usize,
    /// One line per distinct (address, sp) back edge, in the original's order: `from 0x.. sp= (...)`.
    pub from_lines: Vec<String>,
    /// Decimal numbers of 10+ digits in the unbalanced back-edge sp values: the stack slots carried home.
    pub slots: BTreeSet<u128>,
}

const BALANCED: &str = "('S0', 0, ())";
const STORES: [&str; 13] =
    ["str", "stp", "strb", "strh", "stur", "sturb", "sturh", "stlr", "stlrb", "stxr", "stlxr", "stnp", "st1"];
const NOWRITE: [&str; 13] =
    ["cmp", "cmn", "tst", "fcmp", "ccmp", "ccmn", "prfm", "nop", "brk", "hint", "dmb", "isb", "dsb"];

/// Register number (`w5` and `x5` are both 5; `fp` 29, `lr` 30); `SP` for sp/wsp; None for anything else
/// (xzr, vector registers, operands that are not registers).
const SP: u32 = u32::MAX;

fn regname(r: &str) -> Option<u32> {
    match r.trim() {
        "sp" | "wsp" => Some(SP),
        "fp" => Some(29),
        "lr" => Some(30),
        r => {
            let digits = r.strip_prefix(['x', 'w'])?;
            if digits.is_empty() || !digits.chars().all(|c| c.is_ascii_digit()) {
                return None;
            }
            digits.parse().ok().filter(|&n| n != SP)
        }
    }
}

fn getv(regs: &HashMap<u32, Val>, sp: &Val, r: &str) -> Option<Val> {
    match regname(r)? {
        SP => Some(sp.clone()),
        n => regs.get(&n).cloned(),
    }
}

fn setr(regs: &mut HashMap<u32, Val>, r: &str, v: Option<Val>) {
    match regname(r) {
        None | Some(SP) => {}
        Some(n) => match v {
            Some(v) => drop(regs.insert(n, v)),
            None => drop(regs.remove(&n)),
        },
    }
}

/// `[x19]`, `[x19, #8]`, `[x29, #-16]!`: only x19/x29-based slots are tracked.
fn memkey(op: &str) -> Option<(u8, i128)> {
    let op = op.trim();
    let inner = op.strip_suffix('!').unwrap_or(op).strip_prefix('[')?.strip_suffix(']')?;
    let (base, off) = match inner.split_once(',') {
        Some((b, o)) => (b, parse_num(o.trim_start().strip_prefix('#')?)?),
        None => (inner, 0),
    };
    if !word_chars(base) {
        return None;
    }
    match regname(base)? {
        r @ (19 | 29) => Some((r as u8, off)),
        _ => None,
    }
}

/// First `#(-?0x..|-?\d+)` in `s`.
fn first_imm(s: &str) -> Option<i128> {
    s.match_indices('#').find_map(|(i, _)| {
        let t = &s[i + 1..];
        let end = t.find(|c: char| !(c.is_ascii_alphanumeric() || c == '-')).unwrap_or(t.len());
        let mut cut = end;
        while cut > 0 {
            if let Some(v) = parse_num(&t[..cut]) {
                return Some(v);
            }
            cut -= 1;
        }
        None
    })
}

fn arith(v: Option<Val>, sign: i128, regs: &HashMap<u32, Val>, sp: &Val, src: &str, at: u64) -> Option<Val> {
    let v = v.filter(|v| v.base != Base::C)?;
    if let Some(iv) = imm(src) {
        return Some(Val::new(v.base, v.off + sign * iv, v.dyns));
    }
    if let Some(sv) = getv(regs, sp, src.split(',').next().unwrap_or("")).filter(|s| s.base == Base::C) {
        let k = sv.off << find_lsl(src).unwrap_or(0).min(100);
        return Some(Val::new(v.base, v.off + sign * k, v.dyns));
    }
    let mut dyns = v.dyns;
    dyns.push(Dyn::Addr(if sign < 0 { at as i128 } else { -(at as i128) }));
    Some(Val::new(v.base, v.off, dyns))
}

fn step(a: u64, st: &State, prog: &Prog) -> Result<(State, Vec<Option<u64>>, Flags), String> {
    let (mn, raw_ops) = prog.lines[&a];
    let ops = clean_ops(raw_ops);
    let (mut regs, mut mem, sp) = (st.regs.clone(), st.mem.clone(), st.sp.clone());
    let o = split_ops(ops);
    let mut fl = Flags::default();
    let mut succ = vec![prog.nxt.get(&a).copied()];
    let is_branch = mn == "b" || mn.starts_with("b.") || matches!(mn, "cbz" | "cbnz" | "tbz" | "tbnz");
    let target = if is_branch { trailing_hex(ops) } else { None };
    let in_fn = |t: u64| (prog.lo..=prog.hi).contains(&t);
    if mn == "b" {
        let t = target.ok_or_else(|| format!("branch without a target at {a:#x}"))?;
        succ = if in_fn(t) { vec![Some(t)] } else { vec![] };
    } else if let Some(t) = target {
        if in_fn(t) {
            succ.push(Some(t));
        }
    } else if matches!(mn, "ret" | "retab" | "brk" | "udf") {
        succ = vec![];
    } else if matches!(mn, "br" | "braa" | "brab") {
        succ = vec![];
        fl.indirect = true;
    }
    if matches!(mn, "bl" | "blr" | "blraa" | "blraaz") {
        for i in 0..19 {
            regs.remove(&i);
        }
        regs.remove(&30);
        return Ok((State { sp, regs, mem }, succ, fl));
    }
    let mut newsp = sp.clone();
    if STORES.contains(&mn) {
        if matches!(mn, "str" | "stur") && o.len() >= 2 {
            if let Some(k) = memkey(&o[1]) {
                match getv(&regs, &sp, &o[0]) {
                    Some(v) => drop(mem.insert(k, v)),
                    None => drop(mem.remove(&k)),
                }
            }
        } else if mn == "stp" && o.len() >= 3 {
            if let Some(k) = memkey(&o[2]) {
                for (i, r) in o[..2].iter().enumerate() {
                    let kk = (k.0, k.1 + 8 * i as i128);
                    match getv(&regs, &sp, r) {
                        Some(v) => drop(mem.insert(kk, v)),
                        None => drop(mem.remove(&kk)),
                    }
                }
            }
        }
        // pre/post-index writeback on sp
        if let Some(last) = o.last().filter(|l| l.starts_with("[sp") && l.ends_with('!')) {
            if let Some(iv) = first_imm(last) {
                newsp = Val::new(sp.base, sp.off + iv, sp.dyns.clone());
            }
        }
        return Ok((State { sp: newsp, regs, mem }, succ, fl));
    }
    if NOWRITE.contains(&mn) || is_branch || matches!(mn, "ret" | "br") || o.is_empty() {
        return Ok((State { sp, regs, mem }, succ, fl));
    }
    let dst = o[0].as_str();
    let rest = o[1..].join(", ");
    let mut val: Option<Val> = None;
    match mn {
        "mov" if o.len() == 2 => {
            val = imm(&o[1]).map(|iv| Val::new(Base::C, iv, vec![])).or_else(|| getv(&regs, &sp, &o[1]));
        }
        "movz" if o.len() >= 2 => val = imm(&rest).map(|iv| Val::new(Base::C, iv, vec![])),
        "movk" => {
            if let (Some(cur), Some(iv)) = (getv(&regs, &sp, dst).filter(|c| c.base == Base::C), imm(&rest)) {
                let s = find_lsl(ops).unwrap_or(0).min(100);
                val = Some(Val::new(Base::C, (cur.off & !(0xffff_i128 << s)) | iv, vec![]));
            }
        }
        "add" | "sub" if o.len() >= 3 => {
            let sign = if mn == "add" { 1 } else { -1 };
            let v = getv(&regs, &sp, &o[1]);
            val = match v {
                Some(v) if v.base == Base::C => imm(&o[2..].join(", ")).map(|iv| Val::new(Base::C, v.off + sign * iv, vec![])),
                v => arith(v, sign, &regs, &sp, &o[2..].join(", "), a),
            };
        }
        "ldr" | "ldur" if o.len() >= 2 => val = memkey(&o[1]).and_then(|k| mem.get(&k).cloned()),
        "ldp" if o.len() >= 3 => {
            let k = memkey(&o[2]);
            for (i, r) in o[..2].iter().enumerate() {
                let v = k.and_then(|k| mem.get(&(k.0, k.1 + 8 * i as i128)).cloned());
                setr(&mut regs, r, v);
            }
            // post-index on sp: ldp x, y, [sp], #n
            let post = ops.find("[sp],").and_then(|i| first_imm(&ops[i + 5..]).filter(|_| ops[i + 5..].trim_start().starts_with('#')));
            if let Some(n) = post {
                newsp = Val::new(sp.base, sp.off + n, sp.dyns.clone());
            }
            return Ok((State { sp: newsp, regs, mem }, succ, fl));
        }
        "and" => {
            let v = getv(&regs, &sp, o.get(1).ok_or_else(|| format!("`and` without operands at {a:#x}"))?);
            if let Some(v) = v.filter(|v| v.base != Base::C) {
                let mut dyns = v.dyns;
                dyns.push(Dyn::And(a));
                val = Some(Val::new(v.base, v.off, dyns));
            }
        }
        _ => {}
    }
    if regname(dst) == Some(SP) {
        newsp = match val {
            Some(v) => v,
            None => {
                fl.sp_unknown = true;
                Val::new(Base::Unknown, a as i128, vec![])
            }
        };
        return Ok((State { sp: newsp, regs, mem }, succ, fl));
    }
    setr(&mut regs, dst, val);
    Ok((State { sp, regs, mem }, succ, fl))
}

/// `\b\d{10,}\b` over `s`.
fn long_numbers(s: &str) -> Vec<u128> {
    let b = s.as_bytes();
    let word = |i: usize| b[i].is_ascii_alphanumeric() || b[i] == b'_';
    let (mut out, mut i) = (vec![], 0);
    while i < b.len() {
        if !b[i].is_ascii_digit() {
            i += 1;
            continue;
        }
        let start = i;
        while i < b.len() && b[i].is_ascii_digit() {
            i += 1;
        }
        let boundary = (start == 0 || !word(start - 1)) && (i == b.len() || !word(i));
        if i - start >= 10 && boundary {
            out.extend(s[start..i].parse::<u128>());
        }
    }
    out
}

/// Walk from `start`. Err when the text has no instruction line or the walk meets a shape it cannot
/// interpret: the caller reds that head ("spflow produced no RESULT line" in the original).
pub fn analyze(text: &str, start: u64) -> Result<Outcome, String> {
    let (mut lines, mut order) = (HashMap::new(), Vec::new());
    for raw in text.lines() {
        if let Some((a, mn, ops)) = parse_line(raw) {
            lines.insert(a, (mn, ops));
            order.push(a);
        }
    }
    let (Some(&lo), Some(&hi)) = (order.first(), order.last()) else {
        return Err("no instruction lines in the disassembly".into());
    };
    let nxt = order.windows(2).map(|w| (w[0], w[1])).collect();
    let prog = Prog { lines, nxt, lo, hi };
    let init = State {
        sp: Val::entry_sp(),
        regs: HashMap::from([(19, Val::new(Base::X19, 0, vec![])), (29, Val::new(Base::X29, 0, vec![]))]),
        mem: HashMap::new(),
    };
    let mut state = HashMap::from([(start, init)]);
    let mut work = VecDeque::from([start]);
    let (mut conflicts, mut backedges) = (HashSet::new(), Vec::new());
    let (mut indirect, mut unknown) = (0, 0);
    while let Some(a) = work.pop_front() {
        if !prog.lines.contains_key(&a) {
            continue;
        }
        let (ns, succ, fl) = step(a, &state[&a], &prog)?;
        indirect += usize::from(fl.indirect);
        unknown += usize::from(fl.sp_unknown);
        for s in succ.into_iter().flatten() {
            if s == start {
                backedges.push((a, ns.sp.clone()));
                continue;
            }
            let Some(old) = state.get(&s) else {
                state.insert(s, ns.clone());
                work.push_back(s);
                continue;
            };
            if old.sp != ns.sp {
                conflicts.insert(s);
                continue;
            }
            let mut merged = old.clone();
            merged.regs.retain(|k, v| ns.regs.get(k) == Some(v));
            merged.mem.retain(|k, v| ns.mem.get(k) == Some(v));
            if merged != *old {
                state.insert(s, merged);
                work.push_back(s);
            }
        }
    }
    let distinct: BTreeSet<(String, String)> = backedges.iter().map(|(a, sp)| (format!("{a:#x}"), sp.repr())).collect();
    let from_lines: Vec<String> = distinct.iter().map(|(a, sp)| format!("from {a} sp= {sp}")).collect();
    let slots = from_lines.iter().filter(|l| !l.contains(BALANCED)).flat_map(|l| long_numbers(l)).collect();
    Ok(Outcome {
        backedges: backedges.len(),
        unbalanced: distinct.iter().filter(|(_, sp)| sp != BALANCED).count(),
        conflicts: conflicts.len(),
        indirect,
        unknown,
        from_lines,
        slots,
    })
}

/// Why a loop head is red; empty = balanced on every path.
pub fn head_verdict(r: &Result<Outcome, String>) -> Vec<String> {
    let Ok(o) = r else { return vec!["spflow produced no RESULT line".into()] };
    [
        (o.unbalanced, "back edge(s) return with sp moved"),
        (o.conflicts, "join(s) with different sp"),
        (o.indirect, "indirect branch(es)"),
        (o.unknown, "sp value(s) not followed"),
    ]
    .iter()
    .filter(|(n, _)| *n > 0)
    .map(|(n, why)| format!("{n} {why}"))
    .collect()
}
