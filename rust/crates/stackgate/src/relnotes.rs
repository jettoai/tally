//! Release notes v2 gate helpers: the judgments scripts/release-notes-*.sh and the release scripts used to
//! carry in shell. Subcommands of `tally-stackgate` (it is the release gate crate):
//!
//! ```text
//! notes-base ROOT OUT            highest numeric release tag (v[0-9]*) or release source (refs/tally/source/v*, a snapshot
//!                                release's private commit) reachable from HEAD, its previous ledger written to OUT (empty v2
//!                                ledger when that base predates v2); prints "TAG SHA". A source ref not merged into HEAD and
//!                                newer than the base is an error. When the base has no ledger (the first v2 release) the SHA is
//!                                the parent of the v2 cutover, the one commit in HEAD's history that added release-notes/config.json
//! notes-target ROOT SHA          the candidate may be checked: 40 hex, equal to HEAD, release-notes/ clean
//! notes-ledger ROOT REF [WANT]   version of the newest release in REF's ledger; rc 1 when WANT differs
//! notes-merge SHARED OVERLAY OUT one update window document from the two sparkle-html outputs ("-" = none)
//! notes-appcast XML DMG KIND     the new appcast item for DMG carries its notes inline (KIND rendered|empty)
//! notes-unseen HTML XML VERSION TOLD FRAGMENTS OUT
//!                                HTML (sparkle-html) minus the `<li>` lines already shown: those other versions of the
//!                                appcast XML ("-" = first release) carried inline, and the entry ids listed in TOLD (told
//!                                in other words before v2; title looked up in FRAGMENTS). Prints rendered|empty, counts on stderr
//! ```
//!
//! Exit: 0 ok, 1 the judgment failed, 2 usage or a tool could not run (nothing checked is never green).
use std::collections::HashSet;
use std::fs;
use std::process::Command;

/// Where the private side records a snapshot release's source commit: refs/tally/source/<tag>.
pub const SOURCE_REFS: &str = "refs/tally/source/";
pub const EMPTY_V2: &str = r#"{"schemaVersion":2,"releases":[],"held":[]}"#;
pub const LEDGER: &str = "release-notes/releases.json";
pub const CONFIG: &str = "release-notes/config.json";

fn run(prog: &str, args: &[&str]) -> Result<String, String> {
    let out = Command::new(prog).args(args).output().map_err(|e| format!("cannot run {prog}: {e}"))?;
    if !out.status.success() {
        return Err(format!("{prog} {} failed ({}): {}", args.join(" "), out.status, String::from_utf8_lossy(&out.stderr).trim()));
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

pub(crate) fn git(root: &str, args: &[&str]) -> Result<String, String> {
    let mut full = vec!["-C", root];
    full.extend_from_slice(args);
    run("git", &full)
}

/// Numeric components of a tag, "v0.85.149-1850" -> [0, 85, 149, 1850]. Compared lexicographically.
pub fn tag_key(tag: &str) -> Vec<u64> {
    tag.trim_start_matches('v').split(|c: char| !c.is_ascii_digit()).filter(|p| !p.is_empty()).filter_map(|p| p.parse().ok()).collect()
}

/// The highest published tag. A tag with no digits at all never wins over one that has them.
pub fn highest_tag<'a>(tags: &[&'a str]) -> Option<&'a str> {
    tags.iter().copied().filter(|t| t.starts_with('v') && !tag_key(t).is_empty()).max_by_key(|t| tag_key(t))
}

/// git merge-base --is-ancestor: rc 0 yes, 1 no, anything else is an error (never read as "no").
fn is_ancestor(root: &str, a: &str, b: &str) -> Result<bool, String> {
    let st = Command::new("git").args(["-C", root, "merge-base", "--is-ancestor", a, b]).status().map_err(|e| format!("cannot run git: {e}"))?;
    match st.code() {
        Some(0) => Ok(true),
        Some(1) => Ok(false),
        _ => Err(format!("git merge-base --is-ancestor {a} {b} failed ({st})")),
    }
}

/// First v2 release: the release base `base_sha` has no ledger. Coverage starts at the v2 cutover, the one
/// commit in HEAD's history that added CONFIG; the commits before it could not carry Release-Note-Items.
/// Returns the cutover's parent. Anything that makes the cutover unclear is an error, never a wider exemption.
/// shortcut: runs only until the first v2 release is out (every later base has a ledger); delete then if wanted.
pub fn v2_cutover(root: &str, base_sha: &str) -> Result<String, String> {
    let adds = git(root, &["log", "--full-history", "--diff-filter=A", "--format=%H", "HEAD", "--", CONFIG])?;
    let cut = match adds.lines().collect::<Vec<_>>().as_slice() {
        [one] => one.to_string(),
        [] => return Err(format!("{base_sha} has no {LEDGER} and HEAD's history never added {CONFIG}: no v2 cutover to start coverage from")),
        many => return Err(format!("{CONFIG} was added {} times in HEAD's history: the v2 cutover is ambiguous", many.len())),
    };
    let line = git(root, &["rev-list", "--parents", "-n", "1", &cut])?;
    let parents: Vec<&str> = line.split_whitespace().skip(1).collect();
    let [parent] = parents.as_slice() else {
        return Err(format!("the v2 cutover {cut} must have exactly one parent (it has {})", parents.len()));
    };
    if is_ancestor(root, &cut, base_sha)? {
        return Err(format!("release base {base_sha} comes after the v2 cutover {cut} but has no {LEDGER}: the ledger chain is broken"));
    }
    if !git(root, &["ls-tree", "--name-only", parent, "--", CONFIG, LEDGER])?.trim().is_empty() {
        return Err(format!("the parent of the v2 cutover {cut} already has {CONFIG} or {LEDGER}"));
    }
    let legacy = git(root, &["rev-list", "--count", parent, &format!("^{base_sha}")])?;
    eprintln!("notes-base: first v2 release, coverage starts after {} (parent of the v2 cutover {}); {} commits before it are legacy", &parent[..12], &cut[..12], legacy.trim());
    Ok(parent.to_string())
}

pub fn base(root: &str, out: &str) -> Result<String, String> {
    // only tags in HEAD's history: a higher tag on an unmerged side branch is not an ancestor, coverage would refuse it
    let listing = git(root, &["tag", "--list", "v[0-9]*", "--merged", "HEAD"])?;
    let tags: Vec<&str> = listing.lines().collect();
    // A snapshot release's public tag is not in this history; its source commit is, under refs/tally/source/<tag>.
    let source_names = |merged: bool| {
        let mut a = vec!["for-each-ref", "--format=%(refname:strip=3)"];
        if merged {
            a.extend(["--merged", "HEAD"]);
        }
        a.push(SOURCE_REFS);
        git(root, &a)
    };
    let (merged_sources, all_sources) = (source_names(true)?, source_names(false)?);
    let merged_sources: Vec<&str> = merged_sources.lines().collect();
    let (by_tag, by_source) = (highest_tag(&tags), highest_tag(&merged_sources));
    let (tag, refname) = match (by_tag, by_source) {
        (Some(t), Some(s)) if tag_key(t) > tag_key(s) => (t, format!("refs/tags/{t}")),
        (_, Some(s)) => (s, format!("{SOURCE_REFS}{s}")),
        (Some(t), None) => (t, format!("refs/tags/{t}")),
        (None, None) => return Err("no published tag (v*) reachable from HEAD: cannot tell the base of this release".into()),
    };
    // A release whose source is not in this history is a missed merge: falling back to an older base would announce its entries twice.
    let newer = all_sources.lines().filter(|n| !merged_sources.contains(n) && tag_key(n) > tag_key(tag)).max_by_key(|n| tag_key(n));
    if let Some(n) = newer {
        return Err(format!("the source of {n} ({SOURCE_REFS}{n}) is not merged into HEAD: merge the release preparation commit back first"));
    }
    let sha = git(root, &["rev-parse", "--verify", "--quiet", &format!("{refname}^{{commit}}")])?.trim().to_string();
    let present = !git(root, &["ls-tree", "--name-only", &sha, "--", LEDGER])?.trim().is_empty();
    // a base that predates v2 has no ledger: this is the first v2 release, previous ledger empty, coverage from the cutover
    let (from, prior) = if present { (sha.clone(), git(root, &["show", &format!("{sha}:{LEDGER}")])?) } else { (v2_cutover(root, &sha)?, format!("{EMPTY_V2}\n")) };
    fs::write(out, prior).map_err(|e| format!("cannot write {out}: {e}"))?;
    Ok(format!("{tag} {from}"))
}

pub fn target(root: &str, sha: &str) -> Result<(), String> {
    if sha.len() != 40 || !sha.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)) {
        return Err(format!("RELEASE_NOTES_TARGET must be a full 40 hex sha (got '{sha}')"));
    }
    if git(root, &["rev-parse", "HEAD"])?.trim() != sha {
        return Err("RELEASE_NOTES_TARGET is not the checked-out HEAD".into());
    }
    let dirty = git(root, &["status", "--porcelain=v1", "--untracked-files=all", "--ignored", "--", "release-notes"])?;
    if !dirty.trim().is_empty() {
        return Err(format!("release-notes/ has uncommitted, untracked or ignored files; the check would read the working tree, not {sha}"));
    }
    Ok(())
}

/// Version of the newest release in a ledger document.
pub fn latest_version(ledger: &str) -> Result<String, String> {
    let v: serde_json::Value = serde_json::from_str(ledger).map_err(|e| format!("{LEDGER} is not JSON: {e}"))?;
    v["releases"][0]["version"].as_str().map(str::to_string).ok_or_else(|| format!("{LEDGER} has no release; nothing to check"))
}

pub fn ledger(root: &str, refname: &str, want: Option<&str>) -> Result<String, String> {
    let text = git(root, &["show", &format!("{refname}:{LEDGER}")]).map_err(|e| format!("the candidate tree has no {LEDGER} ({e})"))?;
    let version = latest_version(&text)?;
    match want {
        Some(w) if w != version => Err(format!("{LEDGER} ends at {version}, not {w}")),
        _ => Ok(version),
    }
}

/// The lines between the `<body>` and `</body>` lines. The layout (one line each) is what sparkle-html writes;
/// anything else is an error rather than a guess.
fn body_of(doc: &str) -> Result<Vec<&str>, String> {
    let lines: Vec<&str> = doc.lines().collect();
    let open = lines.iter().position(|l| *l == "<body>").ok_or("no <body> line: sparkle-html's layout changed")?;
    let close = lines.iter().rposition(|l| *l == "</body>").ok_or("no </body> line: sparkle-html's layout changed")?;
    if close <= open {
        return Err("</body> before <body>".into());
    }
    Ok(lines[open + 1..close].to_vec())
}

/// Relabel the first `<h1>` line of a body.
fn relabel(body: &[&str], heading: &str) -> Result<Vec<String>, String> {
    let at = body.iter().position(|l| l.starts_with("<h1>")).ok_or("no <h1> line in a sparkle-html body")?;
    let mut v: Vec<String> = body.iter().map(|l| l.to_string()).collect();
    v[at] = heading.to_string();
    Ok(v)
}

/// One document, shared changes first and the overlay's own after, each under its own heading. A single
/// input is passed through untouched.
pub fn merge_html(shared: Option<&str>, overlay: Option<&str>) -> Result<String, String> {
    let (a, b) = match (shared, overlay) {
        (None, None) => return Err("nothing to merge".into()),
        (Some(x), None) | (None, Some(x)) => return Ok(x.to_string()),
        (Some(a), Some(b)) => (a, b),
    };
    let head: Vec<&str> = a.lines().take_while(|l| *l != "<body>").collect();
    let mut out: Vec<String> = head.iter().map(|l| l.to_string()).collect();
    out.push("<body>".into());
    out.extend(relabel(&body_of(a)?, "<h1>Shared Tally changes</h1>")?);
    out.extend(relabel(&body_of(b)?, "<h1 style=\"margin-top:24px\">Pro changes</h1>")?);
    out.push("</body>".into());
    out.push("</html>".into());
    Ok(out.join("\n") + "\n")
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Kind {
    Rendered,
    Empty,
}

/// What an appcast holds for the new item: how many items match the DMG, its description text, how many
/// releaseNotesLink elements it carries.
pub fn judge_item(items: u32, description: &str, links: u32, kind: Kind) -> Result<(), String> {
    if items != 1 {
        return Err(format!("appcast has {items} items for the dmg (want 1)"));
    }
    if links != 0 {
        return Err("the item still has a releaseNotesLink; notes must be inline".into());
    }
    match kind {
        Kind::Rendered if !description.contains("<li") => Err("the item has no inline notes list in the appcast".into()),
        Kind::Empty if !description.trim().is_empty() => Err("empty release but the appcast carries notes".into()),
        _ => Ok(()),
    }
}

pub fn appcast(xml: &str, dmg: &str, kind: Kind) -> Result<(), String> {
    if dmg.is_empty() || !dmg.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b)) {
        return Err(format!("unsafe dmg name '{dmg}'"));
    }
    let sel = format!("//item[enclosure[substring(@url, string-length(@url) - string-length('{dmg}') + 1) = '{dmg}']]");
    let q = |expr: &str| run("xmllint", &["--xpath", expr, xml]);
    let num = |expr: String| -> Result<u32, String> { q(&expr)?.trim().parse::<f64>().map(|n| n as u32).map_err(|e| format!("xmllint count: {e}")) };
    let items = num(format!("count({sel})"))?;
    let desc = q(&format!("string({sel}/description)"))?;
    let links = num(format!("count({sel}/*[local-name()='releaseNotesLink'])"))?;
    judge_item(items, &desc, links, kind)
}

/// The five characters sparkle-html (ui-kit src/release-notes/sparkle-html.ts `esc`) replaces in a title.
pub fn esc(s: &str) -> String {
    let mut o = String::with_capacity(s.len());
    for c in s.chars() {
        match c {
            '&' => o.push_str("&amp;"),
            '<' => o.push_str("&lt;"),
            '>' => o.push_str("&gt;"),
            '"' => o.push_str("&quot;"),
            '\'' => o.push_str("&#39;"),
            _ => o.push(c),
        }
    }
    o
}

fn is_li(l: &str) -> bool {
    l.starts_with("<li>") && l.ends_with("</li>")
}

/// Drop the `<li>` lines in `seen` from a sparkle-html document; a section left empty goes with its `<h2>`
/// and `<ul>`. Returns (document, items before, items after). The layout is the one sparkle-html writes
/// (`<h1>`, then `<h2>` / `<ul>` / `<li>`... / `</ul>` blocks, one line each); anything else is an error.
pub fn filter_unseen(doc: &str, seen: &HashSet<String>) -> Result<(String, usize, usize), String> {
    let layout = |what: &str| format!("sparkle-html's layout changed ({what})");
    let mut out: Vec<String> = doc.lines().take_while(|l| *l != "<body>").map(str::to_string).collect();
    out.push("<body>".into());
    let mut lines = body_of(doc)?.into_iter();
    match lines.next() {
        Some(h) if h.starts_with("<h1>") => out.push(h.into()),
        _ => return Err(layout("the body does not start with an <h1> line")),
    }
    let (mut total, mut kept) = (0, 0);
    while let Some(h2) = lines.next() {
        if !(h2.starts_with("<h2>") && h2.ends_with("</h2>")) || lines.next() != Some("<ul>") {
            return Err(layout("expected <h2> then <ul>"));
        }
        let mut items = Vec::new();
        loop {
            match lines.next() {
                Some("</ul>") => break,
                Some(l) if is_li(l) => items.push(l),
                _ => return Err(layout("expected <li> or </ul>")),
            }
        }
        if items.is_empty() {
            return Err(layout("a section without items"));
        }
        total += items.len();
        let keep: Vec<&str> = items.into_iter().filter(|l| !seen.contains(*l)).collect();
        kept += keep.len();
        if !keep.is_empty() {
            out.extend([h2.to_string(), "<ul>".to_string()]);
            out.extend(keep.iter().map(|l| l.to_string()));
            out.push("</ul>".into());
        }
    }
    if total == 0 {
        return Err(layout("no list item at all"));
    }
    out.extend(["</body>".to_string(), "</html>".to_string()]);
    Ok((out.join("\n") + "\n", total, kept))
}

/// The `<li>` lines every appcast item of another version carried inline in its description. A feed that
/// cannot be read, or has no item at all, is an error: it is never read as "nothing was seen".
pub fn feed_seen(xml: &str, version: &str) -> Result<HashSet<String>, String> {
    let q = |expr: &str| run("xmllint", &["--xpath", expr, xml]);
    let n = q("count(//item)")?.trim().parse::<f64>().map_err(|e| format!("xmllint count: {e}"))? as usize;
    if n == 0 {
        return Err(format!("{xml} has no <item>: not an appcast with history (pass - for a first release)"));
    }
    let mut seen = HashSet::new();
    for i in 1..=n {
        let v = q(&format!("string((//item)[{i}]/*[local-name()='shortVersionString'])"))?;
        if v.trim().is_empty() {
            return Err(format!("appcast item {i} has no sparkle:shortVersionString"));
        }
        if v.trim() != version {
            seen.extend(q(&format!("string((//item)[{i}]/description)"))?.lines().map(str::trim).filter(|l| is_li(l)).map(str::to_string));
        }
    }
    Ok(seen)
}

/// The `<li>` line of each entry id in the one-off list `told` (one id per line, `#` starts a comment),
/// from the title in the fragment that carries the id. An id no fragment carries is an error.
pub fn told_seen(told: &str, frag_dir: &str) -> Result<HashSet<String>, String> {
    let list = fs::read_to_string(told).map_err(|e| format!("cannot read {told}: {e}"))?;
    let mut titles = std::collections::HashMap::new();
    let entries = fs::read_dir(frag_dir).map_err(|e| format!("cannot read {frag_dir}: {e}"))?;
    for path in entries.filter_map(Result::ok).map(|e| e.path()).filter(|p| p.extension().is_some_and(|x| x == "json")) {
        let text = fs::read_to_string(&path).map_err(|e| format!("cannot read {}: {e}", path.display()))?;
        let v: serde_json::Value = serde_json::from_str(&text).map_err(|e| format!("{} is not JSON: {e}", path.display()))?;
        for it in v["items"].as_array().into_iter().flatten() {
            if let (Some(id), Some(title)) = (it["id"].as_str(), it["title"].as_str()) {
                titles.insert(id.to_string(), title.to_string());
            }
        }
    }
    list.lines()
        .map(str::trim)
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .map(|id| titles.get(id).map(|t| format!("<li>{}</li>", esc(t))).ok_or_else(|| format!("{told}: id '{id}' has no title in {frag_dir}")))
        .collect()
}

/// notes-unseen: `html` minus what was already shown (the one-off `told` list plus the feed `xml`, "-" for a
/// first release), written to `out`. Returns the kind, items before, items after.
pub fn unseen(html: &str, xml: &str, version: &str, told: &str, frag_dir: &str, out: &str) -> Result<(Kind, usize, usize), String> {
    let doc = fs::read_to_string(html).map_err(|e| format!("cannot read {html}: {e}"))?;
    let mut seen = told_seen(told, frag_dir)?;
    if xml != "-" {
        seen.extend(feed_seen(xml, version)?);
    }
    let (text, total, kept) = filter_unseen(&doc, &seen)?;
    fs::write(out, text).map_err(|e| format!("cannot write {out}: {e}"))?;
    Ok((if kept == 0 { Kind::Empty } else { Kind::Rendered }, total, kept))
}

/// Entry for main.rs. Err(msg, rc).
pub fn dispatch(args: &[&str]) -> Result<(), (String, u8)> {
    let fail = |e: String| (e, 1u8);
    match args {
        ["notes-base", root, out] => base(root, out).map(|s| println!("{s}")).map_err(|e| (e, 2)),
        ["notes-target", root, sha] => target(root, sha).map_err(|e| (e, 2)),
        ["notes-ledger", root, r] => ledger(root, r, None).map(|v| println!("{v}")).map_err(|e| (e, 2)),
        ["notes-ledger", root, r, want] => ledger(root, r, Some(want)).map(|v| println!("{v}")).map_err(fail),
        ["notes-merge", a, b, out] => {
            let read = |p: &str| if p == "-" { Ok(None) } else { fs::read_to_string(p).map(Some).map_err(|e| (format!("cannot read {p}: {e}"), 2u8)) };
            let doc = merge_html(read(a)?.as_deref(), read(b)?.as_deref()).map_err(|e| (e, 2))?;
            fs::write(out, doc).map_err(|e| (format!("cannot write {out}: {e}"), 2))
        }
        ["notes-unseen", html, xml, version, told, frags, out] => {
            let (kind, total, kept) = unseen(html, xml, version, told, frags, out).map_err(|e| (e, 2))?;
            eprintln!("notes-unseen: {total} items, {} already shown, {kept} left", total - kept);
            println!("{}", if kind == Kind::Rendered { "rendered" } else { "empty" });
            Ok(())
        }
        ["notes-appcast", xml, dmg, kind] => {
            let kind = match *kind {
                "rendered" => Kind::Rendered,
                "empty" => Kind::Empty,
                other => return Err((format!("KIND must be rendered or empty (got '{other}')"), 2)),
            };
            appcast(xml, dmg, kind).map_err(fail)
        }
        _ => Err(("usage".into(), 2)),
    }
}
