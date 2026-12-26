//! Every frame of `packages/vectors/frames.json`, which the server's own
//! builders wrote: each the server sends, decoded by the SDK, its fields
//! the vector's and built again to the same bytes; each a process sends,
//! encoded by the SDK from the vector's fields, byte for byte (a `js`
//! item, which the SDK writes in its one canonical form, equal as JSON
//! and read by the server's rules), and read back by the server's rules.
//! Also `row_sets.bin`, every cell of it.

mod json;
mod wire;

use std::collections::BTreeMap;

use json::{Json, vector};
use kissly::answer::{
    self, Declarations, Declared, Dispatch, Dispatches, Handle, Ready, Routed, Rows, Session,
    Write, Writes,
};
use kissly::call::{self, Call};
use kissly::failure::Refusal;
use kissly::html::Html;
use kissly::items::{Js, Page, Place, Signals};
use kissly::protocol_generated::{FailureClass, ItemKind, ProcessRole, QueryMode, ResultFlag};
use kissly::rows::{Cell, CellType};
use kissly::value::Value;
use kissly::{Id, Method};

/// A frame's fields by name.
struct Fields {
    name: String,
    bytes: Vec<u8>,
    fields: BTreeMap<String, Json>,
}

impl Fields {
    fn of(frame: Json) -> Fields {
        let mut fields = BTreeMap::new();
        for field in frame.get("fields").items() {
            fields.insert(field.get("name").str().to_owned(), field);
        }
        Fields {
            name: frame.get("name").str().to_owned(),
            bytes: frame.get("hex").hex(),
            fields,
        }
    }

    fn has(&self, name: &str) -> bool {
        self.fields.contains_key(name)
    }

    fn field(&self, name: &str) -> Json {
        *self
            .fields
            .get(name)
            .unwrap_or_else(|| panic!("{}: no field {name}", self.name))
    }

    fn int(&self, name: &str) -> u128 {
        self.field(name).get("value").u128()
    }

    fn i64(&self, name: &str) -> i64 {
        self.field(name).get("value").str().parse().expect("an i64")
    }

    /// A u128 written as 32 hex digits of the number.
    fn u128(&self, name: &str) -> u128 {
        u128::from_str_radix(self.field(name).get("value").str(), 16).expect("hex")
    }

    fn id(&self, name: &str) -> Option<Id> {
        Id::new(self.u128(name))
    }

    fn bytes(&self, name: &str) -> Vec<u8> {
        self.field(name).get("value").hex()
    }

    fn text(&self, name: &str) -> String {
        String::from_utf8(self.bytes(name)).expect("UTF-8")
    }

    /// The parameters of `prefix` (`...queries[0]`), its `parameter_count`
    /// of them.
    fn parameters(&self, prefix: &str) -> Vec<Value<'static>> {
        let count = self.int(&format!("{prefix}.parameter_count"));
        (0..count)
            .map(|index| self.parameter(&format!("{prefix}.parameters[{index}]")))
            .collect()
    }

    fn parameter(&self, prefix: &str) -> Value<'static> {
        let tag = self.int(&format!("{prefix}.tag"));
        let field = |kind: &str| format!("{prefix}.{kind}");
        match tag {
            1 => Value::Integer(self.i64(&field("integer"))),
            2 => {
                let bits = u64::from_str_radix(self.field(&field("float")).get("value").str(), 16);
                Value::Float(f64::from_bits(bits.expect("hex")))
            }
            3 => Value::Text(self.text(&field("text")).into()),
            4 => Value::Blob(self.bytes(&field("blob")).into()),
            5 => Value::Null,
            _ => panic!("{}: a parameter of tag {tag}", self.name),
        }
    }
}

fn frames() -> Vec<Fields> {
    let frames = vector("frames.json");
    assert!(frames.get("protocol_version").u128() == 26);
    frames
        .get("frames")
        .items()
        .into_iter()
        .map(Fields::of)
        .collect()
}

fn from(frame: &Fields, side: &str, over: &str) -> bool {
    let vectors = vector("frames.json").get("frames").items();
    let found = vectors
        .iter()
        .find(|each| each.get("name").str() == frame.name);
    let found = found.expect("the frame");
    found.get("from").str() == side && found.get("over").str() == over
}

#[test]
fn every_frame_is_checked() {
    let frames = frames();
    let mut checked = 0;
    for frame in &frames {
        if from(frame, "server", "requests") {
            server_request(frame);
        } else if from(frame, "server", "workers") {
            server_worker(frame);
        } else {
            process_frame(frame);
        }
        checked += 1;
    }
    assert!(checked == frames.len());
    assert!(checked == 26);
}

fn context_check(frame: &Fields, prefix: &str, context: &call::Context) {
    let field = |name: &str| format!("{prefix}.context.{name}");
    assert!(context.now_ms == frame.i64_or_int(&field("now_ms")));
    assert!(context.visitor == frame.id(&field("visitor")));
    assert!(context.user == frame.id(&field("user")));
    assert!(context.seed[..] == frame.bytes(&field("seed")));
    let page = context.dispatch.map(|order| order.page);
    assert!(page == frame.id(&field("dispatch_page")));
    let order = context.dispatch.map_or(0, |order| order.order.get());
    assert!(u128::from(order) == frame.int(&field("dispatch_order")));
}

impl Fields {
    fn i64_or_int(&self, name: &str) -> i64 {
        i64::try_from(self.int(name)).expect("an i64")
    }
}

fn server_request(frame: &Fields) {
    let (request_id, call) = call::call_read(&frame.bytes)
        .unwrap_or_else(|unread| panic!("{}: {:?}", frame.name, unread.refusal));
    assert!(u128::from(request_id) == frame.int("request_id"));
    assert!(
        wire::call_encode(request_id, &call) == frame.bytes,
        "{}",
        frame.name
    );
    match &call {
        Call::RoutePrefetch(call) => {
            context_check(frame, "route_prefetch", &call.context);
            let method = u8::try_from(frame.int("route_prefetch.method")).unwrap();
            assert!(call.method == Method::from_value(method).unwrap());
            assert!(call.target == frame.text("route_prefetch.path"));
            assert!(call.body == frame.text("route_prefetch.body"));
        }
        Call::HandleRender(call) => handle_render_check(frame, call),
        Call::SubmittedPrefetch(call) => {
            context_check(frame, "submitted_prefetch", &call.context);
            assert!(u128::from(call.operation) == frame.int("submitted_prefetch.operation"));
            assert!(call.id == frame.id("submitted_prefetch.id"));
            assert!(call.body == frame.text("submitted_prefetch.body"));
        }
    }
}

fn handle_render_check(frame: &Fields, call: &call::HandleRender<'_>) {
    context_check(frame, "handle_render", &call.context);
    assert!(u128::from(call.operation) == frame.int("handle_render.operation"));
    assert!(call.id == frame.id("handle_render.id"));
    let route_len = frame.int("handle_render.route_length");
    assert!(call.route.is_some() == (route_len > 0));
    if let Some(route) = &call.route {
        let method = u8::try_from(frame.int("handle_render.method")).unwrap();
        assert!(route.method == Method::from_value(method).unwrap());
        assert!(route.target == frame.text("handle_render.path"));
        let length = frame.int("handle_render.parameters_length");
        assert!(route.parameters.len() as u128 == length);
    }
    assert!(call.body == frame.text("handle_render.body"));
    let count = frame.int("handle_render.row_set_count");
    assert!(call.row_sets.len() as u128 == count);
    for (set, rows) in call.row_sets.iter().enumerate() {
        rows_check(frame, &format!("handle_render.row_sets[{set}]"), rows);
    }
}

fn rows_check(frame: &Fields, prefix: &str, rows: &kissly::rows::RowSet<'_>) {
    let columns = frame.int(&format!("{prefix}.column_count"));
    assert!(rows.columns().len() as u128 == columns);
    for (index, column) in rows.columns().iter().enumerate() {
        assert!(*column == frame.text(&format!("{prefix}.columns[{index}].name")));
    }
    assert!(rows.len() as u128 == frame.int(&format!("{prefix}.row_count")));
    for row in 0..rows.len() {
        for (column, cell) in rows.row(row).iter().enumerate() {
            let at = format!("{prefix}.rows[{row}].cells[{column}]");
            let expected = frame.parameter(&at);
            let cell_value = match *cell {
                Cell::Null => Value::Null,
                Cell::Integer(value) => Value::Integer(value),
                Cell::Float(value) => Value::Float(value),
                Cell::Text(bytes) => Value::Text(String::from_utf8(bytes.to_vec()).unwrap().into()),
                Cell::Blob(bytes) => Value::Blob(bytes.to_vec().into()),
            };
            let same = match (&cell_value, &expected) {
                (Value::Float(a), Value::Float(b)) => a.to_bits() == b.to_bits(),
                _ => cell_value == expected,
            };
            assert!(same, "{at}");
        }
    }
}

fn server_worker(frame: &Fields) {
    if frame.int("tag") == 19 {
        let result = call::query_result_read(&frame.bytes).expect("a QUERY_RESULT");
        assert!(u128::from(result.request_id) == frame.int("request_id"));
        assert!(u128::from(result.query_id) == frame.int("query_result.query_id"));
        rows_check(frame, "query_result", &result.rows);
        let again = wire::query_result_encode(result.request_id, result.query_id, &result.rows);
        assert!(again == frame.bytes);
        let mut cells = result.rows.one().unwrap().unwrap();
        assert!(cells.cell::<i64>("inventory").unwrap() == 7);
        assert!(cells.cell::<Id>("id").unwrap().to_string() == "8f2c1b0a99e14d3f8a7b6c5d4e3f2a1b");
        cells.finish().unwrap();
        return;
    }
    let worker = call::worker_call_read(&frame.bytes).expect("a worker's CALL");
    assert!(worker.worker == frame.text("name"));
    assert!(worker.id == frame.id("worker.id"));
    assert!(worker.body == frame.text("worker.body"));
    let again = wire::worker_call_encode(worker.request_id, worker.worker, worker.id, worker.body);
    assert!(again == frame.bytes);
}

fn process_frame(frame: &Fields) {
    let tag = frame.int("tag");
    let mut out = Vec::new();
    if tag == 32 {
        let role = u8::try_from(frame.int("ready.role")).unwrap();
        answer::ready(
            &mut out,
            &Ready {
                registry_checksum: u32::try_from(frame.int("ready.registry_checksum")).unwrap(),
                process: u64::try_from(frame.int("ready.process")).unwrap(),
                handlers_fingerprint: frame.u128("ready.handlers_fingerprint"),
                build_digest: frame.u128("ready.build_digest"),
                role: ProcessRole::from_value(role).unwrap(),
            },
        );
        assert!(out == frame.bytes, "{}", frame.name);
        assert!(
            u128::from(kissly::protocol_generated::PROTOCOL_VERSION) == frame.int("ready.version")
        );
        return;
    }
    if tag == 18 {
        let mode = QueryMode::from_value(u8::try_from(frame.int("query.mode")).unwrap()).unwrap();
        let parameters = frame.parameters("query");
        let request_id = u64::try_from(frame.int("request_id")).unwrap();
        let query_id = u16::try_from(frame.int("query.query_id")).unwrap();
        let sql = frame.text("query.sql");
        answer::query(&mut out, request_id, query_id, mode, &sql, &parameters).unwrap();
        assert!(out == frame.bytes, "{}", frame.name);
        return;
    }
    assert!(tag == 17);
    result_frame(frame);
}

fn result_frame(frame: &Fields) {
    let request_id = u64::try_from(frame.int("request_id")).unwrap();
    let flag = ResultFlag::from_value(u8::try_from(frame.int("flag")).unwrap()).unwrap();
    let workers = from(frame, "process", "workers");
    let mut out = Vec::new();
    match flag {
        ResultFlag::Failure => {
            let class = u8::try_from(frame.int("failure.class")).unwrap();
            let refusal = Refusal {
                class: FailureClass::from_value(class).unwrap(),
                text: frame.text("failure.text"),
            };
            if workers {
                answer::worker_failure(&mut out, request_id, &refusal);
            } else {
                answer::failure(&mut out, request_id, &refusal);
            }
        }
        ResultFlag::RouteDeclined => answer::route_declined(&mut out, request_id),
        ResultFlag::Success | ResultFlag::Rerouted if workers => {
            worker_result(frame, &mut out, request_id);
        }
        ResultFlag::Success | ResultFlag::Rerouted => {
            if frame.has("handle.status") {
                return handle_frame(frame, request_id);
            }
            if frame.has("route_result.operation") {
                route_result_frame(frame, &mut out, request_id, flag);
            } else {
                let declarations = declarations_of(frame, "declarations");
                answer::declarations(&mut out, request_id, &declarations).unwrap();
            }
        }
    }
    assert!(out == frame.bytes, "{}", frame.name);
    answer_read_back(frame, &out, workers);
}

fn worker_result(frame: &Fields, out: &mut Vec<u8>, request_id: u64) {
    let operation = u16::try_from(frame.int("worker_result.operation")).unwrap();
    if operation == 0 {
        answer::worker_none(out, request_id);
        return;
    }
    let data = frame.text("worker_result.data");
    let id = frame.id("worker_result.id");
    answer::worker_named(out, request_id, operation, id, &data).unwrap();
}

fn declarations_of(frame: &Fields, prefix: &str) -> Declarations<'static> {
    let mut declarations = Declarations::new();
    let count = frame.int(&format!("{prefix}.query_count"));
    assert!(frame.int(&format!("{prefix}.key_count")) == count);
    for index in 0..count {
        let query = format!("{prefix}.queries[{index}]");
        let key = format!("{prefix}.keys[{index}]");
        let mode = u8::try_from(frame.int(&format!("{query}.mode"))).unwrap();
        assert!(frame.int(&format!("{key}.mode")) == u128::from(mode));
        let declared = Declared {
            key: frame.text(&format!("{key}.key")).leak(),
            mode: QueryMode::from_value(mode).unwrap(),
            sql: frame.text(&format!("{query}.sql")).leak(),
            parameters: frame.parameters(&query),
        };
        declarations.push(declared).unwrap();
    }
    declarations
}

fn route_result_frame(frame: &Fields, out: &mut Vec<u8>, request_id: u64, flag: ResultFlag) {
    let data = frame.text("route_result.body");
    let routed = Routed {
        operation: u16::try_from(frame.int("route_result.operation")).unwrap(),
        id: frame.id("route_result.id"),
        data: &data,
    };
    let declarations = declarations_of(frame, "route_result.declarations");
    let rerouted = flag == ResultFlag::Rerouted;
    answer::route_result(out, request_id, rerouted, &routed, &declarations, 4096).unwrap();
}

fn session_of(frame: &Fields) -> Session {
    let user = || frame.id("handle.session_user").expect("a user");
    match frame.int("handle.session") {
        0 => Session::None,
        1 => Session::SignIn(user()),
        2 => Session::SignOut,
        3 => Session::Revoke(user()),
        4 => Session::RevokeSignIn(user()),
        other => panic!("session {other}"),
    }
}

fn writes_of(frame: &Fields) -> Writes<'static> {
    let mut writes = Writes::new();
    for index in 0..frame.int("handle.write_count") {
        let prefix = format!("handle.writes[{index}]");
        let sql = frame.text(&format!("{prefix}.sql")).leak();
        let write: &mut Write<'_> = writes.push(sql, frame.parameters(&prefix)).unwrap();
        let rows = format!("handle.rows[{index}]");
        let count = u32::try_from(frame.int(&format!("{rows}.count"))).unwrap();
        write.rows = match frame.int(&format!("{rows}.kind")) {
            0 => Rows::Unstated,
            1 => Rows::Exactly(count),
            2 => Rows::Any,
            other => panic!("rows kind {other}"),
        };
    }
    writes
}

fn dispatches_of(frame: &Fields) -> Dispatches<'static> {
    let mut dispatches = Dispatches::new(false);
    for index in 0..frame.int("handle.dispatch_count") {
        let prefix = format!("handle.dispatches[{index}]");
        let dispatch = Dispatch {
            worker: frame.text(&format!("{prefix}.name")).leak(),
            id: frame.id(&format!("{prefix}.id")).expect("an id"),
            data: frame.text(&format!("{prefix}.body")),
        };
        dispatches.push(dispatch).unwrap();
    }
    dispatches
}

/// The page the SDK writes for the frame's items, each through the call
/// a render makes.
fn page_of(frame: &Fields) -> Page {
    let mut page = Page::new();
    for index in 0..frame.int("handle.item_count") {
        let prefix = format!("handle.items[{index}]");
        let kind =
            ItemKind::from_value(u8::try_from(frame.int(&format!("{prefix}.kind"))).unwrap());
        let text = frame.text(&format!("{prefix}.bytes"));
        let placed = |place: Place| {
            let (selector, markup) = text.split_once('\n').expect("a selector's line");
            (place, selector.to_owned(), Html::trusted(markup))
        };
        let written = match kind.expect("a kind") {
            ItemKind::Html => page.html(Html::trusted(text.clone())),
            ItemKind::Append => placed_write(&mut page, placed(Place::Append)),
            ItemKind::Prepend => placed_write(&mut page, placed(Place::Prepend)),
            ItemKind::Before => placed_write(&mut page, placed(Place::Before)),
            ItemKind::After => placed_write(&mut page, placed(Place::After)),
            ItemKind::Remove => page.remove(&text),
            ItemKind::Signals => page.signals(signals_of(&text)),
            ItemKind::Js => page.run(js_of(&text)),
        };
        written.unwrap();
    }
    page
}

fn placed_write(
    page: &mut Page,
    (place, selector, markup): (Place, String, Html),
) -> Result<(), Refusal> {
    page.html_at(place, &selector, markup)
}

fn signals_of(text: &str) -> Signals {
    let document = kissly::json::read(text.as_bytes(), kissly::json::Place::Data).unwrap();
    let mut signals = Signals::new();
    for (name, value) in document.root().members().unwrap() {
        let name = name.str().unwrap();
        signals = if let Some(flag) = value.bool() {
            signals.bool(name, flag)
        } else if let Some(integer) = value.i64() {
            signals.int(name, integer)
        } else if let Some(text) = value.str() {
            signals.text(name, text)
        } else {
            signals.float(name, value.f64().unwrap())
        };
    }
    signals
}

fn js_of(text: &str) -> Js {
    let document = kissly::json::read(text.as_bytes(), kissly::json::Place::Data).unwrap();
    let root = document.root();
    let mut js = Js::new(root.text("code").unwrap());
    for (name, value) in root.get("values").unwrap().members().unwrap() {
        js = js.json(name.str().unwrap(), value);
    }
    js
}

fn handle_frame(frame: &Fields, request_id: u64) {
    let status = frame.text("handle.status");
    let handle = Handle {
        status: &status,
        session: session_of(frame),
        keep: frame.int("handle.keep") == 1,
        writes: writes_of(frame),
        dispatches: dispatches_of(frame),
    };
    // No item: no render ran (a cron's run, a submitted action).
    let page = page_of(frame);
    let items: Vec<(ItemKind, &str)> = if frame.int("handle.item_count") == 0 {
        Vec::new()
    } else {
        let items = page.items().unwrap();
        items
            .iter()
            .map(|item| (item.kind(), item.text()))
            .collect()
    };
    let mut out = Vec::new();
    answer::handle(&mut out, request_id, &handle, &items).unwrap();
    // The frame as the SDK writes it: the vector's, with a js item's
    // bytes the SDK's own, which must be the same JSON.
    let mut expected = frame.bytes.clone();
    for index in (0..items.len()).rev() {
        let (kind, ours) = items[index];
        if kind != ItemKind::Js {
            continue;
        }
        let prefix = format!("handle.items[{index}]");
        let at = frame.field(&format!("{prefix}.bytes")).get("at").usize();
        let theirs = frame.bytes(&format!("{prefix}.bytes"));
        let ours = ours.as_bytes();
        let a = kissly::json::read(&theirs, kissly::json::Place::Data).unwrap();
        let b = kissly::json::read(ours, kissly::json::Place::Data).unwrap();
        assert!(a.root() == b.root(), "{}: the js item, as JSON", frame.name);
        expected.splice(
            at - 4..at + theirs.len(),
            (ours.len() as u32)
                .to_be_bytes()
                .into_iter()
                .chain(ours.iter().copied()),
        );
    }
    assert!(out == expected, "{}", frame.name);
    answer_read_back(frame, &out, false);
}

/// The SDK's frame, read by the server's rules for its kind.
fn answer_read_back(frame: &Fields, out: &[u8], workers: bool) {
    let (request_id, flag, data) = wire::result_read(out).expect("a RESULT");
    assert!(u128::from(request_id) == frame.int("request_id"));
    if workers {
        assert!(
            wire::worker_result_read(flag, data).is_some(),
            "{}",
            frame.name
        );
        return;
    }
    let read = match flag {
        ResultFlag::Failure => wire::failure_read(data).is_some(),
        ResultFlag::RouteDeclined => data.is_empty(),
        _ if frame.has("handle.status") => wire::handle_read(data).is_some(),
        _ if frame.has("route_result.operation") => wire::route_result_read(data).is_some(),
        _ => {
            let mut bytes = wire::Bytes::new(data);
            wire::declarations_read(&mut bytes).is_some() && bytes.done()
        }
    };
    assert!(read, "{}: read back", frame.name);
}

#[test]
fn row_sets_bin() {
    let path = format!("{}/../../vectors/row_sets.bin", env!("CARGO_MANIFEST_DIR"));
    let bytes = std::fs::read(&path).expect("row_sets.bin");
    // As a QUERY_RESULT carries it.
    let mut frame = vec![19, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0];
    frame.extend_from_slice(&bytes);
    let result = call::query_result_read(&frame).expect("read to its end");
    let rows = &result.rows;
    assert!(rows.columns() == ["id", "name", "price", "data", "score", "note"]);
    assert!(rows.len() == 4);
    assert!(
        rows.row(0)[..4]
            == [
                Cell::Integer(42),
                Cell::Text(b"Widget"),
                Cell::Integer(-1),
                Cell::Blob(&[0xde, 0xad])
            ]
    );
    // 3.14, as the server wrote it (not π).
    assert!(rows.row(0)[4] == Cell::Float(f64::from_bits(0x4009_1eb8_51eb_851f)));
    assert!(rows.row(0)[5] == Cell::Null);
    assert!(
        rows.row(1)[..4]
            == [
                Cell::Integer(0),
                Cell::Text(b""),
                Cell::Integer(999),
                Cell::Blob(b"")
            ]
    );
    let Cell::Float(score) = rows.row(1)[4] else {
        panic!("a float")
    };
    assert!(score.to_bits() == (-0.0f64).to_bits());
    assert!(rows.row(1)[5] == Cell::Text(b"b"));
    assert!(
        rows.row(2)
            == [
                Cell::Integer(7),
                Cell::Null,
                Cell::Float(2.5),
                Cell::Null,
                Cell::Null,
                Cell::Null
            ]
    );
    assert!(
        rows.row(3)[..5]
            == [
                Cell::Integer(8),
                Cell::Null,
                Cell::Null,
                Cell::Null,
                Cell::Null
            ]
    );
    let Cell::Text(note) = rows.row(3)[5] else {
        panic!("text")
    };
    assert!(note.len() == 65_535);
    assert!(
        note.iter()
            .enumerate()
            .all(|(index, byte)| *byte == b'a' + (index % 26) as u8)
    );

    // Read into fields of each type the SDK reads.
    let mut cells = rows.cells(2);
    assert!(cells.cell::<i64>("id").unwrap() == 7);
    assert!(cells.cell::<Option<String>>("name").unwrap().is_none());
    assert!(cells.cell::<f64>("price").unwrap() == 2.5);
    assert!(cells.cell::<Option<Vec<u8>>>("data").unwrap().is_none());
    assert!(cells.cell::<Option<f64>>("score").unwrap().is_none());
    assert!(cells.cell::<Option<String>>("note").unwrap().is_none());
    cells.finish().unwrap();
    // `price` is an integer in one row and a float in another: a field
    // of one type reads one of them.
    assert!(i64::from_cell(rows.row(0)[2]).unwrap() == -1);
    assert!(i64::from_cell(rows.row(2)[2]).is_err());
    assert!(rows.one().is_err()); // Four rows for a query of one.
    assert!(wire_again(&result) == frame);
}

fn wire_again(result: &call::QueryResult<'_>) -> Vec<u8> {
    wire::query_result_encode(result.request_id, result.query_id, &result.rows)
}

#[test]
fn the_cut_of_a_failure() {
    let mut out = Vec::new();
    let text = format!(
        "{}é",
        "x".repeat(kissly::protocol_generated::FAILURE_TEXT_MAX - 1)
    );
    answer::failure(&mut out, 1, &Refusal::threw(text));
    // The é does not fit whole: cut before it.
    assert!(out.len() == 10 + 1 + kissly::protocol_generated::FAILURE_TEXT_MAX - 1);
    let (_, flag, data) = wire::result_read(&out).unwrap();
    assert!(flag == ResultFlag::Failure);
    assert!(wire::failure_read(data).unwrap().0 == FailureClass::Threw);
    let worker = "w".repeat(5_000);
    answer::worker_failure(&mut out, 1, &Refusal::limit(worker));
    let (_, flag, data) = wire::result_read(&out).unwrap();
    assert!(wire::worker_result_read(flag, data).is_some());
    assert!(data.len() == 1 + kissly::protocol_generated::WORKER_RESULT_MAX);
}
