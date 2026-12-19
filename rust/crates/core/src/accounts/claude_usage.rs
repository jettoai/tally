//! Whether a Claude account that answered `/usage` cleanly has no subscription to read. The host
//! counts the quota windows (the Swift text mapper owns that format) and hands the count in; this
//! only decides, so a vendor changing the page layout cannot turn every account into one without a
//! plan: all three facts have to agree.

/// `billing_type` is `oauthAccount.billingType` from the account's own config (`"none"` on an
/// account that has no plan, `"stripe_subscription"` on a paying one); `None` is "could not read
/// it" and never counts. `exited_cleanly` is a natural exit 0 of this read (a timeout or a run the
/// host cut short is not one). `window_count` is how many quota windows the output carried.
pub fn claude_no_subscription(billing_type: Option<&str>, exited_cleanly: bool, window_count: u32) -> bool {
    billing_type == Some("none") && exited_cleanly && window_count == 0
}

/// May the old-style read (the account's own config dir) run? Only on a home that already has its
/// state file: that read makes Claude Code write `.claude.json` into the folder, so on a bare
/// folder (one something else recreated after a removal) it would turn the folder into a
/// signed-in-looking account by itself. A home Tally prepared for a login has the file already.
pub fn claude_legacy_read_allowed(state_file_exists: bool) -> bool {
    state_file_exists
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_old_style_read_needs_the_state_file_to_be_there() {
        assert!(claude_legacy_read_allowed(true));
        assert!(!claude_legacy_read_allowed(false));
    }

    #[test]
    fn only_all_three_facts_together_mean_no_subscription() {
        // (billing type, exited cleanly, windows, expected)
        let table: [(Option<&str>, bool, u32, bool); 12] = [
            (Some("none"), true, 0, true),
            (Some("stripe_subscription"), true, 0, false),
            (Some("None"), true, 0, false),
            (Some(""), true, 0, false),
            (None, true, 0, false),
            (Some("none"), false, 0, false),
            (Some("none"), true, 1, false),
            (Some("none"), true, 3, false),
            (Some("stripe_subscription"), true, 3, false),
            (None, false, 0, false),
            (Some("none"), false, 1, false),
            (Some("stripe_subscription"), false, 0, false),
        ];
        for (billing, clean, windows, expected) in table {
            assert_eq!(claude_no_subscription(billing, clean, windows), expected,
                       "billing={billing:?} clean={clean} windows={windows}");
        }
    }
}
