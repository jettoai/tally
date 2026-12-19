//! Serialize Codex startup against the updater, including plain execs without a supervisor.
use std::fs::{self, File, OpenOptions};
use std::io;
use std::os::fd::AsRawFd;
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::time::{Duration, Instant};
use tally_agent_census::proc::{Probe, SysProbe};

/// Match the updater's Foundation home on macOS. A shell-local HOME override
/// must not put a shim and the menu bar app on different locks.
pub(crate) fn shim_home() -> Option<std::path::PathBuf> {
    use std::os::unix::ffi::OsStrExt;
    if let Some(home) = std::env::var_os("CFFIXED_USER_HOME").filter(|p| Path::new(p).is_absolute())
    {
        return Some(home.into());
    }
    let mut storage = vec![0; 16384];
    let mut result = std::ptr::null_mut();
    let mut entry = std::mem::MaybeUninit::uninit();
    // SAFETY: getpwuid_r fills the record and its strings in caller-owned storage.
    // Copy the path before dropping that storage.
    unsafe {
        if libc::getpwuid_r(
            libc::getuid(),
            entry.as_mut_ptr(),
            storage.as_mut_ptr(),
            storage.len(),
            &mut result,
        ) != 0
            || result.is_null()
            || (*result).pw_dir.is_null()
        {
            return None;
        }
        let bytes = std::ffi::CStr::from_ptr((*result).pw_dir).to_bytes();
        Some(std::ffi::OsStr::from_bytes(bytes).into())
    }
}

/// Register under the shared lock before the caller can spawn or exec anything.
/// This covers failed supervisor publication and intermediate images such as env and Node.
/// An in-place relaunch has the same PID and start time, so repeated registration is safe.
pub fn register_launch(directory: &Path, pid: u32) -> io::Result<()> {
    let _lock = acquire(directory, Duration::from_secs(15))?;
    let row = SysProbe
        .process(pid)
        .ok_or_else(|| io::Error::other("missing process identity"))?;
    let dir = directory.join("codex-launches");
    fs::create_dir_all(&dir)?;
    let stamp = dir.join(format!("{pid}-{}", row.start_us));
    match File::create_new(&stamp) {
        Ok(_) => Ok(()),
        Err(e) if e.kind() == io::ErrorKind::AlreadyExists && stamp.is_file() => Ok(()),
        Err(e) => Err(e),
    }
}

// Only the exclusive updater sweeps records, so a launch cannot race the sweep.
fn live_launch(directory: &Path) -> io::Result<bool> {
    let entries = match fs::read_dir(directory.join("codex-launches")) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(false),
        entries => entries?,
    };
    let mut live = false;
    for entry in entries {
        let entry = entry?;
        let name = entry.file_name();
        let Some((pid, start)) = name.to_str().and_then(|n| n.split_once('-')) else {
            continue;
        };
        let (Ok(pid), Ok(start)) = (pid.parse::<u32>(), start.parse::<i64>()) else {
            continue;
        };
        match SysProbe.process(pid) {
            Some(row) if row.start_us == start => live = true,
            None if unsafe { libc::kill(pid as i32, 0) } == 0
                || io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH) =>
            {
                live = true
            }
            _ => {
                fs::remove_file(entry.path())?;
            }
        }
    }
    Ok(live)
}

fn acquire(directory: &Path, timeout: Duration) -> io::Result<File> {
    let deadline = Instant::now() + timeout;
    fs::create_dir_all(directory)?;
    let file = OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .mode(0o600)
        .custom_flags(libc::O_CLOEXEC | libc::O_NOFOLLOW)
        .open(directory.join("codex-update.lock"))?;
    loop {
        // SAFETY: file owns the descriptor throughout this call.
        if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_SH | libc::LOCK_NB) } == 0 {
            return Ok(file);
        }
        let err = io::Error::last_os_error();
        if !matches!(
            err.kind(),
            io::ErrorKind::Interrupted | io::ErrorKind::WouldBlock
        ) {
            return Err(err);
        }
        if Instant::now() >= deadline {
            return Err(io::ErrorKind::TimedOut.into());
        }
        std::thread::sleep(Duration::from_millis(40));
    }
}

/// The updater holds the exclusive lock. Also check the image for launches outside Tally.
pub fn in_use(executable: &Path, directory: &Path) -> bool {
    live_launch(directory).unwrap_or(true) || image_in_use(executable)
}

fn image_in_use(executable: &Path) -> bool {
    let Ok(target) = executable.canonicalize() else {
        return true;
    };
    let probe = SysProbe;
    let rows = probe.processes();
    let same = |path: &str| {
        let path = Path::new(path);
        path == target
            || path == executable
            || (path.is_absolute() && path.canonicalize().is_ok_and(|p| p == target))
    };
    rows.is_empty()
        || rows.iter().any(|row| {
            let Some(exe) = row.exe.as_deref() else {
                // A previous upgrade may have unlinked another installation. The saved
                // launch path survives that replacement, just as in identify_for_census.
                return row.comm == "codex"
                    && probe
                        .exec_head(row.pid)
                        .is_none_or(|(saved, _)| !Path::new(&saved).is_absolute() || same(&saved));
            };
            if exe == target.as_os_str()
                || exe == executable.as_os_str()
                || (Path::new(exe).file_name() == target.file_name() && same(exe))
            {
                return true;
            }
            // The npm launcher and shell wrappers can remain alive as interpreters.
            matches!(
                Path::new(exe).file_name().and_then(|s| s.to_str()),
                Some("node" | "bun" | "sh" | "bash" | "zsh" | "dash" | "python3")
            ) && probe.argv1_matches(row.pid, &|arg| {
                if Path::new(arg).is_absolute() {
                    return same(arg);
                }
                !arg.starts_with('-')
                    && probe.cwd(row.pid).is_some_and(|cwd| {
                        Path::new(&cwd)
                            .join(arg)
                            .canonicalize()
                            .is_ok_and(|p| p == target)
                    })
            })
        })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;
    use std::sync::mpsc;

    #[test]
    fn startup_waits_for_update_and_excludes_a_second_update_until_exec() {
        let dir = std::env::temp_dir().join(format!("tally-lock-{}", std::process::id()));
        fs::create_dir(&dir).unwrap();
        let updater = File::create(dir.join("codex-update.lock")).unwrap();
        let exclusive =
            || unsafe { libc::flock(updater.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
        assert_eq!(exclusive(), 0);
        assert_eq!(
            acquire(&dir, Duration::ZERO).unwrap_err().kind(),
            io::ErrorKind::TimedOut
        );
        let (tx, rx) = mpsc::channel();
        let path = dir.clone();
        let launch = std::thread::spawn(move || {
            tx.send(acquire(&path, Duration::from_secs(5)).unwrap())
                .unwrap()
        });
        assert!(rx.recv_timeout(Duration::from_millis(100)).is_err());
        assert_eq!(
            unsafe { libc::flock(updater.as_raw_fd(), libc::LOCK_UN) },
            0
        );
        let reader = rx.recv_timeout(Duration::from_secs(5)).unwrap();
        launch.join().unwrap();
        assert_ne!(
            unsafe { libc::fcntl(reader.as_raw_fd(), libc::F_GETFD) } & libc::FD_CLOEXEC,
            0
        );
        assert_ne!(exclusive(), 0);
        drop(reader);
        assert_eq!(exclusive(), 0);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn exec_chain_is_covered_until_the_launched_process_exits() {
        use std::process::Command;
        let dir = std::env::temp_dir().join(format!("tally-exec-{}", std::process::id()));
        fs::create_dir(&dir).unwrap();
        let mut child = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "codex_update::tests::exec_fixture"])
            .env("TALLY_TEST_EXEC_LOCK_DIR", &dir)
            .spawn()
            .unwrap();
        let deadline = Instant::now() + Duration::from_secs(10);
        while !dir.join("started").exists() {
            assert!(Instant::now() < deadline);
            std::thread::sleep(Duration::from_millis(20));
        }
        let lock = File::open(dir.join("codex-update.lock")).unwrap();
        assert_eq!(
            unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) },
            0
        );
        assert!(live_launch(&dir).unwrap());
        File::create(dir.join("done")).unwrap();
        assert!(child.wait().unwrap().success());
        assert!(!live_launch(&dir).unwrap());
        assert_eq!(fs::read_dir(dir.join("codex-launches")).unwrap().count(), 0);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn exec_fixture() {
        use std::os::unix::process::CommandExt;
        let Some(dir) = std::env::var_os("TALLY_TEST_EXEC_LOCK_DIR") else {
            return;
        };
        register_launch(Path::new(&dir), std::process::id()).unwrap();
        register_launch(Path::new(&dir), std::process::id()).unwrap();
        let err = std::process::Command::new("/usr/bin/env")
            .current_dir(dir)
            .args(["/bin/bash", "-c", "touch started; for i in {1..100}; do test -f done && exit 0; sleep .1; done; exit 1"])
            .exec();
        panic!("{err}");
    }

    #[test]
    fn identifies_a_live_image_through_a_symlink() {
        let link = std::env::temp_dir().join(format!("tally-image-{}", std::process::id()));
        symlink(std::env::current_exe().unwrap(), &link).unwrap();
        assert!(image_in_use(&link));
        fs::remove_file(link).unwrap();
    }
}
