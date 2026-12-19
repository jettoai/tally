// The checks drive a swiftc-built binary named by TALLY_HARNESS_TEST_BINARY (tests/run-harness-tests.sh).
// Without it they are compiled out, so a plain `cargo test --workspace` stays green; the runner counts the
// tests that ran and fails if the cfg did not take effect.
fn main() {
    println!("cargo::rustc-check-cfg=cfg(harness_binary)");
    println!("cargo::rerun-if-env-changed=TALLY_HARNESS_TEST_BINARY");
    if std::env::var_os("TALLY_HARNESS_TEST_BINARY").is_some() {
        println!("cargo::rustc-cfg=harness_binary");
    }
}
