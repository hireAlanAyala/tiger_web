//! What the SDK answers, byte for byte as the server reads it
//! (`sidecar_answer.zig`, `protocol.zig`, `packages/vectors/frames.json`).
//! A RESULT is `[tag: RESULT][request_id: u64 BE][flag: u8][data]`:
//!
//! - a route result (`success`, or `rerouted` from a one-trip
//!   handle_render): `[operation: u16 BE][id: u128 LE][data_len: u16 BE]
//!   [data]` and the declarations;
//! - the declarations alone (a submitted_prefetch's): `[query_count]`,
//!   per query `[mode][sql_len: u16 BE][sql][parameter_count][values]`,
//!   then `[key_count]`, per key `[key_len: u8][key][mode]`;
//! - `route_declined`, no data;
//! - a handle answer: `[status_len: u16 BE][status][session][user: u128
//!   LE, when the session names one][keep][write_count]`, per write
//!   `[rows kind][rows: u32 BE]`, the writes, `[dispatch_count]`, per
//!   dispatch `[name_len: u8][name][args_len: u16 BE][id: u128 LE][data]`,
//!   then `[item_count]`, per item `[kind][len: u32 BE][bytes]`;
//! - a failure: `[class][text]`, the text cut on a character to
//!   `FAILURE_TEXT_MAX` bytes (`WORKER_RESULT_MAX` for a worker's run);
//! - a worker's: `[operation: u16 BE]`, 0 for none, else `[id: u128 LE]
//!   [data]`.
//!
//! What a developer's call can pass is refused at that call, class
//! `limit` (`Declarations::push`, `Writes::push`, `Dispatches::push`,
//! `items::Page`); what is known only once the answer is whole (a frame
//! over `FRAME_MAX`, route data over the project's body limit) is refused
//! here. Nothing is cut but a failure's text.

use crate::failure::{Refusal, text_cut};
use crate::id::Id;
use crate::protocol_generated::{
    CallTag, DECLARATIONS_MAX, DISPATCHES_PER_HANDLE_MAX, FAILURE_TEXT_MAX, FRAME_MAX, ITEMS_MAX,
    ItemKind, PROTOCOL_VERSION, ProcessRole, QUERIES_MAX, QueryMode, READY_FRAME_SIZE, ResultFlag,
    SUBMITTED_DISPATCHES_MAX, WORKER_ARGS_MAX, WORKER_NAME_MAX, WORKER_RESULT_MAX, WRITES_MAX,
};
use crate::value::{Value, statement_check};

/// The longest name a prefetch's query is returned under: its length is
/// one byte.
pub const KEY_MAX: usize = u8::MAX as usize;

/// The longest data a route returns, whatever the project's limit: its
/// length is two bytes.
pub const ROUTE_DATA_MAX: usize = u16::MAX as usize;

fn id_bytes(id: Option<Id>) -> [u8; 16] {
    id.map_or(0, Id::get).to_le_bytes()
}

fn result_begin(out: &mut Vec<u8>, request_id: u64, flag: ResultFlag) {
    out.clear();
    out.push(CallTag::Result as u8);
    out.extend_from_slice(&request_id.to_be_bytes());
    out.push(flag as u8);
}

fn frame_end(out: &[u8], what: &str) -> Result<(), Refusal> {
    if out.len() > FRAME_MAX {
        return Err(Refusal::limit(format!(
            "{what} is {} bytes; a frame is at most {FRAME_MAX} (frame_max)",
            out.len()
        )));
    }
    Ok(())
}

/// `[len: u16 BE][bytes]`, of a length checked where it was made.
fn bytes16(out: &mut Vec<u8>, bytes: &[u8]) {
    let len = u16::try_from(bytes.len()).expect("checked where it was made");
    out.extend_from_slice(&len.to_be_bytes());
    out.extend_from_slice(bytes);
}

/// `[sql_len: u16 BE][sql][parameter_count: u8][values]`.
fn statement(out: &mut Vec<u8>, sql: &str, parameters: &[Value<'_>]) {
    bytes16(out, sql.as_bytes());
    out.push(u8::try_from(parameters.len()).expect("checked where it was made"));
    for parameter in parameters {
        parameter.encode(out);
    }
}

fn statement_len(sql: &str, parameters: &[Value<'_>]) -> usize {
    let values: usize = parameters.iter().map(Value::encoded_len).sum();
    2 + sql.len() + 1 + values
}

/// One query a prefetch declared, and the name it is returned under.
#[derive(Clone, Debug, PartialEq)]
pub struct Declared<'a> {
    pub key: &'a str,
    pub mode: QueryMode,
    pub sql: &'a str,
    pub parameters: Vec<Value<'a>>,
}

/// A prefetch's queries, as the server is to run them.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Declarations<'a> {
    queries: Vec<Declared<'a>>,
    /// Their bytes encoded, both counts counted.
    size: usize,
}

impl<'a> Declarations<'a> {
    pub fn new() -> Declarations<'a> {
        Declarations {
            queries: Vec::new(),
            size: 2,
        }
    }

    pub fn queries(&self) -> &[Declared<'a>] {
        &self.queries
    }

    /// Declares a query, or refuses it: a 17th, its statement
    /// (`statement_check`), a name of 1 to `KEY_MAX` bytes, the
    /// declarations past `DECLARATIONS_MAX` bytes.
    pub fn push(&mut self, declared: Declared<'a>) -> Result<(), Refusal> {
        if self.queries.len() == QUERIES_MAX {
            return Err(Refusal::limit(format!(
                "a prefetch makes at most {QUERIES_MAX} queries (queries_max); this would be {}",
                QUERIES_MAX + 1
            )));
        }
        statement_check(declared.sql, &declared.parameters)?;
        if declared.key.is_empty() || declared.key.len() > KEY_MAX {
            return Err(Refusal::limit(format!(
                "a query returned under a name of {} bytes; it is 1 to {KEY_MAX}",
                declared.key.len()
            )));
        }
        let query = 1 + statement_len(declared.sql, &declared.parameters);
        let size = self.size + query + 1 + declared.key.len() + 1;
        if size > DECLARATIONS_MAX {
            return Err(Refusal::limit(format!(
                "the prefetch's queries and names would be {size} bytes; the most is \
                 {DECLARATIONS_MAX} (declarations_max)"
            )));
        }
        self.size = size;
        self.queries.push(declared);
        Ok(())
    }

    fn encode(&self, out: &mut Vec<u8>) {
        let start = out.len();
        assert!(self.queries.len() <= QUERIES_MAX);
        out.push(u8::try_from(self.queries.len()).expect("at most 16"));
        for query in &self.queries {
            out.push(query.mode as u8);
            statement(out, query.sql, &query.parameters);
        }
        out.push(u8::try_from(self.queries.len()).expect("at most 16"));
        for query in &self.queries {
            out.push(u8::try_from(query.key.len()).expect("checked when declared"));
            out.extend_from_slice(query.key.as_bytes());
            out.push(query.mode as u8);
        }
        assert!(out.len() - start == self.size);
    }
}

/// What a route accepted: the action, its id, and its data, one JSON
/// object written by the glue.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Routed<'a> {
    pub operation: u16,
    pub id: Option<Id>,
    pub data: &'a str,
}

/// Refuses route data over the project's body limit (`body_max`, 1 to
/// `ROUTE_DATA_MAX`), the same on one trip as on two.
pub fn route_data_check(data: &str, body_max: usize) -> Result<(), Refusal> {
    assert!(body_max > 0);
    assert!(body_max <= ROUTE_DATA_MAX);
    // One object, as the glue writes it.
    assert!(data.len() >= 2);
    assert!(data.starts_with('{') && data.ends_with('}'));
    if data.len() > body_max {
        return Err(Refusal::limit(format!(
            "route returned data of {} bytes of JSON; the most is {body_max} (body_max)",
            data.len()
        )));
    }
    Ok(())
}

/// A route result: `rerouted` when a one-trip handle_render's action
/// declined and this one accepted.
pub fn route_result(
    out: &mut Vec<u8>,
    request_id: u64,
    rerouted: bool,
    routed: &Routed<'_>,
    declarations: &Declarations<'_>,
    body_max: usize,
) -> Result<(), Refusal> {
    assert!(routed.operation != 0);
    route_data_check(routed.data, body_max)?;
    let flag = if rerouted {
        ResultFlag::Rerouted
    } else {
        ResultFlag::Success
    };
    result_begin(out, request_id, flag);
    out.extend_from_slice(&routed.operation.to_be_bytes());
    out.extend_from_slice(&id_bytes(routed.id));
    bytes16(out, routed.data.as_bytes());
    declarations.encode(out);
    frame_end(out, "the route result")
}

/// No route accepted the request.
pub fn route_declined(out: &mut Vec<u8>, request_id: u64) {
    result_begin(out, request_id, ResultFlag::RouteDeclined);
}

/// A submitted_prefetch's answer: its declarations alone.
pub fn declarations(
    out: &mut Vec<u8>,
    request_id: u64,
    declarations: &Declarations<'_>,
) -> Result<(), Refusal> {
    result_begin(out, request_id, ResultFlag::Success);
    declarations.encode(out);
    frame_end(out, "the declarations")
}

/// A request's failure: its class, and its text cut to
/// `FAILURE_TEXT_MAX`.
pub fn failure(out: &mut Vec<u8>, request_id: u64, refusal: &Refusal) {
    result_begin(out, request_id, ResultFlag::Failure);
    out.push(refusal.class as u8);
    out.extend_from_slice(text_cut(&refusal.text, FAILURE_TEXT_MAX).as_bytes());
}

/// What a write says of the rows it changes (`.expect_rows`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Rows {
    /// Nothing said: a plain INSERT makes its row or fails.
    Unstated,
    Exactly(u32),
    /// Any number, none included.
    Any,
}

/// One write of a handle.
#[derive(Clone, Debug, PartialEq)]
pub struct Write<'a> {
    pub sql: &'a str,
    pub parameters: Vec<Value<'a>>,
    pub rows: Rows,
}

/// A handle's writes, in order.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Writes<'a>(Vec<Write<'a>>);

impl<'a> Writes<'a> {
    pub fn new() -> Writes<'a> {
        Writes(Vec::new())
    }

    pub fn list(&self) -> &[Write<'a>] {
        &self.0
    }

    /// Records a write, or refuses it: a 22nd, or its statement
    /// (`statement_check`). Its rows are unstated until said.
    pub fn push(
        &mut self,
        sql: &'a str,
        parameters: Vec<Value<'a>>,
    ) -> Result<&mut Write<'a>, Refusal> {
        if self.0.len() == WRITES_MAX {
            return Err(Refusal::limit(format!(
                "a handle makes at most {WRITES_MAX} writes (writes_max); this would be write {}. \
                 Do the rest in a worker",
                WRITES_MAX + 1
            )));
        }
        statement_check(sql, &parameters)?;
        self.0.push(Write {
            sql,
            parameters,
            rows: Rows::Unstated,
        });
        Ok(self.0.last_mut().expect("pushed"))
    }
}

/// A worker a handle dispatches: its name, the id and the data.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Dispatch<'a> {
    pub worker: &'a str,
    pub id: Id,
    /// JSON, as the glue writes the worker's data type.
    pub data: String,
}

/// A handle's dispatches: at most `DISPATCHES_PER_HANDLE_MAX`, or
/// `SUBMITTED_DISPATCHES_MAX` in an action a worker submitted.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Dispatches<'a> {
    list: Vec<Dispatch<'a>>,
    submitted: bool,
}

impl<'a> Dispatches<'a> {
    pub fn new(submitted: bool) -> Dispatches<'a> {
        Dispatches {
            list: Vec::new(),
            submitted,
        }
    }

    pub fn list(&self) -> &[Dispatch<'a>] {
        &self.list
    }

    /// Records a dispatch, or refuses it: one past the most, a worker's
    /// name of 1 to `WORKER_NAME_MAX` bytes, the id and data past
    /// `WORKER_ARGS_MAX` bytes.
    pub fn push(&mut self, dispatch: Dispatch<'a>) -> Result<(), Refusal> {
        let (max, constant) = if self.submitted {
            (SUBMITTED_DISPATCHES_MAX, "submitted_dispatches_max")
        } else {
            (DISPATCHES_PER_HANDLE_MAX, "dispatches_per_handle_max")
        };
        if self.list.len() == max {
            return Err(Refusal::limit(format!(
                "this handle dispatches at most {max} workers ({constant})"
            )));
        }
        if dispatch.worker.is_empty() || dispatch.worker.len() > WORKER_NAME_MAX {
            return Err(Refusal::limit(format!(
                "a worker's name of {} bytes; it is 1 to {WORKER_NAME_MAX} (worker_name_max)",
                dispatch.worker.len()
            )));
        }
        if 16 + dispatch.data.len() > WORKER_ARGS_MAX {
            return Err(Refusal::limit(format!(
                "{}'s data is {} bytes of JSON; the most is {} (worker_args_max, less the id)",
                dispatch.worker,
                dispatch.data.len(),
                WORKER_ARGS_MAX - 16
            )));
        }
        self.list.push(dispatch);
        Ok(())
    }
}

/// A handle's change to who is signed in (`SessionByte`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Session {
    None,
    SignIn(Id),
    SignOut,
    /// Every cookie of the user issued up to now names nobody.
    Revoke(Id),
    /// A revoke, then this browser signed in as the user.
    RevokeSignIn(Id),
}

impl Session {
    fn encode(self, out: &mut Vec<u8>) {
        let (byte, user) = match self {
            Session::None => (0, None),
            Session::SignIn(user) => (1, Some(user)),
            Session::SignOut => (2, None),
            Session::Revoke(user) => (3, Some(user)),
            Session::RevokeSignIn(user) => (4, Some(user)),
        };
        out.push(byte);
        if user.is_some() {
            out.extend_from_slice(&id_bytes(user));
        }
    }
}

/// What a handle answered, but its render's items.
#[derive(Clone, Debug, PartialEq)]
pub struct Handle<'a> {
    /// A status the build read: its wire name.
    pub status: &'a str,
    pub session: Session,
    /// A refusal that keeps its writes; never beside `ok`.
    pub keep: bool,
    pub writes: Writes<'a>,
    pub dispatches: Dispatches<'a>,
}

/// A handle answer, with the render's items (none when no render ran),
/// each its kind and the bytes the answer carries, taken as they are:
/// an item is checked at the call that writes it.
pub fn handle(
    out: &mut Vec<u8>,
    request_id: u64,
    handle: &Handle<'_>,
    items: &[(ItemKind, &str)],
) -> Result<(), Refusal> {
    assert!(!handle.status.is_empty());
    assert!(!(handle.keep && handle.status == "ok"));
    assert!(items.len() <= ITEMS_MAX);
    result_begin(out, request_id, ResultFlag::Success);
    bytes16(out, handle.status.as_bytes());
    handle.session.encode(out);
    out.push(u8::from(handle.keep));
    let writes = handle.writes.list();
    out.push(u8::try_from(writes.len()).expect("at most writes_max"));
    for write in writes {
        let (kind, count) = match write.rows {
            Rows::Unstated => (0, 0),
            Rows::Exactly(count) => (1, count),
            Rows::Any => (2, 0),
        };
        out.push(kind);
        out.extend_from_slice(&count.to_be_bytes());
    }
    for write in writes {
        statement(out, write.sql, &write.parameters);
    }
    let dispatches = handle.dispatches.list();
    out.push(u8::try_from(dispatches.len()).expect("at most dispatches_per_handle_max"));
    for dispatch in dispatches {
        out.push(u8::try_from(dispatch.worker.len()).expect("checked when dispatched"));
        out.extend_from_slice(dispatch.worker.as_bytes());
        let args = u16::try_from(16 + dispatch.data.len()).expect("checked when dispatched");
        out.extend_from_slice(&args.to_be_bytes());
        out.extend_from_slice(&id_bytes(Some(dispatch.id)));
        out.extend_from_slice(dispatch.data.as_bytes());
    }
    out.push(u8::try_from(items.len()).expect("at most items_max"));
    for (kind, text) in items {
        out.push(*kind as u8);
        let len = u32::try_from(text.len()).expect("at most a page");
        out.extend_from_slice(&len.to_be_bytes());
        out.extend_from_slice(text.as_bytes());
    }
    frame_end(out, "the handle's answer")
}

/// A worker's run that named no action.
pub fn worker_none(out: &mut Vec<u8>, request_id: u64) {
    result_begin(out, request_id, ResultFlag::Success);
    out.extend_from_slice(&0u16.to_be_bytes());
}

/// A worker's run that named an action, with the id and data it gave
/// it: JSON of 2 to `WORKER_RESULT_MAX` bytes.
pub fn worker_named(
    out: &mut Vec<u8>,
    request_id: u64,
    operation: u16,
    id: Option<Id>,
    data: &str,
) -> Result<(), Refusal> {
    assert!(operation != 0);
    assert!(data.len() >= 2);
    assert!(data.starts_with('{') && data.ends_with('}'));
    if data.len() > WORKER_RESULT_MAX {
        return Err(Refusal::limit(format!(
            "the action's data is {} bytes of JSON; the most is {WORKER_RESULT_MAX} \
             (worker_result_max)",
            data.len()
        )));
    }
    result_begin(out, request_id, ResultFlag::Success);
    out.extend_from_slice(&operation.to_be_bytes());
    out.extend_from_slice(&id_bytes(id));
    out.extend_from_slice(data.as_bytes());
    Ok(())
}

/// A worker's run that failed: its class, and its text cut to
/// `WORKER_RESULT_MAX`.
pub fn worker_failure(out: &mut Vec<u8>, request_id: u64, refusal: &Refusal) {
    result_begin(out, request_id, ResultFlag::Failure);
    out.push(refusal.class as u8);
    out.extend_from_slice(text_cut(&refusal.text, WORKER_RESULT_MAX).as_bytes());
}

/// A worker's query: `[tag: QUERY][request_id: u64 BE][query_id: u16 BE]
/// [sql_len: u16 BE][sql][mode][parameter_count][values]`. Its statement
/// was checked at the call (`statement_check`); its values together may
/// still be more than a frame.
pub fn query(
    out: &mut Vec<u8>,
    request_id: u64,
    query_id: u16,
    mode: QueryMode,
    sql: &str,
    parameters: &[Value<'_>],
) -> Result<(), Refusal> {
    out.clear();
    out.push(CallTag::Query as u8);
    out.extend_from_slice(&request_id.to_be_bytes());
    out.extend_from_slice(&query_id.to_be_bytes());
    bytes16(out, sql.as_bytes());
    out.push(mode as u8);
    out.push(u8::try_from(parameters.len()).expect("checked at the call"));
    for parameter in parameters {
        parameter.encode(out);
    }
    frame_end(out, "the query")
}

/// What a process says it is, on the control socket, before any CALL.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Ready {
    pub registry_checksum: u32,
    /// Its process number, as the supervisor gave it.
    pub process: u64,
    pub handlers_fingerprint: u128,
    pub build_digest: u128,
    pub role: ProcessRole,
}

/// `[tag: READY][version: u16 BE][registry_checksum: u32 BE][process:
/// u64 BE][handlers_fingerprint: u128 BE][build_digest: u128 BE][role]`.
pub fn ready(out: &mut Vec<u8>, ready: &Ready) {
    assert!(ready.handlers_fingerprint != 0);
    out.clear();
    out.push(CallTag::Ready as u8);
    out.extend_from_slice(&PROTOCOL_VERSION.to_be_bytes());
    out.extend_from_slice(&ready.registry_checksum.to_be_bytes());
    out.extend_from_slice(&ready.process.to_be_bytes());
    out.extend_from_slice(&ready.handlers_fingerprint.to_be_bytes());
    out.extend_from_slice(&ready.build_digest.to_be_bytes());
    out.push(ready.role as u8);
    assert!(out.len() == READY_FRAME_SIZE);
}
