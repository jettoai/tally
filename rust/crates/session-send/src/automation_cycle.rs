//! Serialize only the short claim, never the user's script. Each account/window
//! keeps one record, so old quota cycles cannot accumulate on disk.
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeMap,
    fs,
    io::{self, Write},
    os::unix::fs::OpenOptionsExt,
    path::Path,
    time::{SystemTime, UNIX_EPOCH},
};

pub(crate) fn claim(home: &Path, fields: &BTreeMap<String, String>) -> io::Result<bool> {
    let value = |key: &str| fields.get(key).map(String::as_str).unwrap_or("");
    let dir = home.join(".tally");
    let key = format!(
        "{}\0{}\0{}",
        value("provider"),
        value("account_id"),
        value("window")
    );
    let path = dir.join(format!(".low-{:x}", Sha256::digest(key.as_bytes())));
    let lock = fs::File::open(&dir)?;
    lock.lock()?;
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let cycle = value("cycle").parse::<u64>().ok().unwrap_or(0);
    if let Ok(record) = fs::read_to_string(&path) {
        if let Some((previous, at)) = record.split_once(' ') {
            let previous = previous.parse::<u64>().unwrap_or(0);
            // A newer quota sample can shift the reset estimate by a minute.
            // When reset time is missing, bound duplicate suppression to one hour.
            let duplicate = if previous == 0 || cycle == 0 {
                now.saturating_sub(at.parse::<u64>().unwrap_or(0)) < 3600
            } else {
                cycle <= previous.saturating_add(120)
            };
            if duplicate {
                return Ok(false);
            }
        }
    }
    let tmp = path.with_extension(format!("{}.tmp", std::process::id()));
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&tmp)?;
    let result = write!(file, "{cycle} {now}").and_then(|_| fs::rename(&tmp, &path));
    if result.is_err() {
        let _ = fs::remove_file(tmp);
    }
    result.map(|_| true)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn concurrent_sessions_share_a_claim_until_the_next_window() {
        let root = std::env::temp_dir().join(format!("tally-low-{}", std::process::id()));
        fs::create_dir_all(root.join(".tally")).unwrap();
        let mut fields = BTreeMap::from([
            ("provider".into(), "claude".into()),
            ("account_id".into(), "a".into()),
            ("window".into(), "weekly".into()),
            ("cycle".into(), "10000".into()),
        ]);
        let successes = std::thread::scope(|s| {
            let handles: Vec<_> = (0..13)
                .map(|_| s.spawn(|| claim(&root, &fields).unwrap()))
                .collect();
            handles
                .into_iter()
                .map(|h| h.join().unwrap() as usize)
                .sum::<usize>()
        });
        assert_eq!(successes, 1);
        fields.insert("cycle".into(), "10060".into());
        assert!(!claim(&root, &fields).unwrap());
        fields.insert("cycle".into(), "20000".into());
        assert!(claim(&root, &fields).unwrap());
        fields.insert("account_id".into(), "b".into());
        assert!(claim(&root, &fields).unwrap());
        fields.insert("window".into(), "5h".into());
        assert!(claim(&root, &fields).unwrap());
        fs::remove_dir_all(&root).unwrap();
    }
}
