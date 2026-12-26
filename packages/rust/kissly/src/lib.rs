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
//!
//! Above those, what a developer's phases are written against: a typed
//! context for each phase (`context`), the three `db` types (`db`), what
//! a phase returns beyond its own types (`outcome`), and the prelude the
//! build puts in scope of each of the project's files. The code the
//! build writes around a project's files calls `__kissly_glue`, which a
//! project's own source does not name.

// `unsafe` is refused, but in the modules tidy names
// (`rust_unsafe_files`, src/tidy.zig), each of which lifts this itself;
// there, each block says why it is sound.
#![deny(unsafe_code)]
#![warn(clippy::undocumented_unsafe_blocks)]
// tidy's 70 lines for a Zig function (clippy.toml).
#![warn(clippy::too_many_lines)]

pub mod answer;
pub mod call;
#[cfg_attr(not(test), expect(dead_code, reason = "the SDK's loop (R4b) runs it"))]
pub mod context;
pub mod crc;
#[cfg_attr(not(test), expect(dead_code, reason = "the SDK's loop (R4b) runs it"))]
mod data;
#[cfg_attr(not(test), expect(dead_code, reason = "the SDK's loop (R4b) runs it"))]
pub mod db;
pub mod failure;
#[cfg_attr(not(test), expect(dead_code, reason = "the SDK's loop (R4b) runs it"))]
mod glue;
pub mod html;
pub mod id;
pub mod items;
pub mod json;
pub mod outcome;
// Written by src/framework/rust_constants.zig: its form is the generator's,
// held to tidy's rules for every `.rs` file, and not rustfmt's.
#[rustfmt::skip]
pub mod protocol_generated;
pub mod random;
pub mod route;
pub mod rows;
pub mod sha256;
pub mod value;
#[cfg_attr(not(test), expect(dead_code, reason = "the SDK's loop (R4b) runs it"))]
pub mod worker;

pub use call::{DispatchOrder, Method};
pub use context::{
    HandleCtx, LiveHandleCtx, LivePrefetchCtx, LiveRenderCtx, NoData, PrefetchCtx, RenderCtx,
};
pub use db::{Execute, PrefetchDb, WriteDb};
pub use html::Html;
pub use id::Id;
pub use items::Page;
pub use outcome::{Outcome, Routed, Submitted, Worker};
pub use random::Draws;
pub use route::{Body, Request};
pub use worker::{Action, Named, QueryError, Signal, WorkerCtx, WorkerDb};

/// What the build puts in scope of each of a project's files, before
/// the file: the file needs no `use` of the SDK's.
pub mod prelude {
    pub use crate::items::{Js, Place, Signals};
    pub use crate::{
        Action, Body, DispatchOrder, Draws, HandleCtx, Html, Id, LiveHandleCtx, LivePrefetchCtx,
        LiveRenderCtx, Method, Named, NoData, Outcome, Page, PrefetchCtx, PrefetchDb, QueryError,
        RenderCtx, Request, Routed, Signal, Submitted, Worker, WorkerCtx, WorkerDb, WriteDb, html,
        params,
    };
}

/// What the code the build writes calls (4.7): the readers and writers
/// of a project's types, the plan of its queries, and the functions that
/// hand an action's phases to the SDK. Not for a project's own source.
#[doc(hidden)]
pub mod __kissly_glue {
    pub use crate::data::{
        Field, Object, Out, ReadError, field, field_with, field_write, field_write_with, map,
        map_write, object, object_write, option, option_write, vec, vec_write,
    };
    pub use crate::glue::{
        Call, Glue, Key, NoData, Rendered, Row, Sets, WorkerGlue, action_name, cell, live, many,
        no_data_read, no_data_write, one, request, submitted, worker, worker_name,
    };
    pub use crate::json::Value as JsonValue;
    pub use crate::protocol_generated::QueryMode;
    pub use crate::rows::{CellType, Cells};
}
