//! Layout-preserving JSON editing: a port of Tally/Core/ClaudeJSONFormat.swift. The Swift file is
//! the oracle; tests/run-rmparity-tests.sh compares both outputs byte for byte.
pub mod encoding;
pub mod foundation;
pub mod layout;
pub mod scan;
pub mod value;
