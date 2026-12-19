//! Text helpers for `llvm-objdump` arm64 disassembly: instruction lines, operands, immediates, loop heads.

/// `^\s*([0-9a-f]+):\s+(\S+)\s*(.*)$`: (address, mnemonic, operand text up to the end of the line).
pub fn parse_line(raw: &str) -> Option<(u64, &str, &str)> {
    let s = raw.trim_start();
    let hex_end = s.find(|c: char| !matches!(c, '0'..='9' | 'a'..='f')).unwrap_or(s.len());
    if hex_end == 0 || !s[hex_end..].starts_with(':') {
        return None;
    }
    let addr = u64::from_str_radix(&s[..hex_end], 16).ok()?;
    let rest = &s[hex_end + 1..];
    let body = rest.trim_start();
    if body.len() == rest.len() || body.is_empty() {
        return None; // `\s+` needs at least one blank, `\S+` at least one character
    }
    let mn_end = body.find(char::is_whitespace).unwrap_or(body.len());
    Some((addr, &body[..mn_end], body[mn_end..].trim_start()))
}

/// Operand text without the `<symbol+off>` suffix (and without any `;` comment), trimmed.
pub fn strip_symbol(ops: &str) -> &str {
    ops.split_once('<').map_or(ops, |(head, _)| head).trim_end()
}

/// Operands as the interpreter reads them: no `<symbol+off>` suffix, nothing after a `;`.
pub fn clean_ops(ops: &str) -> &str {
    strip_symbol(ops).split(';').next().unwrap_or("").trim()
}

/// `0x([0-9a-f]+)\s*$`: the trailing hex number, i.e. the LAST operand of a branch.
pub fn trailing_hex(s: &str) -> Option<u64> {
    let t = s.trim_end();
    let start = t.rfind(|c: char| !matches!(c, '0'..='9' | 'a'..='f')).map_or(0, |i| i + 1);
    if start == t.len() || !t[..start].ends_with("0x") {
        return None;
    }
    u64::from_str_radix(&t[start..], 16).ok()
}

fn is_word(c: char) -> bool {
    c.is_alphanumeric() || c == '_'
}

pub fn word_chars(s: &str) -> bool {
    !s.is_empty() && s.chars().all(is_word)
}

/// `-?0x[0-9a-f]+|-?\d+`, whole string.
pub fn parse_num(s: &str) -> Option<i128> {
    let (neg, body) = s.strip_prefix('-').map_or((false, s), |b| (true, b));
    let v = match body.strip_prefix("0x") {
        Some(h) if !h.is_empty() && h.chars().all(|c| matches!(c, '0'..='9' | 'a'..='f')) => {
            i128::from_str_radix(h, 16).ok()?
        }
        _ if !body.is_empty() && body.chars().all(|c| c.is_ascii_digit()) => body.parse().ok()?,
        _ => return None,
    };
    Some(if neg { -v } else { v })
}

/// `lsl\s*#(\d+)` anywhere in `s`.
pub fn find_lsl(s: &str) -> Option<u32> {
    let mut from = 0;
    while let Some(i) = s[from..].find("lsl") {
        let after = s[from + i + 3..].trim_start();
        if let Some(d) = after.strip_prefix('#') {
            let n = d.find(|c: char| !c.is_ascii_digit()).unwrap_or(d.len());
            if n > 0 {
                return d[..n].parse().ok();
            }
        }
        from += i + 3;
    }
    None
}

/// `#(-?0x..|-?\d+)(,\s*lsl\s*#(\d+))?`, whole string; the shift is folded into the value.
pub fn imm(s: &str) -> Option<i128> {
    let body = s.trim().strip_prefix('#')?;
    let (num, shift) = match body.split_once(',') {
        Some((n, rest)) => {
            let d = rest.trim_start().strip_prefix("lsl")?.trim_start().strip_prefix('#')?;
            if d.is_empty() || !d.chars().all(|c| c.is_ascii_digit()) {
                return None;
            }
            (n, Some(d.parse::<u32>().ok()?))
        }
        None => (body, None),
    };
    let v = parse_num(num)?;
    Some(shift.map_or(v, |n| v << n.min(100)))
}

/// Split on commas outside `[...]`.
pub fn split_ops(ops: &str) -> Vec<String> {
    let (mut out, mut depth, mut cur) = (Vec::new(), 0i32, String::new());
    for ch in ops.chars() {
        match ch {
            '[' => depth += 1,
            ']' => depth -= 1,
            _ => {}
        }
        if ch == ',' && depth == 0 {
            out.push(cur.trim().to_string());
            cur.clear();
        } else {
            cur.push(ch);
        }
    }
    if !cur.trim().is_empty() {
        out.push(cur.trim().to_string());
    }
    out
}

/// Targets of backward branches inside the function: the branch's LAST operand, after the `<symbol+off>`
/// suffix is dropped (tbz/tbnz carry a bit number before the target).
pub fn loop_heads<'a>(lines: impl IntoIterator<Item = &'a str>, start: u64) -> std::collections::BTreeSet<u64> {
    let mut heads = std::collections::BTreeSet::new();
    for line in lines {
        let Some((src, mn, ops)) = parse_line(line) else { continue };
        let is_branch = matches!(mn, "b" | "cbz" | "cbnz" | "tbz" | "tbnz")
            || mn.strip_prefix("b.").is_some_and(word_chars);
        if !is_branch {
            continue;
        }
        if let Some(dst) = trailing_hex(strip_symbol(ops)) {
            if (start..src).contains(&dst) {
                heads.insert(dst);
            }
        }
    }
    heads
}
