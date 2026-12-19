// Compiled only when TALLY_HARNESS_TEST_BINARY is set (see build.rs); the runner enforces the count.
#![cfg(harness_binary)]
mod common;
use common::{p, Fixture};
use sha2::{Digest, Sha256};
use std::fs;
use std::io::{Read, Seek, SeekFrom, Write};
use std::os::unix::fs::symlink;

fn sparse(path: &std::path::Path, len: u64) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::File::create(path).unwrap().set_len(len).unwrap();
}

#[test]
fn large_inventory_and_full_content_drift() {
    let mut f = Fixture::new();
    let path = f.source.join("scripts/large");
    sparse(&path, 65 * 1024 * 1024);
    f.install();
    let value = f.manifest["observations"][p(&path)].as_str().expect("observation for large file").to_string();
    let (mut file, mut hasher, mut buffer) = (fs::File::open(&path).unwrap(), Sha256::new(), vec![0u8; 1 << 20]);
    loop {
        let n = file.read(&mut buffer).unwrap();
        if n == 0 { break; }
        hasher.update(&buffer[..n]);
    }
    let expected: String = hasher.finalize().iter().map(|byte| format!("{byte:02x}")).collect();
    assert!(value.starts_with(&format!("{expected}:mode=")), "{value}");
    assert_eq!(f.harness("status", &[], 0)["state"], "installed");
    let mut out = fs::OpenOptions::new().write(true).open(&path).unwrap();
    out.seek(SeekFrom::End(-1)).unwrap();
    out.write_all(b"x").unwrap();
    drop(out);
    assert!(f.harness("status", &[], 0).json()["changes"].as_array().unwrap().iter().any(|c| c == p(&path)));
}

#[test]
fn oversize_file_fails_and_directory_link_is_not_followed() {
    let mut f = Fixture::new();
    let scripts = f.source.join("scripts");
    let outside = f.root.join("outside");
    sparse(&outside.join("huge"), 268_435_457);
    fs::create_dir_all(&scripts).unwrap();
    symlink(&outside, scripts.join("linked")).unwrap();
    f.install();
    symlink(outside.join("huge"), scripts.join("huge")).unwrap();
    f.harness("status", &[], 2);
}
