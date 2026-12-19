//! UniFFI surface of the conditional file swap (tally_core::shared_file). Swift hands over bytes it
//! read and bytes it wants written; whether the write happens, and what the file holds after, is
//! decided there. nil means the lock was not had, so nothing was read or written.
use std::path::Path;
use tally_core::shared_file as sf;

#[derive(uniffi::Record, Clone)]
pub struct FfiFileSwap {
    pub swapped: bool,
    pub current: Option<Vec<u8>>,
}

/// The file's bytes (empty when absent) read under the swap lock, or nil when the lock was not had.
#[uniffi::export]
pub fn shared_file_read(path: String) -> Option<Vec<u8>> {
    sf::read(Path::new(&path))
}

/// Replace the file with `replacement` only if it still holds `expected`.
#[uniffi::export]
pub fn shared_file_swap(path: String, expected: Vec<u8>, replacement: Vec<u8>) -> FfiFileSwap {
    let r = sf::swap(Path::new(&path), &expected, &replacement);
    FfiFileSwap { swapped: r.swapped, current: r.current }
}
