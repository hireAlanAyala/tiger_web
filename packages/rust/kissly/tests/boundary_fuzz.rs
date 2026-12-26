//! The wire's boundary, from a seeded PRNG: a failure names its seed,
//! and `KISSLY_BOUNDARY_FUZZ_SEED=<seed>` runs that seed alone
//! (`KISSLY_BOUNDARY_FUZZ_RUNS` sets how many run from it otherwise).
//!
//! - CALLs: the server's frames (`frames.json`) and CALLs made from a
//!   model (every CALL kind, contexts at their edges, route sections,
//!   row sets of every cell type), changed a few bytes at a time. The
//!   SDK's reader refuses a frame without panicking, as unreadable and
//!   with the request id when the header holds one, or reads it, and
//!   then what it read is a CALL the server's builders would write: the
//!   same bytes built again, and a context `operation_context_read`
//!   takes.
//! - Answers: each kind made from a model (declarations, writes,
//!   dispatches and items of every kind, worker results, failures),
//!   encoded by the SDK, and read back by the server's rules as the
//!   model. An item the SDK refuses at the call is one the server would
//!   refuse; one it takes, the server takes. A limit passed is refused
//!   at the call that passed it, class `limit`.

mod json;
mod wire;

use json::vector;
use kissly::answer::{
    self, Declarations, Declared, Dispatch, Dispatches, Handle, Rows, Session, Writes,
};
use kissly::call::{self, Call};
use kissly::failure::Refusal;
use kissly::html::Html;
use kissly::items::{Js, Page, Place, Signals};
use kissly::protocol_generated::{FailureClass, ItemKind, QueryMode, ResultFlag};
use kissly::value::Value;
use kissly::{Id, Method};

/// SplitMix64, as `json_fuzz.rs`.
struct Prng(u64);

impl Prng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    }

    fn below(&mut self, n: usize) -> usize {
        assert!(n > 0);
        usize::try_from(self.next() % n as u64).expect("below n")
    }

    fn chance(&mut self, one_in: usize) -> bool {
        self.below(one_in) == 0
    }

    fn pick<'a, T>(&mut self, items: &'a [T]) -> &'a T {
        &items[self.below(items.len())]
    }

    fn byte(&mut self) -> u8 {
        self.next() as u8
    }
}

fn seeds() -> Vec<u64> {
    let variable = |name: &str| {
        std::env::var(name)
            .ok()
            .map(|text| text.parse().expect(name))
    };
    if let Some(seed) = variable("KISSLY_BOUNDARY_FUZZ_SEED") {
        return vec![seed];
    }
    let runs = variable("KISSLY_BOUNDARY_FUZZ_RUNS").unwrap_or(1_000);
    (0..runs).map(|run| 0x6b69_7373_6c79_0000 + run).collect()
}

fn each_seed(test: impl Fn(&mut Prng)) {
    for seed in seeds() {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            test(&mut Prng(seed));
        }));
        assert!(
            result.is_ok(),
            "seed {seed} failed: KISSLY_BOUNDARY_FUZZ_SEED={seed}"
        );
    }
}

/// Text of the characters the readers and the escaping treat apart.
fn text(prng: &mut Prng, max: usize) -> String {
    const CHARACTERS: [char; 14] = [
        'a', 'Z', '0', ' ', '"', '\'', '<', '>', '&', '\\', '/', 'é', '😀', '\u{2028}',
    ];
    let len = prng.below(max + 1);
    (0..len).map(|_| *prng.pick(&CHARACTERS)).collect()
}

fn ascii(prng: &mut Prng, max: usize) -> String {
    let len = prng.below(max + 1);
    (0..len)
        .map(|_| char::from(b' ' + prng.byte() % 95))
        .collect()
}

fn id(prng: &mut Prng) -> Option<Id> {
    if prng.chance(4) {
        return None;
    }
    Id::new(u128::from(prng.next()) << 64 | u128::from(prng.next()))
}

// --- CALLs ---

fn context(prng: &mut Prng, visitor: bool) -> call::Context {
    let visitor = if visitor {
        Id::new(u128::from(prng.next()) | 1)
    } else {
        None
    };
    let user = visitor.and_then(|_| id(prng));
    let mut seed = [0u8; 32];
    seed.iter_mut().for_each(|byte| *byte = prng.byte());
    seed[prng.below(32)] |= 1;
    let dispatch = visitor
        .filter(|_| prng.chance(2))
        .map(|_| call::DispatchOrder {
            page: Id::new(u128::from(prng.next()) | 1).unwrap(),
            order: std::num::NonZeroU32::new(u32::try_from(prng.below(1 << 20) + 1).unwrap())
                .unwrap(),
        });
    let now_ms = *prng.pick(&[1, 1_765_000_000_123, i64::MAX]);
    call::Context {
        now_ms,
        visitor,
        user,
        seed,
        dispatch,
    }
}

fn target(prng: &mut Prng) -> String {
    format!("/{}", ascii(prng, 40))
}

/// A row set's bytes, of every cell type.
fn row_set(prng: &mut Prng) -> Vec<u8> {
    let columns = prng.below(4);
    let rows = if columns == 0 { 0 } else { prng.below(4) };
    let mut out = Vec::new();
    out.extend_from_slice(&u16::try_from(columns).unwrap().to_be_bytes());
    for _ in 0..columns {
        let name = text(prng, 8);
        out.extend_from_slice(&u16::try_from(name.len()).unwrap().to_be_bytes());
        out.extend_from_slice(name.as_bytes());
    }
    out.extend_from_slice(&u32::try_from(rows).unwrap().to_be_bytes());
    for _ in 0..rows * columns {
        let cell = match prng.below(5) {
            0 => kissly::rows::Cell::Null,
            1 => kissly::rows::Cell::Integer(prng.next() as i64),
            2 => kissly::rows::Cell::Float(f64::from_bits(prng.next())),
            3 => kissly::rows::Cell::Text(b"t\xc3\xa9"),
            _ => kissly::rows::Cell::Blob(&[0, 0xff]),
        };
        wire::cell_encode(&mut out, cell);
    }
    out
}

/// A CALL of a kind a model picks, as the server builds it.
fn call_made(prng: &mut Prng) -> Vec<u8> {
    let request_id = prng.next();
    let mut sets = Vec::new();
    let call = match prng.below(3) {
        0 => {
            let target = target(prng);
            let body = text(prng, 30);
            let call = call::RoutePrefetch {
                context: context(prng, true),
                method: *prng.pick(&Method::ALL),
                target: Box::leak(target.into_boxed_str()),
                body: Box::leak(body.into_boxed_str()),
            };
            Call::RoutePrefetch(call)
        }
        1 => {
            let count = prng.below(4);
            for _ in 0..count {
                sets.push(row_set(prng));
            }
            let mut frame = Vec::new();
            for set in &sets {
                frame.extend_from_slice(set);
            }
            return handle_render_made(prng, request_id, count, &frame);
        }
        _ => Call::SubmittedPrefetch(call::SubmittedPrefetch {
            context: context(prng, false),
            operation: u16::try_from(prng.below(65_535) + 1).unwrap(),
            id: id(prng),
            body: Box::leak(text(prng, 30).into_boxed_str()),
        }),
    };
    wire::call_encode(request_id, &call)
}

fn handle_render_made(prng: &mut Prng, request_id: u64, count: usize, rows: &[u8]) -> Vec<u8> {
    let browser = prng.chance(2);
    let mut out = Vec::new();
    out.push(16);
    out.extend_from_slice(&request_id.to_be_bytes());
    out.extend_from_slice(&13u16.to_be_bytes());
    out.extend_from_slice(b"handle_render");
    wire::context_encode(&mut out, &context(prng, browser));
    out.extend_from_slice(&u16::try_from(prng.below(65_535) + 1).unwrap().to_be_bytes());
    out.extend_from_slice(&id(prng).map_or(0, Id::get).to_le_bytes());
    if browser && prng.chance(2) {
        let target = target(prng);
        out.extend_from_slice(&u16::try_from(1 + target.len()).unwrap().to_be_bytes());
        out.push(*prng.pick(&[0, 1, 2, 3]));
        out.extend_from_slice(target.as_bytes());
        // One query of an integer and a text, as the server writes them.
        let parameters = [1u8, 2, 1, 7, 0, 0, 0, 0, 0, 0, 0, 3, 0, 1, b'q'];
        out.extend_from_slice(&u16::try_from(parameters.len()).unwrap().to_be_bytes());
        out.extend_from_slice(&parameters);
    } else {
        out.extend_from_slice(&[0, 0, 0, 0]);
    }
    let body = text(prng, 20);
    out.extend_from_slice(&u16::try_from(body.len()).unwrap().to_be_bytes());
    out.extend_from_slice(body.as_bytes());
    out.push(u8::try_from(count).unwrap());
    out.extend_from_slice(rows);
    out
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind {
    Request,
    Worker,
    QueryResult,
}

fn corpus() -> Vec<(Kind, Vec<u8>)> {
    let frames = vector("frames.json").get("frames").items();
    let mut corpus = Vec::new();
    for frame in frames {
        if frame.get("from").str() != "server" {
            continue;
        }
        let bytes = frame.get("hex").hex();
        let kind = match (frame.get("over").str(), bytes[0]) {
            ("requests", _) => Kind::Request,
            (_, 19) => Kind::QueryResult,
            _ => Kind::Worker,
        };
        corpus.push((kind, bytes));
    }
    assert!(corpus.len() == 7);
    corpus
}

fn mutate(prng: &mut Prng, frame: &mut Vec<u8>) {
    for _ in 0..prng.below(4) + 1 {
        if frame.is_empty() {
            frame.push(prng.byte());
            continue;
        }
        let at = prng.below(frame.len());
        match prng.below(7) {
            0 => frame[at] ^= 1 << prng.below(8),
            1 => frame[at] = prng.byte(),
            2 => frame.insert(at, prng.byte()),
            3 => drop(frame.remove(at)),
            4 => frame.truncate(at),
            5 => frame[at] = *prng.pick(&[0, 1, 0x7f, 0x80, 0xff]),
            _ => {
                // A length one off: the bytes of a u16 or u32 BE.
                let up = prng.chance(2);
                frame[at] = if up {
                    frame[at].wrapping_add(1)
                } else {
                    frame[at].wrapping_sub(1)
                };
            }
        }
    }
}

/// The SDK's verdict on a frame of `kind`, held to the server's
/// builders: what it reads is what they write. True when it read it.
fn verdict(kind: Kind, frame: &[u8]) -> bool {
    let headed = frame.len() >= 9 && frame[0] == if kind == Kind::QueryResult { 19 } else { 16 };
    let header_id = headed.then(|| u64::from_be_bytes(frame[1..9].try_into().unwrap()));
    let unread = |unread: call::Unreadable| {
        assert!(unread.refusal.class == FailureClass::CallUnreadable);
        assert!(unread.request_id == header_id);
        false
    };
    match kind {
        Kind::Request => match call::call_read(frame) {
            Ok((request_id, call)) => {
                assert!(wire::call_encode(request_id, &call) == frame);
                let (context, target) = match &call {
                    Call::RoutePrefetch(call) => (call.context, Some(call.target)),
                    Call::HandleRender(call) => {
                        (call.context, call.route.as_ref().map(|route| route.target))
                    }
                    Call::SubmittedPrefetch(call) => (call.context, None),
                };
                assert!(wire::context_valid(&context));
                if let Some(target) = target {
                    assert!(target.is_ascii() && target.starts_with('/'));
                }
                true
            }
            Err(refused) => unread(refused),
        },
        Kind::Worker => match call::worker_call_read(frame) {
            Ok(worker) => {
                let again = wire::worker_call_encode(
                    worker.request_id,
                    worker.worker,
                    worker.id,
                    worker.body,
                );
                assert!(again == frame);
                true
            }
            Err(refused) => unread(refused),
        },
        Kind::QueryResult => match call::query_result_read(frame) {
            Ok(result) => {
                let again =
                    wire::query_result_encode(result.request_id, result.query_id, &result.rows);
                assert!(again == frame);
                true
            }
            Err(refused) => unread(refused),
        },
    }
}

#[test]
fn calls_changed() {
    let corpus = corpus();
    let read = std::cell::Cell::new(0usize);
    let refused = std::cell::Cell::new(0usize);
    each_seed(|prng| {
        for _ in 0..8 {
            let (kind, mut frame) = if prng.chance(2) {
                prng.pick(&corpus).clone()
            } else {
                (Kind::Request, call_made(prng))
            };
            assert!(verdict(kind, &frame)); // As the server makes it: read.
            mutate(prng, &mut frame);
            let counter = if verdict(kind, &frame) {
                &read
            } else {
                &refused
            };
            counter.set(counter.get() + 1);
        }
    });
    // Both sides of the boundary are reached: a change the server could
    // have made (a byte of a body, a name, a value) is read.
    assert!(seeds().len() < 100 || (read.get() > 0 && refused.get() > read.get()));
}

// --- Answers ---

fn parameter(prng: &mut Prng) -> Value<'static> {
    match prng.below(5) {
        0 => Value::Null,
        1 => Value::Integer(prng.next() as i64),
        2 => {
            let float = f64::from_bits(prng.next());
            Value::Float(if float.is_nan() { 0.5 } else { float })
        }
        3 => Value::Text(text(prng, 12).into()),
        _ => Value::Blob(vec![prng.byte(); prng.below(4)].into()),
    }
}

fn param_read(value: &Value<'_>) -> wire::Param {
    match value {
        Value::Null => wire::Param::Null,
        Value::Integer(value) => wire::Param::Integer(*value),
        Value::Float(value) => wire::Param::Float(value.to_bits()),
        Value::Text(text) => wire::Param::Text(text.as_bytes().to_vec()),
        Value::Blob(blob) => wire::Param::Blob(blob.to_vec()),
    }
}

fn statement_of(sql: &str, parameters: &[Value<'_>]) -> wire::Statement {
    wire::Statement {
        sql: sql.as_bytes().to_vec(),
        params: parameters.iter().map(param_read).collect(),
    }
}

fn declarations_made(prng: &mut Prng) -> Declarations<'static> {
    let mut declarations = Declarations::new();
    for _ in 0..prng.below(17) {
        let parameters = (0..prng.below(4)).map(|_| parameter(prng)).collect();
        let declared = Declared {
            key: Box::leak(format!("k{}", text(prng, 6)).into_boxed_str()),
            mode: *prng.pick(&QueryMode::ALL),
            sql: Box::leak(format!("SELECT {}", text(prng, 20)).into_boxed_str()),
            parameters,
        };
        declarations.push(declared).unwrap();
    }
    declarations
}

fn declarations_expected(declarations: &Declarations<'_>) -> wire::DeclarationsRead {
    let queries = declarations.queries();
    wire::DeclarationsRead {
        queries: queries
            .iter()
            .map(|q| (q.mode, statement_of(q.sql, &q.parameters)))
            .collect(),
        keys: queries
            .iter()
            .map(|q| (q.key.as_bytes().to_vec(), q.mode))
            .collect(),
    }
}

fn data_made(prng: &mut Prng) -> String {
    let mut writer = kissly::json::Writer::new(kissly::json::Place::Data);
    writer.begin_object().unwrap();
    for _ in 0..prng.below(3) {
        writer.name(&text(prng, 5));
        writer.string(&text(prng, 8));
    }
    writer.end_object();
    writer.finish()
}

#[test]
fn route_results_read_back() {
    each_seed(|prng| {
        let declarations = declarations_made(prng);
        let data = data_made(prng);
        let routed = answer::Routed {
            operation: u16::try_from(prng.below(65_535) + 1).unwrap(),
            id: id(prng),
            data: &data,
        };
        let mut out = Vec::new();
        let rerouted = prng.chance(2);
        answer::route_result(&mut out, 9, rerouted, &routed, &declarations, 4096).unwrap();
        let (request_id, flag, body) = wire::result_read(&out).unwrap();
        assert!(request_id == 9);
        assert!(
            flag == if rerouted {
                ResultFlag::Rerouted
            } else {
                ResultFlag::Success
            }
        );
        let read = wire::route_result_read(body).expect("the server reads it");
        assert!(read.operation == routed.operation);
        assert!(read.id == routed.id.map_or(0, Id::get));
        assert!(read.data == data.as_bytes());
        assert!(read.declarations == declarations_expected(&declarations));

        answer::declarations(&mut out, 9, &declarations).unwrap();
        let (_, _, body) = wire::result_read(&out).unwrap();
        let mut bytes = wire::Bytes::new(body);
        let read = wire::declarations_read(&mut bytes).unwrap();
        assert!(bytes.done());
        assert!(read == declarations_expected(&declarations));
        // Data over the project's limit: refused, whatever it is.
        let over = answer::route_result(&mut out, 9, false, &routed, &declarations, 1);
        assert!(over.unwrap_err().class == FailureClass::Limit);
    });
}

fn markup(prng: &mut Prng) -> String {
    let mut markup = text(prng, 20);
    if prng.chance(4) {
        markup.insert(
            0,
            *prng.pick(&['\u{0}', '\u{7}', '\t', '\n', '\r', '\u{7f}', '\u{1b}']),
        );
    }
    markup
}

fn selector(prng: &mut Prng) -> String {
    match prng.below(6) {
        0 => String::new(),
        1 => "s".repeat(256 + prng.below(2)),
        2 => format!("#a{}b", *prng.pick(&['\n', '\t', '\u{7f}', '\u{1f}'])),
        _ => format!("#{}", text(prng, 10)),
    }
}

/// One call on the page, and the item's kind and bytes the server would
/// be sent for it, and the selector it was written with.
type Written = (Result<(), Refusal>, ItemKind, String, Option<String>);

fn item_write(prng: &mut Prng, page: &mut Page) -> Written {
    match prng.below(5) {
        0 => {
            let markup = markup(prng);
            (
                page.html(Html::trusted(markup.clone())),
                ItemKind::Html,
                markup,
                None,
            )
        }
        1 => {
            let (selector, markup) = (selector(prng), markup(prng));
            let place = *prng.pick(&[Place::Append, Place::Prepend, Place::Before, Place::After]);
            let kind = [
                ItemKind::Append,
                ItemKind::Prepend,
                ItemKind::Before,
                ItemKind::After,
            ][place as usize];
            let bytes = format!("{selector}\n{markup}");
            let written = page.html_at(place, &selector, Html::trusted(markup));
            (written, kind, bytes, Some(selector))
        }
        2 => {
            let selector = selector(prng);
            (
                page.remove(&selector),
                ItemKind::Remove,
                selector.clone(),
                Some(selector),
            )
        }
        3 => {
            let (name, value) = (text(prng, 6), text(prng, 10));
            let signals = Signals::new()
                .text(&name, &value)
                .int("n", prng.next() as i64);
            let written = page.signals(signals);
            let bytes = page_last(page, &written);
            (written, ItemKind::Signals, bytes, None)
        }
        _ => {
            let js = Js::new(&text(prng, 10))
                .text(&text(prng, 4), &text(prng, 8))
                .null("z");
            let written = page.run(js);
            let bytes = page_last(page, &written);
            (written, ItemKind::Js, bytes, None)
        }
    }
}

/// Whether the server takes the bytes, and reads the selector in them
/// as the one written: a line feed in a placement's selector would end
/// it early, and the rest be read as markup.
fn server_takes(kind: ItemKind, bytes: &str, selector: Option<&str>) -> bool {
    if wire::item_check(kind, bytes.as_bytes()).is_none() {
        return false;
    }
    let Some(selector) = selector else {
        return true;
    };
    let read = bytes
        .bytes()
        .take_while(|byte| *byte >= 0x20 && *byte != 0x7f)
        .count();
    &bytes[..read] == selector
}

fn page_last(page: &Page, written: &Result<(), Refusal>) -> String {
    match (written, page.items()) {
        (Ok(()), Ok(items)) => items.last().unwrap().text().to_owned(),
        _ => String::new(),
    }
}

#[test]
fn items_refused_as_the_server_refuses() {
    each_seed(|prng| {
        let mut page = Page::new();
        for _ in 0..prng.below(18) + 1 {
            let before = page.items().map(<[_]>::len).unwrap_or(0);
            let (written, kind, bytes, selector) = item_write(prng, &mut page);
            let takes = server_takes(kind, &bytes, selector.as_deref());
            match written {
                Ok(()) => {
                    assert!(takes);
                    assert!(page.items().unwrap().len() == before + 1);
                }
                Err(refusal) if refusal.class == FailureClass::Limit => {
                    let full = before == kissly::protocol_generated::ITEMS_MAX;
                    assert!(full || !takes);
                    return;
                }
                Err(_) => assert!(!takes),
            }
        }
    });
}

fn handle_made(prng: &mut Prng) -> Handle<'static> {
    let status = *prng.pick(&["ok", "not_found", "taken"]);
    let mut writes = Writes::new();
    for _ in 0..prng.below(22) {
        let parameters = (0..prng.below(3)).map(|_| parameter(prng)).collect();
        let sql = Box::leak(format!("UPDATE t {}", text(prng, 10)).into_boxed_str());
        let full = writes.list().len() == kissly::protocol_generated::WRITES_MAX;
        let write = writes.push(sql, parameters);
        assert!(write.is_err() == full);
        if let Ok(write) = write {
            let count = prng.next() as u32;
            write.rows = *prng.pick(&[Rows::Unstated, Rows::Any, Rows::Exactly(count)]);
        }
    }
    let submitted = prng.chance(4);
    let mut dispatches = Dispatches::new(submitted);
    for _ in 0..prng.below(6) {
        let dispatch = Dispatch {
            worker: prng.pick(&["charge", "a_worker_with_a_long_name"]),
            id: Id::new(u128::from(prng.next()) | 1).unwrap(),
            data: data_made(prng),
        };
        let max = if submitted { 1 } else { 4 };
        let full = dispatches.list().len() == max;
        assert!(dispatches.push(dispatch).is_err() == full);
    }
    let user = Id::new(u128::from(prng.next()) | 1).unwrap();
    let session = *prng.pick(&[
        Session::None,
        Session::SignIn(user),
        Session::SignOut,
        Session::Revoke(user),
        Session::RevokeSignIn(user),
    ]);
    Handle {
        status,
        session,
        keep: status != "ok" && prng.chance(2),
        writes,
        dispatches,
    }
}

#[test]
fn handle_answers_read_back() {
    each_seed(|prng| {
        let handle = handle_made(prng);
        assert!(handle.writes.list().len() <= kissly::protocol_generated::WRITES_MAX);
        let mut page = Page::new();
        for _ in 0..prng.below(4) {
            let _ = item_write(prng, &mut page);
        }
        let items: Vec<(ItemKind, &str)> = page
            .items()
            .unwrap_or(&[])
            .iter()
            .map(|item| (item.kind(), item.text()))
            .collect();
        let mut out = Vec::new();
        answer::handle(&mut out, 3, &handle, &items).unwrap();
        let (request_id, flag, body) = wire::result_read(&out).unwrap();
        assert!(request_id == 3 && flag == ResultFlag::Success);
        let read = wire::handle_read(body).expect("the server reads it");
        assert!(read.status == handle.status.as_bytes());
        let (byte, user) = match handle.session {
            Session::None => (0, 0),
            Session::SignIn(user) => (1, user.get()),
            Session::SignOut => (2, 0),
            Session::Revoke(user) => (3, user.get()),
            Session::RevokeSignIn(user) => (4, user.get()),
        };
        assert!(read.session == byte && read.user == user);
        assert!(read.keep == handle.keep);
        let writes = handle.writes.list();
        let rows: Vec<(u8, u32)> = writes
            .iter()
            .map(|write| match write.rows {
                Rows::Unstated => (0, 0),
                Rows::Exactly(count) => (1, count),
                Rows::Any => (2, 0),
            })
            .collect();
        assert!(read.rows == rows);
        let statements: Vec<_> = writes
            .iter()
            .map(|w| statement_of(w.sql, &w.parameters))
            .collect();
        assert!(read.writes == statements);
        let dispatches: Vec<_> = handle
            .dispatches
            .list()
            .iter()
            .map(|d| {
                (
                    d.worker.as_bytes().to_vec(),
                    d.id.get(),
                    d.data.as_bytes().to_vec(),
                )
            })
            .collect();
        assert!(read.dispatches == dispatches);
        let expected: Vec<_> = items
            .iter()
            .map(|(kind, text)| (*kind, text.as_bytes().to_vec()))
            .collect();
        assert!(read.items == expected);
    });
}

#[test]
fn worker_results_and_failures_read_back() {
    each_seed(|prng| {
        let mut out = Vec::new();
        answer::worker_none(&mut out, 6);
        let (_, flag, data) = wire::result_read(&out).unwrap();
        assert!(wire::worker_result_read(flag, data) == Some(wire::WorkerResultRead::None));

        let data_written = data_made(prng);
        let operation = u16::try_from(prng.below(65_535) + 1).unwrap();
        let named = id(prng);
        answer::worker_named(&mut out, 6, operation, named, &data_written).unwrap();
        let (_, flag, data) = wire::result_read(&out).unwrap();
        let expected = wire::WorkerResultRead::Named {
            operation,
            id: named.map_or(0, Id::get),
            data: data_written.into_bytes(),
        };
        assert!(wire::worker_result_read(flag, data) == Some(expected));

        let class = *prng.pick(&FailureClass::ALL);
        let text = text(prng, 1_500);
        let refusal = Refusal {
            class,
            text: text.clone(),
        };
        answer::worker_failure(&mut out, 6, &refusal);
        let (_, flag, data) = wire::result_read(&out).unwrap();
        let Some(wire::WorkerResultRead::Failed {
            class: read,
            text: cut,
        }) = wire::worker_result_read(flag, data)
        else {
            panic!("a failure");
        };
        assert!(read == class && cut == text.as_bytes());

        answer::failure(&mut out, 6, &refusal);
        let (_, flag, data) = wire::result_read(&out).unwrap();
        assert!(flag == ResultFlag::Failure);
        let (read, cut) = wire::failure_read(data).unwrap();
        assert!(read == class);
        assert!(cut.len() <= wire::FAILURE_TEXT_READ);
        assert!(text.as_bytes().starts_with(cut));
        assert!(std::str::from_utf8(cut).is_ok());
        assert!(text.len() <= wire::FAILURE_TEXT_READ || cut.len() + 4 > wire::FAILURE_TEXT_READ);
    });
}
