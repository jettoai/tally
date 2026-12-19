//! A2b: a peer that accepts the connection and never reads. Run by tests/run-native-message-tests.sh against
//! the native message test binary (`TALLY_NATIVE_MESSAGE_BIN`); without one it is not run at all (`ignore`),
//! because the binary is Swift and cannot be built from this crate.
use std::io::Read;
use std::os::unix::net::UnixListener;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

#[test]
#[ignore = "needs the native message test binary; run by tests/run-native-message-tests.sh"]
fn a_peer_that_accepts_and_never_reads_leaves_a_partial_frame_and_an_unknown_delivery() {
    let binary = std::env::var("TALLY_NATIVE_MESSAGE_BIN").expect("TALLY_NATIVE_MESSAGE_BIN names the native message test binary");
    // Unix socket paths are capped near 104 bytes; a long $TMPDIR (as on some CI hosts) exceeds that.
    let dir = std::path::Path::new("/tmp").join(format!("tally-a2b-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let (socket, body) = (dir.join("peer.sock"), dir.join("body.txt"));
    // Far more than a socket buffer holds, so the write cannot finish while nobody reads.
    std::fs::write(&body, "x".repeat(65_536)).unwrap();
    let listener = UnixListener::bind(&socket).unwrap();
    let child = Command::new(&binary)
        .args(["claude", "--socket"])
        .arg(&socket)
        .args(["--session", "00000000-0000-0000-0000-0000000000a2"])
        .arg("--file")
        .arg(&body)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    // Accept the connection and hold it without reading, until the sender has given up.
    let (mut conn, _) = listener.accept().unwrap();
    conn.set_read_timeout(Some(Duration::from_millis(500))).unwrap();
    let started = Instant::now();
    let out = child.wait_with_output().unwrap();
    assert!(started.elapsed() < Duration::from_secs(20), "the sender must end by its own deadline, not hang");
    // Only now read what the sender managed to leave in the socket.
    let mut left = Vec::new();
    let mut buf = [0u8; 65_536];
    while let Ok(n) = conn.read(&mut buf) {
        if n == 0 {
            break;
        }
        left.extend_from_slice(&buf[..n]);
    }
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(1), "stderr: {stderr}");
    assert!(stderr.contains("Delivery is unknown"), "stderr: {stderr}");
    assert!(out.stdout.is_empty(), "no metadata line for a write that did not finish");
    assert!(!left.is_empty() && left.len() < 65_536, "a part of the frame, not none and not all: {} bytes", left.len());
    assert_ne!(left.last(), Some(&b'\n'), "the frame's closing newline never went out");
    let _ = std::fs::remove_dir_all(&dir);
}
