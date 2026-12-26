//! The CALLs the server sends, decoded exactly: every byte accounted
//! for, every length within what is left, every rule of
//! `operation_context_read` (`protocol.zig`) held. A CALL that is not
//! one the server writes is refused, class `call_unreadable`, and no
//! handler runs (`Unreadable`, with the request id when the header
//! gave one, so that the refusal can be answered).
//!
//! A CALL is `[tag: u8 = CALL][request_id: u64 BE][name_len: u16 BE]
//! [name][args]`. In the request region its name is `route_prefetch`,
//! `handle_render` or `submitted_prefetch` (`Call`); in a worker's, the
//! worker's own (`WorkerCall`), and a worker's query is answered with a
//! QUERY_RESULT (`QueryResult`). The layouts are `sidecar_dispatch.zig`'s
//! builders' and `packages/vectors/frames.json`'s.

use std::num::NonZeroU32;

use crate::failure::Refusal;
use crate::id::Id;
use crate::protocol_generated::{CallTag, RANDOM_SEED_SIZE, WORKER_NAME_MAX};
use crate::rows::RowSet;

/// The longest name of a CALL (`function_name_max` in `protocol.zig`).
pub const FUNCTION_NAME_MAX: usize = 128;

/// A request's method, its byte on the wire `http.Method`'s
/// (`method_vectors.json`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum Method {
    Get = 0,
    Put = 1,
    Post = 2,
    Delete = 3,
}

impl Method {
    pub const ALL: [Method; 4] = [Method::Get, Method::Put, Method::Post, Method::Delete];

    pub const fn from_value(value: u8) -> Option<Method> {
        match value {
            0 => Some(Method::Get),
            1 => Some(Method::Put),
            2 => Some(Method::Post),
            3 => Some(Method::Delete),
            _ => None,
        }
    }

    pub const fn name(self) -> &'static str {
        match self {
            Method::Get => "get",
            Method::Put => "put",
            Method::Post => "post",
            Method::Delete => "delete",
        }
    }
}

/// A cursor over a frame's bytes. Every read that runs past the end
/// refuses the CALL, naming what it was reading.
#[derive(Debug)]
pub(crate) struct Reader<'a> {
    bytes: &'a [u8],
    at: usize,
}

impl<'a> Reader<'a> {
    pub(crate) fn new(bytes: &'a [u8]) -> Reader<'a> {
        Reader { bytes, at: 0 }
    }

    pub(crate) fn left(&self) -> usize {
        self.bytes.len() - self.at
    }

    pub(crate) fn bytes(&mut self, len: usize, what: &str) -> Result<&'a [u8], Refusal> {
        if len > self.left() {
            return Err(Refusal::unreadable(format!(
                "{what}: {len} bytes at byte {} of a frame of {}",
                self.at,
                self.bytes.len()
            )));
        }
        let bytes = &self.bytes[self.at..][..len];
        self.at += len;
        Ok(bytes)
    }

    fn array<const N: usize>(&mut self, what: &str) -> Result<[u8; N], Refusal> {
        Ok(self.bytes(N, what)?.try_into().expect("N bytes"))
    }

    pub(crate) fn u8(&mut self, what: &str) -> Result<u8, Refusal> {
        Ok(self.array::<1>(what)?[0])
    }

    pub(crate) fn u16(&mut self, what: &str) -> Result<u16, Refusal> {
        Ok(u16::from_be_bytes(self.array(what)?))
    }

    pub(crate) fn u32(&mut self, what: &str) -> Result<u32, Refusal> {
        Ok(u32::from_be_bytes(self.array(what)?))
    }

    pub(crate) fn u64(&mut self, what: &str) -> Result<u64, Refusal> {
        Ok(u64::from_be_bytes(self.array(what)?))
    }

    pub(crate) fn u64_le(&mut self, what: &str) -> Result<u64, Refusal> {
        Ok(u64::from_le_bytes(self.array(what)?))
    }

    pub(crate) fn i64_le(&mut self, what: &str) -> Result<i64, Refusal> {
        Ok(i64::from_le_bytes(self.array(what)?))
    }

    /// An id: 16 bytes little-endian, none when zero.
    pub(crate) fn id(&mut self, what: &str) -> Result<Option<Id>, Refusal> {
        Ok(Id::new(u128::from_le_bytes(self.array(what)?)))
    }

    /// `len` bytes of UTF-8. A byte order mark is kept.
    pub(crate) fn text(&mut self, len: usize, what: &str) -> Result<&'a str, Refusal> {
        let bytes = self.bytes(len, what)?;
        std::str::from_utf8(bytes)
            .map_err(|error| Refusal::unreadable(format!("{what} is not UTF-8: {error}")))
    }

    /// A u16 length and that many bytes of UTF-8.
    fn text16(&mut self, what: &str) -> Result<&'a str, Refusal> {
        let len = usize::from(self.u16(what)?);
        self.text(len, what)
    }

    pub(crate) fn end(&self, what: &str) -> Result<(), Refusal> {
        if self.left() == 0 {
            return Ok(());
        }
        Err(Refusal::unreadable(format!(
            "{} bytes after {what}, at byte {} of {}",
            self.left(),
            self.at,
            self.bytes.len()
        )))
    }
}

/// A CALL refused: why, and its request id when its header had one.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Unreadable {
    pub request_id: Option<u64>,
    pub refusal: Refusal,
}

/// The order of dispatch a call from the browser's engine states: the
/// page that called, and the call's place among its calls, from 1.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DispatchOrder {
    pub page: Id,
    pub order: NonZeroU32,
}

/// The operation's context, which every CALL of an operation begins its
/// args with, the same bytes in each (`operation_context_write`):
///
/// ```text
/// [now_ms: u64 BE][visitor: u128 LE][user: u128 LE][seed: 32]
/// [dispatch_page: u128 LE][dispatch_order: u32 BE]
/// ```
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Context {
    /// Milliseconds since the Unix epoch: positive.
    pub now_ms: i64,
    /// Who is asking: none for a cron's run and a submitted operation.
    pub visitor: Option<Id>,
    pub user: Option<Id>,
    /// The operation's randomness: never all zeros.
    pub seed: [u8; RANDOM_SEED_SIZE],
    pub dispatch: Option<DispatchOrder>,
}

/// The bytes of the context (`operation_context_size`).
pub const CONTEXT_SIZE: usize = 8 + 16 + 16 + RANDOM_SEED_SIZE + 16 + 4;

const _: () = assert!(CONTEXT_SIZE == crate::protocol_generated::OPERATION_CONTEXT_SIZE);

impl Context {
    fn read(reader: &mut Reader<'_>) -> Result<Context, Refusal> {
        let now_ms = reader.u64("the context's time")?;
        let visitor = reader.id("the context's visitor")?;
        let user = reader.id("the context's user")?;
        let seed = reader.array::<RANDOM_SEED_SIZE>("the context's seed")?;
        let page = reader.id("the context's page of dispatch")?;
        let order = NonZeroU32::new(reader.u32("the context's order of dispatch")?);
        let refused = |why: &str| Err(Refusal::unreadable(format!("a CALL's context: {why}")));
        let Ok(now_ms) = i64::try_from(now_ms) else {
            return refused("a time past the largest i64");
        };
        if now_ms == 0 {
            return refused("a time of zero");
        }
        if visitor.is_none() && user.is_some() {
            return refused("a user with no visitor");
        }
        if seed == [0; RANDOM_SEED_SIZE] {
            return refused("a seed of zeros: no operation's");
        }
        let dispatch = match (page, order) {
            (None, None) => None,
            (Some(page), Some(order)) => Some(DispatchOrder { page, order }),
            _ => return refused("a page of dispatch and its order: both or neither"),
        };
        if visitor.is_none() && dispatch.is_some() {
            return refused("an order of dispatch with no visitor");
        }
        Ok(Context {
            now_ms,
            visitor,
            user,
            seed,
            dispatch,
        })
    }
}

/// A CALL of the request region.
#[derive(Clone, Debug, PartialEq)]
pub enum Call<'a> {
    RoutePrefetch(RoutePrefetch<'a>),
    HandleRender(HandleRender<'a>),
    SubmittedPrefetch(SubmittedPrefetch<'a>),
}

/// A request's first trip: route it, and declare its prefetch.
///
/// ```text
/// [context][method: u8][target_len: u16 BE][target][body_len: u16 BE][body]
/// ```
#[derive(Clone, Debug, PartialEq)]
pub struct RoutePrefetch<'a> {
    /// A request's: it has a visitor.
    pub context: Context,
    pub method: Method,
    /// The request target, query string included: ASCII, from `/`.
    pub target: &'a str,
    /// UTF-8; a leading byte order mark kept.
    pub body: &'a str,
}

/// The request a handle_render carries on one trip, for its `route`:
///
/// ```text
/// [route_len: u16 BE][method: u8][target: route_len - 1]
/// [parameters_len: u16 BE][parameters]
/// ```
#[derive(Clone, Debug, PartialEq)]
pub struct RouteSection<'a> {
    pub method: Method,
    pub target: &'a str,
    /// What the server gave its own prefetch queries, as it wrote them:
    /// `[query_count: u8]` then per query `[parameter_count: u8]` and its
    /// values. Compared byte for byte, so kept as bytes; read through
    /// once, so that it is known to be that.
    pub parameters: &'a [u8],
}

/// `handle`, and `render` when there is a visitor:
///
/// ```text
/// [context][operation: u16 BE][id: u128 LE][route section, or two
/// zero lengths][body_len: u16 BE][body][row_set_count: u8][row sets]
/// ```
#[derive(Clone, Debug, PartialEq)]
pub struct HandleRender<'a> {
    pub context: Context,
    /// Never root (0).
    pub operation: u16,
    pub id: Option<Id>,
    pub route: Option<RouteSection<'a>>,
    pub body: &'a str,
    pub row_sets: Vec<RowSet<'a>>,
}

/// The first trip of an operation a worker's end submitted: no visitor,
/// no user, its id and data.
///
/// ```text
/// [context][operation: u16 BE][id: u128 LE][body_len: u16 BE][body]
/// ```
#[derive(Clone, Debug, PartialEq)]
pub struct SubmittedPrefetch<'a> {
    pub context: Context,
    pub operation: u16,
    pub id: Option<Id>,
    pub body: &'a str,
}

/// A worker's CALL: `[header, the worker's name][id: u128 LE][body]`.
#[derive(Clone, Debug, PartialEq)]
pub struct WorkerCall<'a> {
    pub request_id: u64,
    pub worker: &'a str,
    pub id: Option<Id>,
    /// The dispatch's data, JSON, the rest of the frame.
    pub body: &'a str,
}

/// The answer to a worker's query:
/// `[tag: QUERY_RESULT][request_id: u64 BE][query_id: u16 BE][row set]`.
#[derive(Clone, Debug, PartialEq)]
pub struct QueryResult<'a> {
    pub request_id: u64,
    pub query_id: u16,
    pub rows: RowSet<'a>,
}

/// A frame's tag and request id, then a CALL's name.
fn header<'a>(reader: &mut Reader<'a>, tag: CallTag) -> Result<u64, Unreadable> {
    let unread = |refusal| Unreadable {
        request_id: None,
        refusal,
    };
    let found = reader.u8("a frame's tag").map_err(unread)?;
    if found != tag as u8 {
        return Err(unread(Refusal::unreadable(format!(
            "a frame of tag {found} where a {} is read",
            tag.name()
        ))));
    }
    reader.u64("a frame's request id").map_err(unread)
}

fn name<'a>(reader: &mut Reader<'a>, max: usize) -> Result<&'a str, Refusal> {
    let len = usize::from(reader.u16("a CALL's name length")?);
    if len == 0 || len > max {
        return Err(Refusal::unreadable(format!(
            "a CALL's name of {len} bytes; it is 1 to {max}"
        )));
    }
    let name = reader.text(len, "a CALL's name")?;
    if !name.is_ascii() {
        return Err(Refusal::unreadable("a CALL's name that is not ASCII"));
    }
    Ok(name)
}

/// A CALL of the request region, read whole.
pub fn call_read(frame: &[u8]) -> Result<(u64, Call<'_>), Unreadable> {
    let mut reader = Reader::new(frame);
    let request_id = header(&mut reader, CallTag::Call)?;
    let unread = |refusal| Unreadable {
        request_id: Some(request_id),
        refusal,
    };
    let call = name(&mut reader, FUNCTION_NAME_MAX)
        .and_then(|name| {
            let context = Context::read(&mut reader)?;
            match name {
                "route_prefetch" => route_prefetch(&mut reader, context).map(Call::RoutePrefetch),
                "handle_render" => handle_render(&mut reader, context).map(Call::HandleRender),
                "submitted_prefetch" => {
                    submitted_prefetch(&mut reader, context).map(Call::SubmittedPrefetch)
                }
                _ => Err(Refusal::unreadable(format!(
                    "a CALL of {name:?}, which is none"
                ))),
            }
        })
        .map_err(unread)?;
    reader.end("the CALL").map_err(unread)?;
    Ok((request_id, call))
}

/// A request target: ASCII (the server refuses any other before a CALL
/// is made), from `/`.
fn target<'a>(reader: &mut Reader<'a>, len: usize) -> Result<&'a str, Refusal> {
    let target = reader.text(len, "a request's target")?;
    if !target.is_ascii() || !target.starts_with('/') {
        return Err(Refusal::unreadable(format!(
            "a request's target that is not ASCII from /: {:?}",
            &target[..target.floor_char_boundary(64)]
        )));
    }
    Ok(target)
}

fn method(reader: &mut Reader<'_>) -> Result<Method, Refusal> {
    let value = reader.u8("a request's method")?;
    Method::from_value(value)
        .ok_or_else(|| Refusal::unreadable(format!("a request's method of {value}")))
}

fn route_prefetch<'a>(
    reader: &mut Reader<'a>,
    context: Context,
) -> Result<RoutePrefetch<'a>, Refusal> {
    if context.visitor.is_none() {
        return Err(Refusal::unreadable(
            "route_prefetch: a request with no visitor",
        ));
    }
    let method = method(reader)?;
    let len = usize::from(reader.u16("a request's target length")?);
    let target = target(reader, len)?;
    let body = reader.text16("a request's body")?;
    Ok(RoutePrefetch {
        context,
        method,
        target,
        body,
    })
}

fn operation(reader: &mut Reader<'_>) -> Result<u16, Refusal> {
    let operation = reader.u16("a CALL's action")?;
    if operation == 0 {
        return Err(Refusal::unreadable(
            "a CALL of the root action, which runs nothing",
        ));
    }
    Ok(operation)
}

fn handle_render<'a>(
    reader: &mut Reader<'a>,
    context: Context,
) -> Result<HandleRender<'a>, Refusal> {
    let operation = operation(reader)?;
    let id = reader.id("a CALL's id")?;
    let route = route_section(reader)?;
    let body = reader.text16("a CALL's body")?;
    let count = reader.u8("a CALL's row set count")?;
    let mut row_sets = Vec::with_capacity(usize::from(count));
    for _ in 0..count {
        row_sets.push(RowSet::read(reader)?);
    }
    Ok(HandleRender {
        context,
        operation,
        id,
        route,
        body,
        row_sets,
    })
}

fn route_section<'a>(reader: &mut Reader<'a>) -> Result<Option<RouteSection<'a>>, Refusal> {
    let route_len = usize::from(reader.u16("a CALL's route length")?);
    if route_len == 0 {
        if reader.u16("a CALL's parameters length")? != 0 {
            return Err(Refusal::unreadable("parameters with no route section"));
        }
        return Ok(None);
    }
    let method = method(reader)?;
    let target = target(reader, route_len - 1)?;
    let parameters_len = usize::from(reader.u16("a CALL's parameters length")?);
    let parameters = reader.bytes(parameters_len, "a CALL's parameters")?;
    parameters_check(parameters)?;
    Ok(Some(RouteSection {
        method,
        target,
        parameters,
    }))
}

/// The server's parameters: `[query_count]` then per query
/// `[parameter_count]` and each value, and nothing after them.
fn parameters_check(parameters: &[u8]) -> Result<(), Refusal> {
    let mut reader = Reader::new(parameters);
    let queries = reader.u8("the parameters' query count")?;
    for _ in 0..queries {
        let count = reader.u8("a query's parameter count")?;
        for _ in 0..count {
            crate::rows::value_skip(&mut reader)?;
        }
    }
    reader.end("the parameters")
}

fn submitted_prefetch<'a>(
    reader: &mut Reader<'a>,
    context: Context,
) -> Result<SubmittedPrefetch<'a>, Refusal> {
    if context.visitor.is_some() {
        return Err(Refusal::unreadable(
            "submitted_prefetch: a CALL that names a visitor",
        ));
    }
    let operation = operation(reader)?;
    let id = reader.id("a CALL's id")?;
    let body = reader.text16("a CALL's body")?;
    Ok(SubmittedPrefetch {
        context,
        operation,
        id,
        body,
    })
}

/// A worker's CALL, read whole.
pub fn worker_call_read<'a>(frame: &'a [u8]) -> Result<WorkerCall<'a>, Unreadable> {
    let mut reader = Reader::new(frame);
    let request_id = header(&mut reader, CallTag::Call)?;
    let read = |reader: &mut Reader<'a>| -> Result<_, Refusal> {
        let worker = name(reader, WORKER_NAME_MAX)?;
        let id = reader.id("a worker's id")?;
        let len = reader.left();
        let body = reader.text(len, "a worker's data")?;
        Ok((worker, id, body))
    };
    let (worker, id, body) = read(&mut reader).map_err(|refusal| Unreadable {
        request_id: Some(request_id),
        refusal,
    })?;
    assert!(reader.left() == 0);
    Ok(WorkerCall {
        request_id,
        worker,
        id,
        body,
    })
}

/// A QUERY_RESULT, read whole.
pub fn query_result_read<'a>(frame: &'a [u8]) -> Result<QueryResult<'a>, Unreadable> {
    let mut reader = Reader::new(frame);
    let request_id = header(&mut reader, CallTag::QueryResult)?;
    let read = |reader: &mut Reader<'a>| -> Result<_, Refusal> {
        let query_id = reader.u16("a QUERY_RESULT's query id")?;
        let rows = RowSet::read(reader)?;
        reader.end("a QUERY_RESULT")?;
        Ok((query_id, rows))
    };
    let (query_id, rows) = read(&mut reader).map_err(|refusal| Unreadable {
        request_id: Some(request_id),
        refusal,
    })?;
    Ok(QueryResult {
        request_id,
        query_id,
        rows,
    })
}
