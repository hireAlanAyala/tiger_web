//! Kissly's SDK for handlers written in Rust: what a Rust project's phases
//! are compiled with, and what answers the server's CALLs.
//!
//! It depends on std alone. Every number of the wire is the server's own,
//! generated from its declarations (`protocol_generated`), and every
//! primitive here is checked against the vectors the server writes
//! (`packages/vectors/`): the CRC-32 of the shared memory's frames, the
//! SHA-256 and HMAC the handlers' randomness is drawn with, the draws
//! themselves, and the server's verdict on JSON in each place it goes
//! (`json`).
//!
//! Above them, the data of the wire: a statement's parameters (`value`),
//! row sets and a row read into a struct (`rows`), each CALL decoded
//! (`call`) and each answer encoded (`answer`), a request as a route is
//! given it (`route`), a render's items (`items`) and its markup
//! (`html`, `html!`). Every limit a developer's call can pass is refused
//! at that call, as a failure of class `limit` (`failure`).

// `unsafe` is refused, but in the modules tidy names
// (`rust_unsafe_files`, src/tidy.zig), each of which lifts this itself;
// there, each block says why it is sound.
#![deny(unsafe_code)]
#![warn(clippy::undocumented_unsafe_blocks)]
// tidy's 70 lines for a Zig function (clippy.toml).
#![warn(clippy::too_many_lines)]

pub mod answer;
pub mod call;
pub mod crc;
pub mod failure;
pub mod html;
pub mod id;
pub mod items;
pub mod json;
// Written by src/framework/rust_constants.zig: its form is the generator's,
// held to tidy's rules for every `.rs` file, and not rustfmt's.
#[rustfmt::skip]
pub mod protocol_generated;
pub mod random;
pub mod route;
pub mod rows;
pub mod sha256;
pub mod value;

pub use call::Method;
pub use html::Html;
pub use id::Id;
