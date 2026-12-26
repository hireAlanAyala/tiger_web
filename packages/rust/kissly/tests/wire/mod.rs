//! The server's side of the wire, written here apart from the SDK's: the
//! CALLs the server builds (`sidecar_dispatch.zig`'s builders, from what
//! the SDK decoded), and the answers read by the server's rules
//! (`parse_route_result`, `parse_handle_answer` with `items_read` and
//! `item_check`, `parse_worker_result`, `parse_failure` and
//! `json_validate.zig`, through `kissly::json`'s item place, which the
//! vectors hold to the server's verdicts).

#![allow(dead_code)] // Each test crate that holds this module uses a part.

use kissly::call::{Call, Context, HandleRender, RoutePrefetch, SubmittedPrefetch};
use kissly::json::{self, Place, Shape};
use kissly::protocol_generated::{
    CallTag, FAILURE_TEXT_MAX, FailureClass, ITEMS_MAX, ItemKind, PAGE_MAX, QUERIES_MAX, QueryMode,
    ResultFlag, SELECTOR_MAX, SQL_MAX, TypeTag, WORKER_ARGS_MAX, WORKER_NAME_MAX,
    WORKER_RESULT_MAX, WRITES_MAX,
};
use kissly::rows::{Cell, RowSet};
use kissly::{Id, Method};

fn id_le(id: Option<Id>) -> [u8; 16] {
    id.map_or(0, Id::get).to_le_bytes()
}

pub fn context_encode(out: &mut Vec<u8>, context: &Context) {
    out.extend_from_slice(&u64::try_from(context.now_ms).unwrap().to_be_bytes());
    out.extend_from_slice(&id_le(context.visitor));
    out.extend_from_slice(&id_le(context.user));
    out.extend_from_slice(&context.seed);
    out.extend_from_slice(&id_le(context.dispatch.map(|order| order.page)));
    let order = context.dispatch.map_or(0, |order| order.order.get());
    out.extend_from_slice(&order.to_be_bytes());
}

fn bytes16(out: &mut Vec<u8>, bytes: &[u8]) {
    out.extend_from_slice(&u16::try_from(bytes.len()).unwrap().to_be_bytes());
    out.extend_from_slice(bytes);
}

pub fn cell_encode(out: &mut Vec<u8>, cell: Cell<'_>) {
    match cell {
        Cell::Null => out.push(TypeTag::Null as u8),
        Cell::Integer(value) => {
            out.push(TypeTag::Integer as u8);
            out.extend_from_slice(&value.to_le_bytes());
        }
        Cell::Float(value) => {
            out.push(TypeTag::Float as u8);
            out.extend_from_slice(&value.to_bits().to_le_bytes());
        }
        Cell::Text(bytes) => {
            out.push(TypeTag::Text as u8);
            bytes16(out, bytes);
        }
        Cell::Blob(bytes) => {
            out.push(TypeTag::Blob as u8);
            bytes16(out, bytes);
        }
    }
}

pub fn row_set_encode(out: &mut Vec<u8>, rows: &RowSet<'_>) {
    let columns = rows.columns();
    out.extend_from_slice(&u16::try_from(columns.len()).unwrap().to_be_bytes());
    for column in columns {
        bytes16(out, column.as_bytes());
    }
    out.extend_from_slice(&u32::try_from(rows.len()).unwrap().to_be_bytes());
    for index in 0..rows.len() {
        for cell in rows.row(index) {
            cell_encode(out, *cell);
        }
    }
}

fn header(out: &mut Vec<u8>, tag: CallTag, request_id: u64) {
    out.push(tag as u8);
    out.extend_from_slice(&request_id.to_be_bytes());
}

/// The CALL the server builds for what the SDK decoded.
pub fn call_encode(request_id: u64, call: &Call<'_>) -> Vec<u8> {
    let mut out = Vec::new();
    header(&mut out, CallTag::Call, request_id);
    let name = match call {
        Call::RoutePrefetch(_) => "route_prefetch",
        Call::HandleRender(_) => "handle_render",
        Call::SubmittedPrefetch(_) => "submitted_prefetch",
    };
    bytes16(&mut out, name.as_bytes());
    match call {
        Call::RoutePrefetch(call) => route_prefetch_encode(&mut out, call),
        Call::HandleRender(call) => handle_render_encode(&mut out, call),
        Call::SubmittedPrefetch(call) => submitted_prefetch_encode(&mut out, call),
    }
    out
}

fn route_prefetch_encode(out: &mut Vec<u8>, call: &RoutePrefetch<'_>) {
    context_encode(out, &call.context);
    out.push(call.method as u8);
    bytes16(out, call.target.as_bytes());
    bytes16(out, call.body.as_bytes());
}

fn handle_render_encode(out: &mut Vec<u8>, call: &HandleRender<'_>) {
    context_encode(out, &call.context);
    out.extend_from_slice(&call.operation.to_be_bytes());
    out.extend_from_slice(&id_le(call.id));
    match &call.route {
        None => out.extend_from_slice(&[0, 0, 0, 0]),
        Some(route) => {
            let route_len = u16::try_from(1 + route.target.len()).unwrap();
            out.extend_from_slice(&route_len.to_be_bytes());
            out.push(route.method as u8);
            out.extend_from_slice(route.target.as_bytes());
            bytes16(out, route.parameters);
        }
    }
    bytes16(out, call.body.as_bytes());
    out.push(u8::try_from(call.row_sets.len()).unwrap());
    for rows in &call.row_sets {
        row_set_encode(out, rows);
    }
}

fn submitted_prefetch_encode(out: &mut Vec<u8>, call: &SubmittedPrefetch<'_>) {
    context_encode(out, &call.context);
    out.extend_from_slice(&call.operation.to_be_bytes());
    out.extend_from_slice(&id_le(call.id));
    bytes16(out, call.body.as_bytes());
}

pub fn worker_call_encode(request_id: u64, worker: &str, id: Option<Id>, body: &str) -> Vec<u8> {
    let mut out = Vec::new();
    header(&mut out, CallTag::Call, request_id);
    bytes16(&mut out, worker.as_bytes());
    out.extend_from_slice(&id_le(id));
    out.extend_from_slice(body.as_bytes());
    out
}

pub fn query_result_encode(request_id: u64, query_id: u16, rows: &RowSet<'_>) -> Vec<u8> {
    let mut out = Vec::new();
    header(&mut out, CallTag::QueryResult, request_id);
    out.extend_from_slice(&query_id.to_be_bytes());
    row_set_encode(&mut out, rows);
    out
}

/// The server's rules on a context (`operation_context_read`).
pub fn context_valid(context: &Context) -> bool {
    context.now_ms > 0
        && (context.visitor.is_some() || context.user.is_none())
        && context.seed != [0; 32]
        && (context.visitor.is_some() || context.dispatch.is_none())
}

pub fn method_valid(method: Method) -> bool {
    Method::from_value(method as u8) == Some(method)
}

// --- The answers, read by the server's rules ---

/// A cursor that answers `None` past the end, as the server's readers.
pub struct Bytes<'a> {
    pub bytes: &'a [u8],
    pub at: usize,
}

impl<'a> Bytes<'a> {
    pub fn new(bytes: &'a [u8]) -> Bytes<'a> {
        Bytes { bytes, at: 0 }
    }

    pub fn take(&mut self, len: usize) -> Option<&'a [u8]> {
        if self.bytes.len() - self.at < len {
            return None;
        }
        let taken = &self.bytes[self.at..][..len];
        self.at += len;
        Some(taken)
    }

    pub fn u8(&mut self) -> Option<u8> {
        Some(self.take(1)?[0])
    }

    pub fn u16(&mut self) -> Option<u16> {
        Some(u16::from_be_bytes(self.take(2)?.try_into().unwrap()))
    }

    pub fn u32(&mut self) -> Option<u32> {
        Some(u32::from_be_bytes(self.take(4)?.try_into().unwrap()))
    }

    pub fn u64(&mut self) -> Option<u64> {
        Some(u64::from_be_bytes(self.take(8)?.try_into().unwrap()))
    }

    pub fn u128_le(&mut self) -> Option<u128> {
        Some(u128::from_le_bytes(self.take(16)?.try_into().unwrap()))
    }

    pub fn done(&self) -> bool {
        self.at == self.bytes.len()
    }
}

/// A parameter as the server reads one: its tag, and its bytes.
#[derive(Clone, Debug, PartialEq)]
pub enum Param {
    Null,
    Integer(i64),
    /// Its bits.
    Float(u64),
    Text(Vec<u8>),
    Blob(Vec<u8>),
}

fn param_read(bytes: &mut Bytes<'_>) -> Option<Param> {
    Some(match TypeTag::from_value(bytes.u8()?)? {
        TypeTag::Null => Param::Null,
        TypeTag::Integer => Param::Integer(i64::from_le_bytes(bytes.take(8)?.try_into().ok()?)),
        TypeTag::Float => Param::Float(u64::from_le_bytes(bytes.take(8)?.try_into().ok()?)),
        TypeTag::Text => {
            let len = usize::from(bytes.u16()?);
            Param::Text(bytes.take(len)?.to_vec())
        }
        TypeTag::Blob => {
            let len = usize::from(bytes.u16()?);
            Param::Blob(bytes.take(len)?.to_vec())
        }
    })
}

#[derive(Clone, Debug, PartialEq)]
pub struct Statement {
    pub sql: Vec<u8>,
    pub params: Vec<Param>,
}

fn statement_read(bytes: &mut Bytes<'_>) -> Option<Statement> {
    let sql_len = usize::from(bytes.u16()?);
    if sql_len == 0 || sql_len > SQL_MAX {
        return None;
    }
    let sql = bytes.take(sql_len)?.to_vec();
    let count = bytes.u8()?;
    let mut params = Vec::new();
    for _ in 0..count {
        params.push(param_read(bytes)?);
    }
    Some(Statement { sql, params })
}

/// A RESULT's request id, flag and data.
pub fn result_read(frame: &[u8]) -> Option<(u64, ResultFlag, &[u8])> {
    let mut bytes = Bytes::new(frame);
    if bytes.u8()? != CallTag::Result as u8 {
        return None;
    }
    let request_id = bytes.u64()?;
    let flag = ResultFlag::from_value(bytes.u8()?)?;
    Some((request_id, flag, &frame[bytes.at..]))
}

#[derive(Clone, Debug, PartialEq)]
pub struct DeclarationsRead {
    pub queries: Vec<(QueryMode, Statement)>,
    pub keys: Vec<(Vec<u8>, QueryMode)>,
}

/// `[query_count]` queries, `[key_count]` keys: one key per query, of
/// its mode (`declarations_check`).
pub fn declarations_read(bytes: &mut Bytes<'_>) -> Option<DeclarationsRead> {
    let count = usize::from(bytes.u8()?);
    if count > QUERIES_MAX {
        return None;
    }
    let mut queries = Vec::new();
    for _ in 0..count {
        let mode = QueryMode::from_value(bytes.u8()?)?;
        queries.push((mode, statement_read(bytes)?));
    }
    if usize::from(bytes.u8()?) != count {
        return None;
    }
    let mut keys = Vec::new();
    for (mode, _) in &queries {
        let len = usize::from(bytes.u8()?);
        let key = bytes.take(len)?.to_vec();
        let key_mode = QueryMode::from_value(bytes.u8()?)?;
        if len == 0 || key_mode != *mode {
            return None;
        }
        keys.push((key, key_mode));
    }
    Some(DeclarationsRead { queries, keys })
}

#[derive(Clone, Debug, PartialEq)]
pub struct RouteResultRead {
    pub operation: u16,
    pub id: u128,
    pub data: Vec<u8>,
    pub declarations: DeclarationsRead,
}

pub fn route_result_read(data: &[u8]) -> Option<RouteResultRead> {
    let mut bytes = Bytes::new(data);
    let operation = bytes.u16()?;
    let id = bytes.u128_le()?;
    let len = usize::from(bytes.u16()?);
    let body = bytes.take(len)?.to_vec();
    // Route data is one object (B2).
    let document = json::read(&body, Place::Data).ok()?;
    if document.root().kind() != json::Kind::Object || operation == 0 {
        return None;
    }
    let declarations = declarations_read(&mut bytes)?;
    bytes.done().then_some(RouteResultRead {
        operation,
        id,
        data: body,
        declarations,
    })
}

#[derive(Clone, Debug, PartialEq)]
pub struct HandleRead {
    pub status: Vec<u8>,
    pub session: u8,
    pub user: u128,
    pub keep: bool,
    pub rows: Vec<(u8, u32)>,
    pub writes: Vec<Statement>,
    pub dispatches: Vec<DispatchRead>,
    pub items: Vec<(ItemKind, Vec<u8>)>,
}

pub fn handle_read(data: &[u8]) -> Option<HandleRead> {
    let mut bytes = Bytes::new(data);
    let status_len = usize::from(bytes.u16()?);
    let status = bytes.take(status_len)?.to_vec();
    let session = bytes.u8()?;
    let user = match session {
        0 | 2 => 0,
        1 | 3 | 4 => bytes.u128_le().filter(|user| *user != 0)?,
        _ => return None,
    };
    let keep = match bytes.u8()? {
        0 => false,
        1 => true,
        _ => return None,
    };
    let write_count = usize::from(bytes.u8()?);
    if write_count > WRITES_MAX {
        return None;
    }
    let mut rows = Vec::new();
    for _ in 0..write_count {
        let (kind, count) = (bytes.u8()?, bytes.u32()?);
        if kind > 2 || (kind != 1 && count != 0) {
            return None;
        }
        rows.push((kind, count));
    }
    let mut writes = Vec::new();
    for _ in 0..write_count {
        writes.push(statement_read(&mut bytes)?);
    }
    let dispatches = dispatches_read(&mut bytes)?;
    let items = items_read(&mut bytes)?;
    Some(HandleRead {
        status,
        session,
        user,
        keep,
        rows,
        writes,
        dispatches,
        items,
    })
}

/// A dispatch: the worker's name, the id, the data.
pub type DispatchRead = (Vec<u8>, u128, Vec<u8>);

fn dispatches_read(bytes: &mut Bytes<'_>) -> Option<Vec<DispatchRead>> {
    let count = bytes.u8()?;
    if usize::from(count) > kissly::protocol_generated::DISPATCHES_PER_HANDLE_MAX {
        return None;
    }
    let mut dispatches = Vec::new();
    for _ in 0..count {
        let name_len = usize::from(bytes.u8()?);
        if name_len == 0 || name_len > WORKER_NAME_MAX {
            return None;
        }
        let name = bytes.take(name_len)?.to_vec();
        let args = usize::from(bytes.u16()?);
        if !(16..=WORKER_ARGS_MAX).contains(&args) {
            return None;
        }
        let id = bytes.u128_le()?;
        let body = bytes.take(args - 16)?.to_vec();
        json::read(&body, Place::Data).ok()?;
        dispatches.push((name, id, body));
    }
    Some(dispatches)
}

fn items_read(bytes: &mut Bytes<'_>) -> Option<Vec<(ItemKind, Vec<u8>)>> {
    let count = usize::from(bytes.u8()?);
    if count > ITEMS_MAX {
        return None;
    }
    let mut items = Vec::new();
    let mut page = 0;
    for _ in 0..count {
        let kind = ItemKind::from_value(bytes.u8()?)?;
        let len = bytes.u32()? as usize;
        let item = bytes.take(len)?;
        page += item_check(kind, item)?;
        if page > PAGE_MAX as usize {
            return None;
        }
        items.push((kind, item.to_vec()));
    }
    bytes.done().then_some(items)
}

fn places(kind: ItemKind) -> bool {
    matches!(
        kind,
        ItemKind::Append | ItemKind::Prepend | ItemKind::Before | ItemKind::After
    )
}

/// `item_check` and `selector_length`: the item's bytes of markup, or
/// none when the server refuses it.
pub fn item_check(kind: ItemKind, bytes: &[u8]) -> Option<usize> {
    std::str::from_utf8(bytes).ok()?;
    let start = if places(kind) || kind == ItemKind::Remove {
        let len = bytes
            .iter()
            .take_while(|byte| **byte >= 0x20 && **byte != 0x7f)
            .count();
        let ended = if places(kind) {
            bytes.get(len) == Some(&b'\n')
        } else {
            len == bytes.len()
        };
        if !ended || len == 0 || len > SELECTOR_MAX {
            return None;
        }
        if places(kind) { len + 1 } else { bytes.len() }
    } else {
        0
    };
    for &byte in &bytes[start..] {
        let control = byte < 0x20 || byte == 0x7f;
        let allowed = match kind {
            ItemKind::Js | ItemKind::Signals => !control && byte != b'<',
            _ => !control || matches!(byte, b'\t' | b'\n' | b'\r'),
        };
        if !allowed {
            return None;
        }
    }
    match kind {
        ItemKind::Js => json::read(bytes, Place::Item(Shape::Js)).ok().map(|_| 0),
        ItemKind::Signals => json::read(bytes, Place::Item(Shape::Signals))
            .ok()
            .map(|_| 0),
        ItemKind::Remove => Some(0),
        _ => Some(bytes.len() - start),
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum WorkerResultRead {
    None,
    Named {
        operation: u16,
        id: u128,
        data: Vec<u8>,
    },
    Failed {
        class: FailureClass,
        text: Vec<u8>,
    },
}

/// `parse_worker_result`.
pub fn worker_result_read(flag: ResultFlag, data: &[u8]) -> Option<WorkerResultRead> {
    let mut bytes = Bytes::new(data);
    match flag {
        ResultFlag::Failure => {
            let class = FailureClass::from_value(bytes.u8()?)?;
            let text = &data[1..];
            (text.len() <= WORKER_RESULT_MAX).then(|| WorkerResultRead::Failed {
                class,
                text: text.to_vec(),
            })
        }
        ResultFlag::Success => {
            let operation = bytes.u16()?;
            if operation == 0 {
                return bytes.done().then_some(WorkerResultRead::None);
            }
            let id = bytes.u128_le()?;
            let rest = &data[bytes.at..];
            let fits = (2..=WORKER_RESULT_MAX).contains(&rest.len());
            (fits && json::read(rest, Place::Data).is_ok()).then(|| WorkerResultRead::Named {
                operation,
                id,
                data: rest.to_vec(),
            })
        }
        ResultFlag::RouteDeclined | ResultFlag::Rerouted => None,
    }
}

/// `parse_failure`: the class, and the text, of which the server reads
/// `FAILURE_TEXT_MAX` bytes.
pub fn failure_read(data: &[u8]) -> Option<(FailureClass, &[u8])> {
    let class = FailureClass::from_value(*data.first()?)?;
    Some((class, &data[1..]))
}

pub const FAILURE_TEXT_READ: usize = FAILURE_TEXT_MAX;
