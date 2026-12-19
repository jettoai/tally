//! `--keep-running` inside a herdr Core terminal keeps that host: asked on the core's own socket,
//! with the fixture of tests/common/herdr_core_fake.rs, one fact at a time.
#![allow(dead_code)]
mod common;
use common::herdr_core_fake::*;
use tally_terminal_host::herdr_core::World;
use tally_terminal_host::launch_args::inside_bound_core_with;

fn on_the_terminals_device() -> World {
    World { tty_of: |_| Some(TTY.to_string()), under: |_, _| true, ..WORLD }
}

#[test]
fn a_launch_inside_a_live_core_terminal_on_its_device_keeps_that_host() {
    let s = setup("lc");
    let _core = start(&s.socket, fixture());
    let socket = s.socket.display().to_string();
    assert!(inside_bound_core_with(Some("t7"), Some(&socket), &on_the_terminals_device()));
}

#[test]
fn each_missing_fact_opens_a_window_of_its_own_instead() {
    let s = setup("lc2");
    let socket = s.socket.display().to_string();
    // No core listens: nothing is shown, so nothing is reused.
    assert!(!inside_bound_core_with(Some("t7"), Some(&socket), &on_the_terminals_device()));
    let _core = start(&s.socket, fixture());
    assert!(!inside_bound_core_with(Some("t8"), Some(&socket), &on_the_terminals_device()), "another terminal");
    let elsewhere = World { tty_of: |pid| Some(if pid == PROGRAM { TTY } else { "/dev/ttys999" }.to_string()), ..on_the_terminals_device() };
    assert!(!inside_bound_core_with(Some("t7"), Some(&socket), &elsewhere), "another device");
    let outside = World { under: |_, _| false, ..on_the_terminals_device() };
    assert!(!inside_bound_core_with(Some("t7"), Some(&socket), &outside), "this process is not below the terminal's program");
    assert!(!inside_bound_core_with(None, Some(&socket), &on_the_terminals_device()), "no terminal id");
}
