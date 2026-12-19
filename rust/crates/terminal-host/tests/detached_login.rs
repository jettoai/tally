//! B-5936 package 9 (P2-100447): a window opened by a launch with no terminal (the other Mac's ssh) runs under the
//! person's login shell, so a PATH the profile sets up is there, and the shell then becomes tally.
mod common;
use common::*;
use std::os::unix::fs::PermissionsExt;
use std::process::Command;
use tally_terminal_host::launch;

fn tail(argv: &[String]) -> &[String] {
    &argv[argv.iter().position(|a| a == "--").unwrap() + 1..]
}

#[test]
fn the_pane_runs_the_login_shell_which_execs_tally_with_every_word_quoted() {
    let hosts = launch::hosts_dir(&scratch("lsh-argv"));
    let tmux = std::path::Path::new("/opt/homebrew/bin/tmux");
    let args: Vec<String> = ["claude", "--new", "it's", "a b;c"].map(String::from).to_vec();
    let l = launch::plan_detached_under(Some("/bin/sh"), tmux, &hosts, "/x/it's dir/tally", "/work", &args).unwrap();
    assert_eq!(tail(&l.argv), ["/bin/sh", "-lic", r"exec '/x/it'\''s dir/tally' 'claude' '--new' 'it'\''s' 'a b;c'"]);
}

#[test]
fn a_shell_that_is_not_an_absolute_path_to_a_file_falls_back_to_zsh() {
    let hosts = launch::hosts_dir(&scratch("lsh-fallback"));
    let tmux = std::path::Path::new("/opt/homebrew/bin/tmux");
    let shell_of = |shell: Option<&str>| tail(&launch::plan_detached_under(shell, tmux, &hosts, "/x/tally", "/w", &[]).unwrap().argv)[0].clone();
    assert_eq!(shell_of(None), "/bin/zsh");
    assert_eq!(shell_of(Some("zsh")), "/bin/zsh", "relative");
    assert_eq!(shell_of(Some("")), "/bin/zsh");
    assert_eq!(shell_of(Some("/no/such/shell")), "/bin/zsh", "not a file");
    assert_eq!(shell_of(Some("/bin")), "/bin/zsh", "a folder");
    assert_eq!(shell_of(Some("/bin/bash")), "/bin/bash");
}

/// The window of a detached launch as ssh would start it: PATH is the four system folders, HOME is a folder whose
/// `.zprofile` adds one more. The fake tally records what it can see.
#[test]
fn the_window_finds_a_program_the_profile_puts_on_the_path_and_the_shell_becomes_tally() {
    let home = scratch("lsh-real");
    let extra = home.join("extra bin");
    std::fs::create_dir_all(&extra).unwrap();
    let tool = extra.join("only-in-profile");
    std::fs::write(&tool, "#!/bin/sh\n").unwrap();
    std::fs::set_permissions(&tool, std::fs::Permissions::from_mode(0o755)).unwrap();
    std::fs::write(home.join(".zprofile"), format!("export PATH=\"{}:$PATH\"\n", extra.display())).unwrap();
    let dir = home.join("it's a dir");
    std::fs::create_dir_all(&dir).unwrap();
    let fake = dir.join("tally");
    let out = home.join("seen");
    std::fs::write(&fake, format!("#!/bin/sh\n{{ echo \"pid=$$\"; echo \"tool=$(command -v only-in-profile)\"; for a in \"$@\"; do echo \"arg=$a\"; done; }} > '{}'\nexec sleep 60\n", out.display())).unwrap();
    std::fs::set_permissions(&fake, std::fs::Permissions::from_mode(0o755)).unwrap();

    let hosts = launch::hosts_dir(&home);
    let inner: Vec<String> = ["claude", "--new", "two words", "it's"].map(String::from).to_vec();
    let l = launch::plan_detached_under(Some("/bin/zsh"), &tmux_bin(), &hosts, fake.to_str().unwrap(), home.to_str().unwrap(), &inner).unwrap();
    let started = Command::new(&l.argv[0]).args(&l.argv[1..]).env_remove("TMUX")
        .env("HOME", &home).env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin").env_remove("ZDOTDIR").status().unwrap();
    assert!(started.success(), "{:?}", l.argv);
    wait_for("the fake tally to report", || std::fs::read_to_string(&out).is_ok_and(|s| s.lines().count() >= 6));
    let pane_pid = tmux_cmd(&l.socket).args(["list-panes", "-a", "-F", "#{pane_pid}"]).output().unwrap();
    let _ = tmux_cmd(&l.socket).arg("kill-server").output();
    let seen = std::fs::read_to_string(&out).unwrap();
    let lines: Vec<&str> = seen.lines().collect();
    assert_eq!(lines[1], format!("tool={}", tool.display()), "the profile's PATH is in the window");
    assert_eq!(&lines[2..], ["arg=claude", "arg=--new", "arg=two words", "arg=it's"], "every word arrives as it was");
    assert_eq!(lines[0], format!("pid={}", String::from_utf8_lossy(&pane_pid.stdout).trim()), "the pane's process is tally itself: exec took effect");
}
