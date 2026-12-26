//! The glue as the build's code calls it: an action written as 4.3's
//! `todos.rs` with its glue as 4.7 writes it, run through a loop of the
//! test's own (`Runner`) over CALLs' values; the row readers against
//! `row_sets.bin`.

use super::{
    Call, Glue, Key, RequestPhases, Row, Runner, Sets, cell, handle_answer, live, many,
    no_data_read, no_data_write, one, request, submitted,
};
use crate::answer::Session;
use crate::call::{Context, Method, Reader};
use crate::context::{
    Given, HandleCtx, LiveHandleCtx, LivePrefetchCtx, LiveRenderCtx, NoData, PrefetchCtx, RenderCtx,
};
use crate::data::{Object, Out, ReadError, field, field_write};
use crate::db::{PrefetchDb, WriteDb};
use crate::html::Html;
use crate::id::Id;
use crate::outcome::{Outcome, Submitted};
use crate::protocol_generated::{FailureClass, ItemKind, QueryMode};
use crate::route::{Request, Route};
use crate::rows::{Cells, RowSet};
use crate::value::Value;
use crate::worker::WorkerRun;
use crate::{html, params};

// 4.3's `todos.rs`.

struct AddTodo {
    title: String,
}
struct TodoId {
    id: Id,
}
struct Prefetched {
    same: Option<TodoId>,
}
enum Status {
    Ok,
    Taken,
}

fn route(req: &Request<'_>) -> Option<AddTodo> {
    let body = req.json()?;
    Some(AddTodo {
        title: body.text("title")?.to_owned(),
    })
}

fn prefetch(ctx: &PrefetchCtx<AddTodo>, db: &mut PrefetchDb) -> Prefetched {
    Prefetched {
        same: db.query(
            "SELECT id FROM todos WHERE title = ?1",
            params![ctx.data.title],
        ),
    }
}

fn handle(ctx: &HandleCtx<AddTodo, Prefetched>, db: &mut WriteDb) -> Outcome<Status> {
    if ctx
        .prefetched
        .same
        .as_ref()
        .is_some_and(|same| same.id.get() > 0)
    {
        return Outcome::new(Status::Taken);
    }
    assert!(!ctx.data.title.is_empty());
    let todo = ctx.random.id("todo");
    db.execute(
        "INSERT INTO todos (id, title) VALUES (?1, ?2)",
        params![todo, ctx.data.title],
    );
    Outcome::new(Status::Ok).sign_in(todo)
}

fn render(ctx: &RenderCtx<AddTodo, Prefetched, Status>) -> Html {
    match ctx.status {
        Status::Ok => html!["<p>Added ", ctx.data.title, ".</p>"],
        Status::Taken => html!["<p>Already on your list.</p>"],
    }
}

// Its glue, as the build writes it.

fn data_read(o: &mut Object<'_>) -> Result<AddTodo, ReadError> {
    Ok(AddTodo {
        title: field(o, "title")?,
    })
}
fn data_write(d: &AddTodo, out: &mut Out) {
    let AddTodo { title } = d;
    field_write(out, "title", title);
}
impl Row for TodoId {
    fn read(c: &mut Cells<'_, '_>) -> Result<TodoId, ReadError> {
        Ok(TodoId { id: cell(c, "id")? })
    }
}
fn rows(s: &mut Sets<'_, '_>) -> Result<Prefetched, ReadError> {
    Ok(Prefetched { same: one(s, 0)? })
}
fn status(s: &Status) -> &'static str {
    match s {
        Status::Ok => "ok",
        Status::Taken => "taken",
    }
}

const SQL: &str = "SELECT id FROM todos WHERE title = ?1";
// The line of each prefetch's `query` in this file: the plan's.
const ADD_TODO_LINE: u32 = 52;
const COUNT_LINE: u32 = 410;
const SWEEP_LINE: u32 = 471;

static ADD_TODO: Glue<AddTodo, Prefetched, Status> = Glue {
    action: "add_todo",
    data_read,
    data_write,
    keys: &[Key {
        name: "same",
        mode: QueryMode::Query,
        sql: SQL,
        parameters: 1,
        line: ADD_TODO_LINE,
    }],
    rows,
    status,
    statuses: &["ok", "taken"],
};

fn add_todo(call: &mut Call<'_>) {
    request(call, &ADD_TODO, route, prefetch, handle, render);
}

/// The test's loop: it hands the phases it is given to `with`.
struct Loop<'f> {
    with: &'f mut dyn FnMut(&dyn RequestPhases),
}

impl Runner for Loop<'_> {
    fn request(&mut self, phases: &dyn RequestPhases) {
        (self.with)(phases);
    }

    fn worker(&mut self, _: &dyn WorkerRun) {
        panic!("a request's function hands over a request");
    }
}

fn phases_of(action: fn(&mut Call<'_>), mut with: impl FnMut(&dyn RequestPhases)) {
    let mut runner = Loop { with: &mut with };
    action(&mut Call::new(&mut runner));
}

fn given(action: &'static str) -> Given {
    Given {
        action,
        id: None,
        context: Context {
            now_ms: 1_765_000_000_123,
            visitor: Id::new(1),
            user: None,
            seed: [7; 32],
            dispatch: None,
        },
    }
}

/// A row set of one column, `id`, of these ids' rows.
fn id_rows(ids: &[Option<&str>]) -> Vec<u8> {
    let mut bytes = vec![0, 1, 0, 2, b'i', b'd'];
    let count = u32::try_from(ids.len()).unwrap();
    bytes.extend_from_slice(&count.to_be_bytes());
    for id in ids {
        match id {
            None => bytes.push(5),
            Some(text) => {
                bytes.extend_from_slice(&[3, 0, u8::try_from(text.len()).unwrap()]);
                bytes.extend_from_slice(text.as_bytes());
            }
        }
    }
    bytes
}

fn set(bytes: &[u8]) -> RowSet<'_> {
    let mut reader = Reader::new(bytes);
    let set = RowSet::read(&mut reader).unwrap();
    reader.end("a row set").unwrap();
    set
}

const BODY: &str = "{\"title\":\"<a>\"}";
const DATA: &str = "{\"title\":\"\\u003ca>\"}";

#[test]
fn a_request_through_its_four_phases() {
    let mut ran = false;
    phases_of(add_todo, |phases| {
        let plan = phases.plan();
        assert!(plan.action == "add_todo" && plan.keys == ADD_TODO.keys);
        assert!(plan.statuses == ["ok", "taken"]);
        assert!(plan.routes && plan.renders);

        let route = Route {
            method: Method::Post,
            pattern: "/todos",
            query: &[],
        };
        let request = route.request(Method::Post, "/todos", BODY).unwrap();
        let routed = phases.route(&request).unwrap().unwrap();
        assert!(routed.id.is_none() && routed.data == DATA);
        let declined = route.request(Method::Post, "/todos", "{}").unwrap();
        assert!(phases.route(&declined).unwrap().is_none());

        let mut db = PrefetchDb::new(ADD_TODO.keys);
        phases
            .prefetch(&given("add_todo"), &routed.data, &mut db)
            .unwrap();
        let made = db.declarations().queries();
        assert!(made.len() == 1 && made[0].sql == SQL && made[0].mode == QueryMode::Query);
        assert!(made[0].parameters == [Value::Text("<a>".into())]);

        let none = id_rows(&[]);
        let mut db = WriteDb::new(false);
        let handled = phases
            .handle(
                &given("add_todo"),
                &routed.data,
                &[set(&none)],
                &mut db,
                true,
            )
            .unwrap();
        let todo = given("add_todo").prefetch(()).random.id("todo");
        assert!(handled.status == "ok" && !handled.keep);
        assert!(handled.session == Session::SignIn(todo));
        let page = handled.page.as_ref().unwrap();
        let items = page.items().unwrap();
        assert!(items.len() == 1 && items[0].kind() == ItemKind::Html);
        assert!(items[0].text() == "<p>Added &lt;a&gt;.</p>");
        let answer = handle_answer(&handled, db);
        let writes = answer.writes.list();
        assert!(writes.len() == 1);
        let title = Value::Text("<a>".into());
        assert!(writes[0].parameters == [Value::Text(todo.to_string().into()), title]);

        let taken = id_rows(&[Some("0000000000000000000000000000000a")]);
        let mut db = WriteDb::new(false);
        let handled = phases.handle(&given("add_todo"), DATA, &[set(&taken)], &mut db, false);
        let handled = handled.unwrap();
        assert!(handled.status == "taken" && handled.page.is_none());
        assert!(handle_answer(&handled, db).writes.list().is_empty());
        ran = true;
    });
    assert!(ran);
}

#[test]
fn a_call_that_does_not_fit_the_action() {
    phases_of(add_todo, |phases| {
        let given = given("add_todo");
        let none = id_rows(&[]);
        let mut db = WriteDb::new(false);
        let two = phases.handle(&given, DATA, &[set(&none), set(&none)], &mut db, true);
        let refusal = two.unwrap_err();
        assert!(refusal.class == FailureClass::CallUnreadable);
        assert!(refusal.text == "2 row sets for a prefetch of 1 queries");

        let null = id_rows(&[None]);
        let refusal = phases
            .handle(&given, DATA, &[set(&null)], &mut db, true)
            .unwrap_err();
        assert!(refusal.class == FailureClass::Threw);
        assert!(
            refusal.text == "the prefetched rows, same, column \"id\": NULL where an id is read",
            "{refusal}"
        );
        let refusal = phases.handle(&given, "{\"titel\":\"a\"}", &[], &mut db, true);
        assert!(refusal.unwrap_err().text == "the action's data, title: missing");
        let mut db = PrefetchDb::new(ADD_TODO.keys);
        let refusal = phases
            .prefetch(&given, "{\"title\":1}", &mut db)
            .unwrap_err();
        assert!(
            refusal
                .text
                .contains("title: a number where a string is read")
        );
        assert!(db.declarations().queries().is_empty());
    });
}

// A handle's answers that are refused after it returns, and before its
// render runs: an action whose data names what its handle does.

fn answers_handle(ctx: &HandleCtx<AddTodo, Prefetched>, db: &mut WriteDb) -> Outcome<Status> {
    let user = Id::new(3).unwrap();
    let write = |db: &mut WriteDb| _ = db.execute("DELETE FROM a", params![]);
    match ctx.data.title.as_str() {
        "write_refuse" => {
            write(db);
            Outcome::new(Status::Taken)
        }
        "write_keep" => {
            write(db);
            Outcome::new(Status::Taken).keep()
        }
        "refuse" => Outcome::new(Status::Taken),
        "ok_keep" => Outcome::new(Status::Ok).keep(),
        "sign_in" => Outcome::new(Status::Ok).sign_in(user),
        "sign_out" => Outcome::new(Status::Ok).sign_out(),
        "revoke" => Outcome::new(Status::Ok).revoke(user),
        "revoke_sign_in" => Outcome::new(Status::Ok).revoke(user).sign_in(user),
        other => panic!("{other}: no such case"),
    }
}

fn answers_render(ctx: &RenderCtx<AddTodo, Prefetched, Status>) -> Html {
    let title = ctx.data.title.as_str();
    assert!(
        !["write_refuse", "ok_keep"].contains(&title),
        "{title}: rendered"
    );
    html!["<p>", title, "</p>"]
}

fn answers(call: &mut Call<'_>) {
    request(
        call,
        &ADD_TODO,
        route,
        prefetch,
        answers_handle,
        answers_render,
    );
}

#[test]
fn a_handle_saves_nothing_under_a_refusal_unless_kept() {
    phases_of(answers, |phases| {
        let none = id_rows(&[]);
        let handled = |case: &str, given: &Given| {
            let mut db = WriteDb::new(false);
            let data = format!("{{\"title\":\"{case}\"}}");
            let handled = phases.handle(given, &data, &[set(&none)], &mut db, true);
            handled.map(|handled| handle_answer(&handled, db))
        };
        let browser = given("add_todo");
        let refused = handled("write_refuse", &browser).unwrap_err();
        assert!(refused.class == FailureClass::Threw && refused.text.contains("keep()"));
        let kept = handled("write_keep", &browser).unwrap();
        assert!(kept.keep && kept.status == "taken" && kept.writes.list().len() == 1);
        // A refusal that wrote nothing needs no keep.
        assert!(handled("refuse", &browser).unwrap().status == "taken");
        // keep() beside ok is refused before the render runs.
        let refused = handled("ok_keep", &browser).unwrap_err();
        assert!(
            refused
                .text
                .contains("keep() is for a status that is not ok")
        );
        assert!(
            handled("sign_in", &browser).unwrap().session == Session::SignIn(Id::new(3).unwrap())
        );
    });
}

#[test]
fn no_browser_no_sign_in() {
    phases_of(answers, |phases| {
        let none = id_rows(&[]);
        let mut unattended = given("add_todo");
        unattended.context.visitor = None;
        for case in ["sign_in", "sign_out", "revoke_sign_in"] {
            let mut db = WriteDb::new(true);
            let data = format!("{{\"title\":\"{case}\"}}");
            let handled = phases.handle(&unattended, &data, &[set(&none)], &mut db, false);
            let refused = handled.unwrap_err();
            assert!(refused.class == FailureClass::Threw, "{case}");
            assert!(
                refused
                    .text
                    .starts_with("an action a worker submits or a cron has no browser")
            );
        }
        let mut db = WriteDb::new(true);
        let data = "{\"title\":\"revoke\"}";
        let handled = phases.handle(&unattended, data, &[set(&none)], &mut db, false);
        assert!(handled.unwrap().session == Session::Revoke(Id::new(3).unwrap()));
    });
}

// A live page, and a cron: the same glue, other contexts.

struct Count {
    count: i64,
}
struct Counted {
    count: Option<Count>,
}

fn live_route(_: &Request<'_>) -> Option<NoData> {
    Some(NoData)
}
fn live_prefetch(ctx: &LivePrefetchCtx<NoData>, db: &mut PrefetchDb) -> Counted {
    assert!(ctx.action == "count" && ctx.visitor == Id::new(1));
    Counted {
        count: db.query("SELECT count(*) AS count FROM todos", params![]),
    }
}
fn live_handle(ctx: &LiveHandleCtx<NoData, Counted>) -> Status {
    match ctx.prefetched.count {
        Some(_) => Status::Ok,
        None => Status::Taken,
    }
}
fn live_render(ctx: &LiveRenderCtx<NoData, Counted, Status>) -> crate::Page {
    let count = ctx
        .prefetched
        .count
        .as_ref()
        .map_or(-1, |count| count.count);
    let mut page = crate::Page::new();
    page.html(html!["<p id=\"n\">", count, "</p>"]).unwrap();
    page
}
impl Row for Count {
    fn read(c: &mut Cells<'_, '_>) -> Result<Count, ReadError> {
        Ok(Count {
            count: cell(c, "count")?,
        })
    }
}
fn counted(s: &mut Sets<'_, '_>) -> Result<Counted, ReadError> {
    Ok(Counted { count: one(s, 0)? })
}

const COUNT_KEY: Key = Key {
    name: "count",
    mode: QueryMode::Query,
    sql: "SELECT count(*) AS count FROM todos",
    parameters: 0,
    line: COUNT_LINE,
};

static COUNT: Glue<NoData, Counted, Status> = Glue {
    action: "count",
    data_read: no_data_read,
    data_write: no_data_write,
    keys: &[COUNT_KEY],
    rows: counted,
    status,
    statuses: &["ok", "taken"],
};

fn count(call: &mut Call<'_>) {
    live(
        call,
        &COUNT,
        live_route,
        live_prefetch,
        live_handle,
        live_render,
    );
}

fn sweep_prefetch(_: &PrefetchCtx<NoData>, db: &mut PrefetchDb) -> Counted {
    Counted {
        count: db.query("SELECT count(*) AS count FROM todos", params![]),
    }
}
fn sweep_handle(ctx: &HandleCtx<NoData, Counted>, db: &mut WriteDb) -> Status {
    db.execute("DELETE FROM todos WHERE at < ?1", params![ctx.now])
        .expect_any_rows();
    Status::Ok
}

static SWEEP: Glue<NoData, Counted, Status> = Glue {
    action: "count",
    data_read: no_data_read,
    data_write: no_data_write,
    keys: &[Key {
        line: SWEEP_LINE,
        ..COUNT_KEY
    }],
    rows: counted,
    status,
    statuses: &["ok", "taken"],
};

fn sweep(call: &mut Call<'_>) {
    submitted(call, &SWEEP, sweep_prefetch, sweep_handle);
}

fn expire_handle(_: &HandleCtx<NoData, Counted>, db: &mut WriteDb) -> Submitted<Status> {
    db.execute("DELETE FROM todos", params![]).expect_any_rows();
    Submitted::new(Status::Taken)
        .keep()
        .revoke(Id::new(8).unwrap())
}

fn expire(call: &mut Call<'_>) {
    submitted(call, &SWEEP, sweep_prefetch, expire_handle);
}

#[test]
fn a_live_page_and_a_cron() {
    phases_of(count, |phases| {
        let route = Route {
            method: Method::Get,
            pattern: "/count",
            query: &[],
        };
        let routed = phases.route(&route.request(Method::Get, "/count", "").unwrap());
        assert!(routed.unwrap().unwrap().data == "{}");
        let mut db = PrefetchDb::new(COUNT.keys);
        phases.prefetch(&given("count"), "{}", &mut db).unwrap();
        assert!(db.declarations().queries().len() == 1);
        // NoData is {} and nothing else.
        let refusal = phases
            .prefetch(&given("count"), "{\"a\":1}", &mut db)
            .unwrap_err();
        assert!(refusal.text.contains("a: not a field of the struct"));
        let mut bytes = vec![0, 1, 0, 5, b'c', b'o', b'u', b'n', b't', 0, 0, 0, 1, 1];
        bytes.extend_from_slice(&3i64.to_le_bytes());
        let mut db = WriteDb::new(false);
        let handled = phases.handle(&given("count"), "{}", &[set(&bytes)], &mut db, true);
        let page = handled.unwrap().page.unwrap();
        assert!(page.items().unwrap()[0].text() == "<p id=\"n\">3</p>");
    });
    phases_of(sweep, |phases| {
        let plan = phases.plan();
        assert!(!plan.routes && !plan.renders);
        let none = vec![0, 1, 0, 5, b'c', b'o', b'u', b'n', b't', 0, 0, 0, 0];
        let mut db = WriteDb::new(true);
        let handled = phases.handle(&given("count"), "{}", &[set(&none)], &mut db, false);
        assert!(handled.unwrap().status == "ok");
        let (writes, _) = db.into_parts();
        assert!(writes.list()[0].parameters == [Value::Integer(1_765_000_000_123)]);
    });
    phases_of(expire, |phases| {
        let none = vec![0, 1, 0, 5, b'c', b'o', b'u', b'n', b't', 0, 0, 0, 0];
        let mut cron = given("count");
        cron.context.visitor = None;
        let mut db = WriteDb::new(true);
        let handled = phases.handle(&cron, "{}", &[set(&none)], &mut db, false);
        let handled = handled.unwrap();
        assert!(handled.status == "taken" && handled.keep);
        assert!(handled.session == Session::Revoke(Id::new(8).unwrap()));
    });
}

// The row readers against the server's row sets (`row_sets.bin`).

static VECTOR: &[u8] = include_bytes!("../../../../vectors/row_sets.bin");

const VECTOR_KEYS: &[Key] = &[Key {
    name: "products",
    mode: QueryMode::QueryAll,
    sql: "SELECT id, name, price, data, score, note FROM products",
    parameters: 0,
    line: 1,
}];

const ONE_KEYS: &[Key] = &[Key {
    mode: QueryMode::Query,
    ..VECTOR_KEYS[0]
}];

#[derive(Debug, PartialEq)]
struct Product {
    id: i64,
    name: Option<String>,
    price: Option<i64>,
    data: Option<Vec<u8>>,
    score: Option<f64>,
    note: Option<String>,
}

impl Row for Product {
    fn read(c: &mut Cells<'_, '_>) -> Result<Product, ReadError> {
        Ok(Product {
            id: cell(c, "id")?,
            name: cell(c, "name")?,
            price: cell(c, "price")?,
            data: cell(c, "data")?,
            score: cell(c, "score")?,
            note: cell(c, "note")?,
        })
    }
}

/// A struct of two of the query's six columns: its read fails before
/// one is made.
#[derive(Debug)]
#[expect(
    dead_code,
    reason = "never read: the row has columns it has no field of"
)]
struct Named {
    id: i64,
    name: Option<String>,
}

impl Row for Named {
    fn read(c: &mut Cells<'_, '_>) -> Result<Named, ReadError> {
        Ok(Named {
            id: cell(c, "id")?,
            name: cell(c, "name")?,
        })
    }
}

#[test]
fn rows_read_as_the_server_wrote_them() {
    let rows = set(VECTOR);
    let sets = [rows];
    let mut read = Sets {
        sets: &sets,
        keys: VECTOR_KEYS,
        taken: 0,
    };
    // `price` is an integer in rows 0 and 1, a float in row 2: no one
    // field's type reads both.
    let error = many::<Product>(&mut read, 0).unwrap_err();
    assert!(error.at == "products, row 2, column \"price\"", "{error}");
    assert!(error.why == "a float where an integer is read");
    let mut read = Sets {
        sets: &sets,
        keys: VECTOR_KEYS,
        taken: 0,
    };
    let error = many::<Named>(&mut read, 0).unwrap_err();
    assert!(error.at == "products, row 0, column \"price\"", "{error}");
    assert!(error.why.contains("the row's struct has no field of it"));

    let mut read = Sets {
        sets: &sets,
        keys: ONE_KEYS,
        taken: 0,
    };
    let error = one::<Product>(&mut read, 0).unwrap_err();
    assert!(error.at == "products" && error.why == "a query of one row gave 4");

    // Rows 0 and 1 alone, read whole.
    let mut first = VECTOR.to_vec();
    let rows_at = 2 + [2, 4, 5, 4, 5, 4]
        .iter()
        .map(|name| 2 + name)
        .sum::<usize>();
    first[rows_at + 3] = 2;
    let cut = set_prefix(&first);
    let sets = [cut];
    let mut read = Sets {
        sets: &sets,
        keys: VECTOR_KEYS,
        taken: 0,
    };
    let products = many::<Product>(&mut read, 0).unwrap();
    assert!(products.len() == 2);
    assert!(
        products[0]
            == Product {
                id: 42,
                name: Some("Widget".into()),
                price: Some(-1),
                data: Some(vec![0xde, 0xad]),
                score: Some(f64::from_bits(0x4009_1eb8_51eb_851f)),
                note: None,
            }
    );
    assert!(products[1].name.as_deref() == Some("") && products[1].note.as_deref() == Some("b"));
    assert!(products[1].score.unwrap().to_bits() == (-0.0f64).to_bits());
}

/// The row set at the start of `bytes`, the rest left.
fn set_prefix(bytes: &[u8]) -> RowSet<'_> {
    RowSet::read(&mut Reader::new(bytes)).unwrap()
}
