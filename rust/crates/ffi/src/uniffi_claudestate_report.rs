//! The status line's `.transcript` report read against the transcript file a window's watcher is bound to.

/// The `.transcript` report is `<conversation id>\n<child pid>\n<child start>\n[<path>]` (TallyCLI/TranscriptIdentity.swift).
pub(crate) fn report_pairs(report: &str, conversation: &str, child_pid: u32, start: &str, file: &str) -> bool {
    let (c, pid, s, path) = report_fields(report);
    c == Some(conversation) && pid == Some(child_pid) && s == Some(start) && is_file_of(conversation, file) && same_file(path, file)
}

/// The report's four lines: conversation id, child pid, child start, file path (empty when absent).
pub(crate) fn report_fields(report: &str) -> (Option<&str>, Option<u32>, Option<&str>, &str) {
    let mut l = report.lines().map(str::trim);
    let conversation = l.next();
    let pid = l.next().and_then(|p| p.parse::<u32>().ok());
    (conversation, pid, l.next(), l.next().unwrap_or(""))
}

/// True when this child's own report names a conversation other than the one the watcher is bound to: the
/// bound file is then somebody else's, and nothing read from it may decide this window's state. A report
/// that is missing, malformed or about another child (or another start) says nothing about the binding.
pub(crate) fn report_contradicts_binding(report: Option<&str>, bound: Option<&str>, child_pid: u32, start: Option<&str>) -> bool {
    let Some((Some(conversation), Some(pid), Some(s), _)) = report.map(report_fields) else { return false };
    pid == child_pid && start == Some(s) && bound != Some(conversation)
}

/// A conversation's own transcript is named `<conversation id>.jsonl`.
pub(crate) fn is_file_of(conversation: &str, file: &str) -> bool {
    std::path::Path::new(file).file_stem().and_then(|s| s.to_str()) == Some(conversation)
}

/// The report's fourth line (the file the status line drew from) against the file being read. A report
/// without it pairs; two spellings of one file (a symlinked directory) must resolve to the same file, and a
/// path that cannot be resolved is not the file being read.
pub(crate) fn same_file(reported: &str, file: &str) -> bool {
    reported.is_empty()
        || reported == file
        || matches!((std::fs::canonicalize(reported), std::fs::canonicalize(file)), (Ok(a), Ok(b)) if a == b)
}
