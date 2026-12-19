//! `--changed [<base>]`: pick the suites a change is directly tied to, by text. A suite's corpus is
//! its script, the files under `tests/<name>/`, and the `tests/` files those name by path. A changed
//! file hits a suite when a corpus token names it (full path, an enclosing directory, a glob, or a
//! bare file name), or when a cargo `-p` names its crate. Suites reached only through `--workspace`,
//! a reverse dependency, or generated bindings are "indirect": listed, never run, never called green.
//!
//! Blind spots, stated rather than hidden: a suite that scans a directory recursively without
//! naming it (tests/dragortap reads all of Tally/) is matched only when a changed file is also named
//! elsewhere in its corpus; dynamic paths built at run time are not followed.

use std::collections::{BTreeSet, HashMap, HashSet};
use std::fs;
use std::path::Path;
use std::process::Command;

use tally_testrun::suite_name;

/// Files whose change can alter how every suite builds or runs: all suites run.
const SHARED: [&str; 4] = ["rust/Cargo.lock", "rust/Cargo.toml", "project.yml", "tests/run-all-tests.sh"];
const SHARED_DIRS: [&str; 2] = ["tests/bin/", "rust/crates/testrun/"];
/// Not product code: with no suite naming them, they relate to nothing.
const IGNORABLE_DIRS: [&str; 4] = ["docs/", ".claude/", ".github/", "overlay/"];
const MAX_CORPUS_FILES: usize = 300;

#[derive(Default)]
pub struct Selection {
    /// Why every suite runs; empty when the selection is narrower than the candidates.
    pub full: Vec<String>,
    /// suite path -> reasons (directly tied)
    pub direct: Vec<(String, Vec<String>)>,
    /// suite path -> reasons (reached only indirectly; not run)
    pub indirect: Vec<(String, Vec<String>)>,
    pub no_link: Vec<String>,
    pub cargo: Option<String>,
}

fn git(root: &Path, args: &[&str]) -> Result<Vec<u8>, String> {
    let out = Command::new("git").arg("-C").arg(root).args(args).output().map_err(|e| format!("git: {e}"))?;
    if out.status.success() {
        Ok(out.stdout)
    } else {
        Err(format!("git {} failed: {}", args.join(" "), String::from_utf8_lossy(&out.stderr).trim()))
    }
}

/// An explicit base is verified as a commit; otherwise the one merge-base with `main`.
pub fn resolve_base(root: &Path, base: Option<&str>) -> Result<String, String> {
    let sha = match base {
        Some(b) => {
            let spec = format!("{b}^{{commit}}");
            String::from_utf8_lossy(&git(root, &["rev-parse", "--verify", "--end-of-options", &spec])?).trim().to_string()
        }
        None => {
            let out = git(root, &["merge-base", "--all", "HEAD", "refs/heads/main"])?;
            let all: Vec<String> = String::from_utf8_lossy(&out).split_whitespace().map(String::from).collect();
            match all.as_slice() {
                [one] => one.clone(),
                _ => return Err(format!("expected exactly one merge-base with main, found {}", all.len())),
            }
        }
    };
    Ok(sha)
}

/// Every path the work tree differs from `base` at, committed or not: both ends of a rename, the
/// old path of a deletion, and untracked files. NUL-separated all the way; nothing writes the index.
pub fn changed_paths(root: &Path, base: &str) -> Result<Vec<String>, String> {
    let mut paths = BTreeSet::new();
    let diff = git(root, &["diff", "--name-status", "-z", "-M", base, "--"])?;
    let mut fields = diff.split(|b| *b == 0).filter(|f| !f.is_empty());
    while let Some(status) = fields.next() {
        let ends = if status[0] == b'R' || status[0] == b'C' { 2 } else { 1 };
        for _ in 0..ends {
            let p = fields.next().ok_or("git diff output ended inside a record")?;
            paths.insert(String::from_utf8_lossy(p).into_owned());
        }
    }
    for p in git(root, &["ls-files", "--others", "--exclude-standard", "-z", "--"])?.split(|b| *b == 0) {
        if !p.is_empty() {
            paths.insert(String::from_utf8_lossy(p).into_owned());
        }
    }
    Ok(paths.into_iter().collect())
}

/// Path-like tokens of a text: split on shell and source punctuation, keep `-p` style flags as is.
fn tokens(text: &str) -> Vec<String> {
    let is_sep = |c: char| c.is_whitespace() || "\"'`()[]{}<>;,=|&$:#".contains(c);
    text.split(is_sep).filter(|t| !t.is_empty()).map(String::from).collect()
}

/// `*` matches within one path component only.
fn glob(pat: &[u8], s: &[u8]) -> bool {
    match pat.split_first() {
        None => s.is_empty(),
        Some((b'*', rest)) => (0..=s.iter().position(|c| *c == b'/').unwrap_or(s.len())).any(|n| glob(rest, &s[n..])),
        Some((c, rest)) => s.first() == Some(c) && glob(rest, &s[1..]),
    }
}

/// One file of a suite's corpus, tokenised once.
struct Doc {
    name: String,
    /// whole tokens and every `/`-aligned suffix of two or more components
    full: HashSet<String>,
    /// tokens with no `/`: bare file names
    bare: HashSet<String>,
    globs: Vec<String>,
    /// cargo packages named after `-p` / `--package`
    packages: HashSet<String>,
    workspace: bool,
}

fn doc(name: &str, text: &str) -> Doc {
    let toks = tokens(text);
    let mut d = Doc { name: name.into(), full: HashSet::new(), bare: HashSet::new(), globs: vec![], packages: HashSet::new(), workspace: false };
    for (i, raw) in toks.iter().enumerate() {
        if raw == "-p" || raw == "--package" {
            d.packages.extend(toks.get(i + 1).cloned());
        }
        d.workspace |= raw == "--workspace";
        let t = raw.trim_start_matches('-').trim_end_matches('/');
        if t.contains('*') {
            d.globs.push(t.to_string());
        }
        if !t.contains('/') {
            d.bare.insert(t.to_string());
            continue;
        }
        d.full.insert(t.to_string());
        for (at, _) in t.match_indices('/') {
            if t[at + 1..].contains('/') {
                d.full.insert(t[at + 1..].to_string());
            }
        }
    }
    d
}

/// How `p` is named by `d`: the path, an enclosing directory of two or more components, a glob, or
/// the bare file name. A token `tests/x/main.swift` never counts as the bare `main.swift`.
fn names(d: &Doc, p: &str) -> Option<String> {
    if d.full.contains(p) {
        return Some(format!("{} names {p}", d.name));
    }
    let comps: Vec<&str> = p.split('/').collect();
    for n in 2..comps.len() {
        let dir = comps[..n].join("/");
        if d.full.contains(&dir) {
            return Some(format!("{} names the directory {dir}", d.name));
        }
    }
    if let Some(g) = d.globs.iter().find(|g| std::iter::once(0).chain(g.match_indices('/').map(|(i, _)| i + 1)).any(|s| glob(g[s..].as_bytes(), p.as_bytes()))) {
        return Some(format!("{} globs {g}", d.name));
    }
    let base = comps.last().copied().unwrap_or(p);
    // `main.swift` is every test target's own entry point; bare, it says nothing about TallyCLI/main.swift.
    (base != "main.swift" && d.bare.contains(base)).then(|| format!("{} names the file {base}", d.name))
}

fn read(root: &Path, rel: &str) -> Option<String> {
    let meta = fs::metadata(root.join(rel)).ok()?;
    if !(meta.is_file() && meta.len() < 1 << 20) {
        return None;
    }
    Some(String::from_utf8_lossy(&fs::read(root.join(rel)).ok()?).into_owned())
}

fn files_under(root: &Path, rel: &str, out: &mut Vec<String>) {
    for e in fs::read_dir(root.join(rel)).into_iter().flatten().flatten() {
        let Ok(name) = e.file_name().into_string() else { continue };
        let child = format!("{rel}/{name}");
        if e.path().is_dir() {
            files_under(root, &child, out);
        } else {
            out.push(child);
        }
    }
}

/// `tests/<name>` for the suite script `run-<name>-tests.sh`.
fn suite_dir(script: &str) -> Option<String> {
    suite_name(script).strip_prefix("run-").and_then(|n| n.strip_suffix("-tests")).map(|n| format!("tests/{n}"))
}

/// The suite script, `tests/<name>/*`, and the `tests/` files they name by path, to a fixed point.
fn corpus(root: &Path, script: &str) -> Vec<Doc> {
    let mut queue = vec![script.to_string()];
    if let Some(d) = suite_dir(script).filter(|d| root.join(d).is_dir()) {
        files_under(root, &d, &mut queue);
    }
    let mut seen: HashSet<String> = queue.iter().cloned().collect();
    let mut docs = Vec::new();
    while let Some(f) = queue.pop() {
        let Some(text) = read(root, &f) else { continue };
        let d = doc(&f, &text);
        for t in &d.full {
            if t.starts_with("tests/") && seen.len() < MAX_CORPUS_FILES && !seen.contains(t) && root.join(t).is_file() {
                seen.insert(t.clone());
                queue.push(t.clone());
            }
        }
        docs.push(d);
    }
    docs
}

struct Crates {
    /// directory name -> package name
    names: HashMap<String, String>,
    /// package -> packages that name it in their manifest
    dependents: HashMap<String, Vec<String>>,
}

fn crates(root: &Path) -> Crates {
    let mut names = HashMap::new();
    let mut manifests = Vec::new();
    for e in fs::read_dir(root.join("rust/crates")).into_iter().flatten().flatten() {
        let dir = e.file_name().to_string_lossy().into_owned();
        let Some(text) = read(root, &format!("rust/crates/{dir}/Cargo.toml")) else { continue };
        let pkg = text.lines().skip_while(|l| l.trim() != "[package]").find_map(|l| {
            let (k, v) = l.split_once('=')?;
            (k.trim() == "name").then(|| v.trim().trim_matches('"').to_string())
        });
        if let Some(pkg) = pkg {
            names.insert(dir, pkg.clone());
            manifests.push((pkg, text));
        }
    }
    let known: HashSet<&String> = names.values().collect();
    let mut dependents: HashMap<String, Vec<String>> = HashMap::new();
    for (pkg, text) in &manifests {
        for t in text.split(|c: char| !(c.is_alphanumeric() || c == '_')).filter(|t| known.contains(&t.to_string()) && *t != pkg) {
            dependents.entry(t.to_string()).or_default().push(pkg.clone());
        }
    }
    Crates { names, dependents }
}

impl Crates {
    /// Every package that depends on `pkg`, directly or not.
    fn closure(&self, pkg: &str) -> BTreeSet<String> {
        let mut out = BTreeSet::new();
        let mut stack = vec![pkg.to_string()];
        while let Some(p) = stack.pop() {
            for d in self.dependents.get(&p).into_iter().flatten() {
                if out.insert(d.clone()) {
                    stack.push(d.clone());
                }
            }
        }
        out
    }
}

pub fn select(root: &Path, suites: &[String], paths: &[String]) -> Selection {
    let docs: Vec<(&String, Vec<Doc>)> = suites.iter().map(|s| (s, corpus(root, s))).collect();
    let cr = crates(root);
    let crate_change = paths.iter().any(|p| p.starts_with("rust/crates/") && !p.starts_with("rust/crates/testrun/"));
    let mut sel = Selection::default();
    let mut direct: HashMap<&String, Vec<String>> = HashMap::new();
    let mut indirect: HashMap<&String, Vec<String>> = HashMap::new();
    let mut touched: BTreeSet<String> = BTreeSet::new();
    for p in paths {
        if SHARED.contains(&p.as_str()) || SHARED_DIRS.iter().any(|d| p.starts_with(d)) {
            sel.full.push(format!("{p} is shared by every suite"));
            continue;
        }
        let generated = p.starts_with("rust/generated/") || p.starts_with("rust/include/");
        if generated && !crate_change {
            sel.full.push(format!("{p} changed with no rust/crates change to explain it"));
        }
        let mut known = generated;
        let crate_pkg = p.strip_prefix("rust/crates/").and_then(|r| r.split('/').next()).map(|d| cr.names.get(d));
        let mut closure = BTreeSet::new();
        match crate_pkg {
            Some(Some(pkg)) => {
                known = true;
                touched.insert(pkg.clone());
                closure = cr.closure(pkg);
                touched.extend(closure.iter().cloned());
            }
            Some(None) => sel.full.push(format!("{p} is in a crate with no readable package name")),
            None => {}
        }
        for &(suite, ref ds) in &docs {
            let owned = **suite == *p || suite_dir(suite).is_some_and(|d| p.starts_with(&format!("{d}/")));
            let hit = if owned { Some(format!("owns {p}")) } else { ds.iter().find_map(|d| names(d, p)) };
            if let Some(why) = hit {
                known = true;
                let tier = if generated { &mut indirect } else { &mut direct };
                tier.entry(suite).or_default().push(why);
            }
            if let Some(Some(pkg)) = crate_pkg {
                let used: Vec<&String> = ds.iter().flat_map(|d| d.packages.iter()).collect();
                if used.iter().any(|u| *u == pkg) {
                    direct.entry(suite).or_default().push(format!("cargo -p {pkg}"));
                } else if let Some(u) = used.iter().find(|u| closure.contains(**u)) {
                    indirect.entry(suite).or_default().push(format!("cargo -p {u} depends on {pkg}"));
                } else if ds.iter().any(|d| d.workspace) {
                    indirect.entry(suite).or_default().push(format!("--workspace covers {pkg}"));
                }
            }
        }
        let ignorable = p.ends_with(".md") || p.starts_with("README") || p == ".gitignore" || p == "LICENSE" || IGNORABLE_DIRS.iter().any(|d| p.starts_with(d));
        if !known && !ignorable {
            sel.full.push(format!("{p} is a product file no suite names"));
        }
    }
    for (s, _) in &docs {
        let uniq = |mut r: Vec<String>| {
            let mut seen = HashSet::new();
            r.retain(|x| seen.insert(x.clone()));
            r
        };
        if let Some(r) = direct.remove(s) {
            sel.direct.push((s.to_string(), uniq(r)));
        } else if let Some(r) = indirect.remove(s) {
            sel.indirect.push((s.to_string(), uniq(r)));
        } else {
            sel.no_link.push(s.to_string());
        }
    }
    if !touched.is_empty() {
        let pkgs: Vec<String> = touched.iter().map(|p| format!("-p {p}")).collect();
        sel.cargo = Some(format!("cargo test --locked --manifest-path rust/Cargo.toml {}", pkgs.join(" ")));
    }
    sel
}

fn brief(why: &[String]) -> String {
    let more = why.len().saturating_sub(2);
    format!("{}{}", why[..why.len().min(2)].join("; "), if more > 0 { format!(" (+{more} more)") } else { String::new() })
}

impl Selection {
    /// The suites to run, in candidate order; everything when a full-select reason stands.
    pub fn to_run(&self, suites: &[String]) -> Vec<String> {
        if !self.full.is_empty() {
            return suites.to_vec();
        }
        let hit: HashSet<&String> = self.direct.iter().map(|(s, _)| s).collect();
        suites.iter().filter(|s| hit.contains(s)).cloned().collect()
    }

    pub fn print(&self, base: &str, changed: usize, total: usize) {
        let n = if self.full.is_empty() { self.direct.len() } else { total };
        println!("changed: {changed} files against {}", &base[..base.len().min(8)]);
        if self.full.is_empty() {
            println!("run {n}/{total}; indirect {} not run; no link found {}", self.indirect.len(), self.no_link.len());
        } else {
            println!("run {n}/{total}; every suite runs");
        }
        for r in &self.full {
            println!("  full run: {r}");
        }
        for (s, why) in &self.direct {
            println!("  direct   {s}: {}", brief(why));
        }
        for (s, why) in &self.indirect {
            println!("  indirect {s} (not run): {}", brief(why));
        }
        if let Some(c) = &self.cargo {
            println!("cargo cover for changed crates and their dependents: {c}");
        }
    }

    /// Printed as the last line whenever not every suite runs, including when none do.
    pub fn not_run_line(&self) -> Option<String> {
        let (i, l) = (self.indirect.len(), self.no_link.len());
        self.full.is_empty().then(|| format!("{} suites did not run (indirect {i}, no link found {l}); only the integrator's full run before commit covers them.", i + l))
    }
}

#[cfg(test)]
#[path = "changed_tests.rs"]
mod tests;
