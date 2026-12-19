//! `check BINARY`: gate every function in TARGETS in the arm64 slice of a built `tally`.
use crate::asm::{loop_heads, parse_line};
use crate::population::TARGETS;
use crate::spflow::{analyze, head_verdict};
use std::collections::BTreeSet;
use std::ops::Bound::{Excluded, Unbounded};
use std::io::{Read, Write};
use std::path::PathBuf;
use std::process::{Command, Stdio};

const NOISE_PREFIXES: [&str; 10] = [
    "partial apply", "closure #", "default argument", "reabstraction", "outlined", "merged", "thunk",
    "protocol witness", "value witness", "generic specialization",
];

/// stdout of a tool that must exit 0, with `input` on its stdin when given. Err names the tool.
fn tool(args: &[&str], input: Option<&str>) -> Result<String, String> {
    let mut child = Command::new(args[0])
        .args(&args[1..])
        .stdin(if input.is_some() { Stdio::piped() } else { Stdio::null() })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("stackgate: cannot start {}: {e}", args[0]))?;
    let (mut out, mut err) = (child.stdout.take().unwrap(), child.stderr.take().unwrap());
    let stdin = child.stdin.take();
    let text = input.unwrap_or("");
    // Write, read stdout and read stderr at once: any one of the pipes filling up must not stall the others.
    let (so, se) = std::thread::scope(|s| {
        if let Some(mut w) = stdin {
            s.spawn(move || drop(w.write_all(text.as_bytes())));
        }
        let e = s.spawn(move || {
            let mut b = Vec::new();
            drop(err.read_to_end(&mut b));
            b
        });
        let mut b = Vec::new();
        drop(out.read_to_end(&mut b));
        (b, e.join().unwrap_or_default())
    });
    let status = child.wait().map_err(|e| format!("stackgate: {} did not finish: {e}", args[0]))?;
    if !status.success() {
        return Err(format!("stackgate: {} failed ({status}): {}", args.join(" "), String::from_utf8_lossy(&se).trim()));
    }
    Ok(String::from_utf8_lossy(&so).into_owned())
}

/// A private scratch directory for the thinned slice; removed when dropped.
struct Scratch(PathBuf);

impl Scratch {
    fn new() -> Result<Scratch, String> {
        use std::os::unix::fs::DirBuilderExt;
        let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.subsec_nanos());
        let dir = std::env::temp_dir().join(format!("stackgate-{}-{nanos}", std::process::id()));
        std::fs::DirBuilder::new().mode(0o700).create(&dir).map_err(|e| format!("stackgate: cannot create {}: {e}", dir.display()))?;
        Ok(Scratch(dir))
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        drop(std::fs::remove_dir_all(&self.0));
    }
}

fn thin_arm64(path: &str, tmp: &Scratch) -> Result<String, String> {
    let archs = tool(&["lipo", "-archs", path], None)?;
    let list: Vec<&str> = archs.split_whitespace().collect();
    if !list.contains(&"arm64") {
        return Err(format!("stackgate: no arm64 slice in {path} (archs: {})", archs.trim()));
    }
    if list.len() == 1 {
        return Ok(path.to_string());
    }
    let out = tmp.0.join("arm64.thin").to_string_lossy().into_owned();
    tool(&["lipo", path, "-thin", "arm64", "-output", &out], None)?;
    Ok(out)
}

/// Every text symbol (`t`/`T`) in `nm`'s output for `binary` as (address, demangled name), sorted.
fn symbols(nm: &str, binary: &str) -> Result<Vec<(u64, String)>, String> {
    let mut syms: Vec<(u64, &str)> = nm
        .lines()
        .filter_map(|l| {
            let mut p = l.splitn(3, ' ');
            let (a, kind, name) = (p.next()?, p.next()?, p.next()?);
            let ok = a.len() == 16 && a.bytes().all(|c| matches!(c, b'0'..=b'9' | b'a'..=b'f')) && matches!(kind, "t" | "T");
            ok.then(|| u64::from_str_radix(a, 16).ok().map(|a| (a, name))).flatten()
        })
        .collect();
    syms.sort();
    if syms.is_empty() {
        return Err(format!("stackgate: nm found no text symbols in {binary}"));
    }
    let names: Vec<&str> = syms.iter().map(|s| s.1).collect();
    let dem = tool(&["swift", "demangle", "--simplified"], Some(&names.join("\n")))?;
    let lines: Vec<&str> = dem.lines().collect();
    if lines.len() != names.len() {
        return Err(format!("stackgate: swift demangle gave {} lines for {} symbols", lines.len(), names.len()));
    }
    Ok(syms.iter().zip(lines).map(|(s, d)| (s.0, d.to_string())).collect())
}

/// `^(?:specialized )?([A-Za-z_][\w.]*(?: #\d+)?(?: \(\) in [\w.]+)?)\(`: the demangled name up to its first `(`.
pub(crate) fn key_of(name: &str) -> Option<&str> {
    let ident = |s: &str| s.find(|c: char| !(c.is_alphanumeric() || c == '_' || c == '.')).unwrap_or(s.len());
    let try_at = |s: &str| -> Option<usize> {
        if !s.starts_with(|c: char| c.is_ascii_alphabetic() || c == '_') {
            return None;
        }
        let mut end = ident(s);
        if let Some(d) = s[end..].strip_prefix(" #") {
            let n = d.find(|c: char| !c.is_ascii_digit()).unwrap_or(d.len());
            if n > 0 {
                end += 2 + n;
            }
        }
        if let Some(r) = s[end..].strip_prefix(" () in ") {
            let n = ident(r);
            if n > 0 {
                end += 7 + n;
            }
        }
        s[end..].starts_with('(').then_some(end)
    };
    let with_prefix = name.strip_prefix("specialized ").and_then(|r| try_at(r).map(|e| &r[..e]));
    with_prefix.or_else(|| try_at(name).map(|e| &name[..e]))
}

pub(crate) fn resolve<'a>(syms: &'a [(u64, String)], key: &str) -> Vec<(u64, &'a str)> {
    syms.iter()
        .filter(|(_, n)| !NOISE_PREFIXES.iter().any(|p| n.starts_with(p)) && key_of(n) == Some(key))
        .map(|(a, n)| (*a, n.as_str()))
        .collect()
}

/// (loops, [(head, why)] of the red heads, slots carried home) for a disassembly of the function at `addr`.
pub fn gate_asm(asm: &str, addr: u64) -> (usize, Vec<(u64, String)>, BTreeSet<u128>) {
    let heads = loop_heads(asm.lines(), addr);
    let (mut red, mut slots) = (Vec::new(), BTreeSet::new());
    for &h in &heads {
        let out = analyze(asm, h);
        let reasons = head_verdict(&out);
        if let Ok(o) = &out {
            slots.extend(o.slots.iter().copied());
        }
        if !reasons.is_empty() {
            let detail: Vec<&str> = out.iter().flat_map(|o| o.from_lines.iter().take(3).map(String::as_str)).collect();
            let e_g = if detail.is_empty() { String::new() } else { format!("  e.g. {}", detail.join(" | ")) };
            red.push((h, reasons.join("; ") + &e_g));
        }
    }
    (heads.len(), red, slots)
}

fn disassemble(thin: &str, addr: u64, end: u64) -> Result<String, String> {
    let (start, stop) = (format!("--start-address={addr:#x}"), format!("--stop-address={end:#x}"));
    let text = tool(&["xcrun", "llvm-objdump", "--no-show-raw-insn", &start, &stop, "-d", thin], None)?;
    // Only a banner (or nothing) is not a disassembly: a gate that read no instruction checked nothing.
    if !text.lines().any(|l| parse_line(l).is_some()) {
        return Err(format!("stackgate: llvm-objdump gave no instruction at {addr:#x}"));
    }
    Ok(text)
}

/// Gate every TARGETS function; Ok(number of red targets), Err when the gate itself could not run.
pub fn check(binary: &str, out: &mut impl Write) -> Result<usize, String> {
    let tmp = Scratch::new()?;
    let thin = thin_arm64(binary, &tmp)?;
    let nm = tool(&["nm", &thin], None)?;
    let syms = symbols(&nm, &thin)?;
    // A function ends where the next symbol of any kind starts.
    let every: BTreeSet<u64> = nm
        .lines()
        .filter(|l| l.len() > 16 && l.as_bytes()[16] == b' ' && l[..16].bytes().all(|c| matches!(c, b'0'..=b'9' | b'a'..=b'f')))
        .filter_map(|l| u64::from_str_radix(&l[..16], 16).ok())
        .collect();
    let mut failed = 0;
    let w = |e: std::io::Error| format!("stackgate: cannot write the report: {e}");
    writeln!(out, "stackgate: {binary}").map_err(w)?;
    for (key, source, _why) in TARGETS {
        let hits = resolve(&syms, key);
        if hits.is_empty() {
            writeln!(out, "RED  {key}: no symbol (renamed, or inlined: mark it @inline(never)) [{source}]").map_err(w)?;
            failed += 1;
        }
        for (addr, _name) in hits {
            let Some(&end) = every.range((Excluded(addr), Unbounded)).next() else {
                writeln!(out, "RED  {key} [{addr:#x}]: no end address").map_err(w)?;
                failed += 1;
                continue;
            };
            let asm = disassemble(&thin, addr, end)?;
            let (loops, red, slots) = gate_asm(&asm, addr);
            if loops == 0 {
                // a resident-loop function with no loop: the loop moved somewhere unchecked
                failed += 1;
                writeln!(out, "RED  {key} [{addr:#x}] has no loop head (did the loop move to another function?)").map_err(w)?;
            } else if !red.is_empty() {
                failed += 1;
                writeln!(out, "RED  {key} [{addr:#x}] loops={loops} red={}", red.len()).map_err(w)?;
                for (h, why) in red.iter().take(6) {
                    writeln!(out, "       head={h:#x} {why}").map_err(w)?;
                }
                if !slots.is_empty() {
                    let at: Vec<String> = slots.iter().take(80).map(|a| format!("{a:#x}")).collect();
                    writeln!(out, "       stack slots reserved and not given back, at: {}", at.join(" ")).map_err(w)?;
                }
            } else {
                writeln!(out, "ok   {key} [{addr:#x}] loops={loops} red=0").map_err(w)?;
            }
        }
    }
    let verdict = if failed > 0 { "RED" } else { "GREEN" };
    writeln!(out, "stackgate: {verdict} ({failed} red of {} targets)", TARGETS.len()).map_err(w)?;
    Ok(failed)
}
