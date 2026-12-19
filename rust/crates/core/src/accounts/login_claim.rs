//! Who a config home was meant for (a login claim) against who its state file says it is now.
//!
//! The host records a claim when a person asks to sign an account in again, and clears it once a
//! login matched. Nothing here keeps state: the standing is judged from the two identities each
//! time somebody is about to use the home. Only positive evidence refuses (`Displaced`): a state
//! file that is missing, damaged or silent, or fields the two sides do not share, never does.
//!
//! The published form is a digest, so the snapshot file carries no address and no account uuid.

use serde_json::Value;
use sha2::{Digest, Sha256};
use unicode_normalization::UnicodeNormalization;

/// An empty string is the same as an absent field.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Identity {
    pub uuid: Option<String>,
    pub email: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Standing {
    /// The home is still the account it was meant for.
    Holds,
    /// The home now says it is somebody else.
    Displaced,
    /// Nothing comparable on both sides.
    Unknown,
}

fn present(field: &Option<String>) -> Option<&str> {
    field.as_deref().filter(|s| !s.is_empty())
}

/// Canonical, caseless key for both raw comparisons and snapshot digests. Expand multi-letter
/// mappings (ß and ẞ), unify both lowercase sigmas, and keep dotless i distinct from ASCII i.
fn email_key(email: &str) -> String {
    if email.is_ascii() {
        return email.to_ascii_lowercase();
    }
    let mut key = String::new();
    for c in email.nfd().flat_map(char::to_lowercase) {
        if c == 'ı' {
            key.push(c);
        } else {
            key.extend(c.to_uppercase().flat_map(char::to_lowercase));
        }
    }
    key.nfc().collect()
}

pub(super) fn same_email(a: &Option<String>, b: &Option<String>) -> Option<bool> {
    present(a).zip(present(b)).map(|(a, b)| email_key(a) == email_key(b))
}

/// Compare UUIDs first, falling back to email only when a UUID is missing.
pub fn standing(claim: &Identity, home: &Identity) -> Standing {
    let same = present(&claim.uuid)
        .zip(present(&home.uuid))
        .map(|(a, b)| a == b)
        .or_else(|| same_email(&claim.email, &home.email));
    match same {
        Some(true) => Standing::Holds,
        Some(false) => Standing::Displaced,
        None => Standing::Unknown,
    }
}

fn hex(text: &str) -> String {
    Sha256::digest(text.as_bytes()).iter().map(|b| format!("{b:02x}")).collect()
}

/// A sha256 hex per present field, none when both are absent.
pub fn digest(identity: &Identity) -> Option<Identity> {
    let uuid = present(&identity.uuid).map(hex);
    let email = present(&identity.email).map(|e| hex(&email_key(e)));
    (uuid.is_some() || email.is_some()).then_some(Identity { uuid, email })
}

/// `oauthAccount.accountUuid` and `oauthAccount.emailAddress` of a Claude state file, nothing else.
/// A damaged file or a field that is not a string is absent.
pub fn identity_in_state_file(json: &[u8]) -> Identity {
    let Ok(root) = serde_json::from_slice::<Value>(json) else { return Identity::default() };
    let field = |name: &str| root["oauthAccount"][name].as_str().map(str::to_string);
    Identity { uuid: field("accountUuid"), email: field("emailAddress") }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn who(uuid: Option<&str>, email: Option<&str>) -> Identity {
        Identity { uuid: uuid.map(Into::into), email: email.map(Into::into) }
    }

    #[test]
    fn standing_table() {
        use Standing::*;
        let cases = [
            (who(Some("u1"), None), who(Some("u1"), None), Holds),
            (who(Some("u1"), Some("a@x")), who(Some("u2"), Some("a@x")), Displaced), // uuid decides first
            (who(Some("u1"), Some("a@x")), who(Some("u1"), Some("b@x")), Holds),
            (who(None, Some("A@X.com")), who(None, Some("a@x.COM")), Holds),
            (who(None, Some("a@x")), who(None, Some("b@x")), Displaced),
            (who(Some("u1"), None), who(None, Some("a@x")), Unknown), // no shared field
            (who(Some("u1"), Some("a@x")), who(None, Some("b@x")), Displaced), // falls back to the address
            (who(Some(""), Some("")), who(Some(""), Some("")), Unknown),
            (who(None, None), who(None, None), Unknown),
            (who(Some("u1"), None), who(None, None), Unknown),
        ];
        for (claim, home, want) in cases {
            assert_eq!(standing(&claim, &home), want, "{claim:?} vs {home:?}");
        }
    }

    #[test]
    fn canonical_email_matches_in_memory_and_in_snapshot() {
        for (a, b) in [
            ("josé@example.test", "jose\u{301}@EXAMPLE.test"),
            ("Å@example.test", "a\u{30a}@example.test"),
            ("straße@example.test", "STRASSE@example.test"),
            ("ẞ@example.test", "ss@example.test"),
            ("ΟΣ@example.test", "οσ@example.test"),
        ] {
            let claim = who(None, Some(a));
            let home = who(None, Some(b));
            assert_eq!(standing(&claim, &home), Standing::Holds, "{a} vs {b}");
            assert_eq!(digest(&claim), digest(&home));
        }
        assert_eq!(same_email(&Some("ı@x".into()), &Some("i@x".into())), Some(false));
        for different in ["jose@example.test", "josè@example.test"] {
            let claim = who(None, Some("josé@example.test"));
            let home = who(None, Some(different));
            assert_eq!(standing(&claim, &home), Standing::Displaced);
            assert_ne!(digest(&claim), digest(&home));
        }
    }

    #[test]
    fn digest_is_case_insensitive_for_the_address_and_hides_the_value() {
        let a = digest(&who(Some("u1"), Some("A@X.com"))).unwrap();
        let b = digest(&who(Some("u1"), Some("a@x.COM"))).unwrap();
        assert_eq!(a, b);
        for d in [a.uuid.unwrap(), a.email.unwrap()] {
            assert_eq!(d.len(), 64);
            assert!(d.chars().all(|c| c.is_ascii_hexdigit()));
        }
        assert_eq!(digest(&who(Some(""), None)), None);
        assert_eq!(digest(&Identity::default()), None);
        // sha256("abc"), an independent literal
        assert_eq!(digest(&who(Some("abc"), None)).unwrap().uuid.unwrap(),
                   "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    }

    #[test]
    fn state_file_identity_reads_two_fields_only() {
        let ok = br#"{"oauthAccount":{"accountUuid":"u1","emailAddress":"a@x","other":"z"},"x":1}"#;
        assert_eq!(identity_in_state_file(ok), who(Some("u1"), Some("a@x")));
        assert_eq!(identity_in_state_file(br#"{"oauthAccount":{"accountUuid":7,"emailAddress":null}}"#), Identity::default());
        assert_eq!(identity_in_state_file(br#"{"x":1}"#), Identity::default());
        assert_eq!(identity_in_state_file(b"not json"), Identity::default());
        assert_eq!(identity_in_state_file(b""), Identity::default());
    }
}
