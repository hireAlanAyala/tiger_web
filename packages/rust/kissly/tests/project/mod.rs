//! A project as the build writes it, for the loop's tests: its files and
//! their glue (4.7), its tables, and the lines the build reads (each
//! prefetch's queries, each `assert!`), taken from this file by
//! `line!()` beside them. `place_order` is the action of
//! `packages/vectors/frames.json`'s request: its route result and
//! declarations are the vector's, byte for byte. Its handle does what
//! the first line's quantity says (`Case`), each a way a phase fails.

#![allow(dead_code)] // Each test crate that holds this module uses a part.

use kissly::__kissly_glue::{
    self as glue, Assertions, Call, Cells, Glue, Key, Kind, Object, Operation, Out, QueryMode,
    ReadError, Route, Sets, Table, TableRoute, WorkerEntry, WorkerGlue, WorkerTable,
};
use kissly::failure::Refusal;
use kissly::prelude::*;
use kissly::value::list;

/// The id `place_order`'s route gives (the vector's).
pub const ORDER_ID: u128 = 0x100f_0e0d_0c0b_0a09_0807_0605_0403_0201;

pub struct Line {
    pub product_id: Id,
    pub quantity: i64,
}
pub struct PlaceOrder {
    pub items: Vec<Line>,
}
pub struct OrderRow {
    id: Id,
    status: String,
}
pub struct Product {
    id: Id,
    name: String,
    price_cents: i64,
}
pub struct Prefetched {
    order: Option<OrderRow>,
    products: Vec<Product>,
}
pub enum Status {
    Ok,
    Taken,
}

pub const ORDER_SQL: &str = "SELECT id, status FROM orders WHERE id = ?1";
pub const PRODUCTS_SQL: &str = "SELECT id, name, price_cents FROM products WHERE id IN \
                                (SELECT value FROM json_each(?1))";

pub fn place_route(req: &Request) -> Option<Routed<PlaceOrder>> {
    let body = req.json()?;
    let mut items = Vec::new();
    for item in body.get("items")?.items()? {
        let id = u128::from_str_radix(item.get("product_id")?.str()?, 16).ok()?;
        let quantity = item.get("quantity")?.i64()?;
        items.push(Line {
            product_id: Id::new(id)?,
            quantity,
        });
    }
    Some(Routed::new(PlaceOrder { items }).id(Id::new(ORDER_ID)?))
}

pub fn place_prefetch(ctx: &PrefetchCtx<PlaceOrder>, db: &mut PrefetchDb) -> Prefetched {
    let first = ctx.data.items.first().map(|line| line.product_id);
    let ids: Vec<Id> = ctx.data.items.iter().map(|line| line.product_id).collect();
    Prefetched {
        order: db.query(ORDER_SQL, params![first]),
        products: db.query_all(PRODUCTS_SQL, params![list(&ids).unwrap()]),
    }
}
pub const PLACE_LINE: u32 = line!() - 4;

/// What `place_order`'s handle does, by the first line's quantity.
pub mod case {
    pub const OK: i64 = 3;
    pub const THREW: i64 = 100;
    pub const ASSERTION: i64 = 101;
    pub const LIMIT: i64 = 102;
    pub const UNKEPT: i64 = 103;
    pub const CAUGHT: i64 = 104;
    pub const FORGED: i64 = 105;
    pub const DROP_PANICS: i64 = 106;
    pub const RENDER_THREW: i64 = 107;
    pub const RESUMED: i64 = 108;
    pub const PAYLOAD_DROP_PANICS: i64 = 109;
    pub const HOOK_REPLACED: i64 = 110;
    pub const HOOK_REPLACED_QUIETLY: i64 = 111;
    pub const KEPT: i64 = 112;
    pub const UNWIND_DROP_PANICS: i64 = 113;
    pub const CAUGHT_THEN_THREW: i64 = 114;
    pub const LONG: i64 = 115;
}

fn positive(quantity: i64) {
    assert!(quantity < 0 || quantity == case::OK || quantity >= case::THREW);
    assert!(quantity != case::ASSERTION);
}
pub const ASSERT_LINE: u32 = line!() - 3;

/// An index out of range, on the line `THREW_LINE`.
fn threw(products: &[Product]) -> i64 {
    products[products.len() + 3].price_cents
}
pub const THREW_LINE: u32 = line!() - 2;

/// The length of `LONG`'s message.
pub const LONG_MESSAGE: usize = 100_000;

struct PanicsOnDrop;

impl Drop for PanicsOnDrop {
    fn drop(&mut self) {
        panic!("dropped");
    }
}

fn place_handle(ctx: &HandleCtx<PlaceOrder, Prefetched>, db: &mut WriteDb) -> Outcome<Status> {
    let quantity = ctx.data.items.first().map_or(0, |line| line.quantity);
    positive(quantity);
    let products = &ctx.prefetched.products;
    let write = |db: &mut WriteDb| _ = db.execute("DELETE FROM holds", params![]);
    match quantity {
        case::THREW => _ = threw(products),
        case::LIMIT => (0..22).for_each(|_| write(db)),
        case::UNKEPT => {
            write(db);
            return Outcome::new(Status::Taken);
        }
        case::KEPT => {
            write(db);
            return Outcome::new(Status::Taken).keep();
        }
        case::CAUGHT => _ = std::panic::catch_unwind(|| positive(case::ASSERTION)),
        case::CAUGHT_THEN_THREW => {
            _ = std::panic::catch_unwind(|| positive(case::ASSERTION));
            _ = threw(products);
        }
        case::LONG => panic!("{}", "é".repeat(LONG_MESSAGE / 2)),
        case::FORGED => std::panic::panic_any(Refusal::limit("forged")),
        case::DROP_PANICS => drop(PanicsOnDrop),
        case::RESUMED => std::panic::resume_unwind(Box::new(1)),
        case::PAYLOAD_DROP_PANICS => std::panic::panic_any(PanicsOnDrop),
        case::HOOK_REPLACED => {
            std::panic::set_hook(Box::new(|_| {}));
            panic!("hidden");
        }
        case::HOOK_REPLACED_QUIETLY => std::panic::set_hook(Box::new(|_| {})),
        case::UNWIND_DROP_PANICS => {
            let _dropped = PanicsOnDrop;
            panic!("unwinding");
        }
        _ => {}
    }
    let order = ctx.random.id("order");
    db.execute(
        "INSERT INTO orders (id, status, now) VALUES (?1, ?2, ?3)",
        params![order, "placed", ctx.now],
    );
    let taken = ctx
        .prefetched
        .order
        .as_ref()
        .is_some_and(|o| o.status == "taken");
    Outcome::new(if taken { Status::Taken } else { Status::Ok }).sign_in(order)
}

fn place_render(ctx: &RenderCtx<PlaceOrder, Prefetched, Status>) -> Html {
    let quantity = ctx.data.items.first().map_or(0, |line| line.quantity);
    assert!(quantity != case::RENDER_THREW, "rendered");
    let names: Vec<&str> = ctx
        .prefetched
        .products
        .iter()
        .map(|p| p.name.as_str())
        .collect();
    match ctx.status {
        Status::Ok => html![
            "<p>",
            names.join(", "),
            " for ",
            ctx.random.int("n", 9),
            "</p>"
        ],
        Status::Taken => html!["<p>Taken.</p>"],
    }
}

fn line_read(o: &mut Object) -> Result<Line, ReadError> {
    Ok(Line {
        product_id: glue::field(o, "product_id")?,
        quantity: glue::field(o, "quantity")?,
    })
}
fn line_write(d: &Line, out: &mut Out) {
    glue::field_write(out, "product_id", &d.product_id);
    glue::field_write(out, "quantity", &d.quantity);
}
fn place_read(o: &mut Object) -> Result<PlaceOrder, ReadError> {
    Ok(PlaceOrder {
        items: glue::field_with(o, "items", |v| glue::vec(v, |v| glue::object(v, line_read)))?,
    })
}
fn place_write(d: &PlaceOrder, out: &mut Out) {
    glue::field_write_with(out, "items", |out| {
        glue::vec_write(out, &d.items, |line, out| {
            glue::object_write(out, |out| line_write(line, out));
        });
    });
}
impl glue::Row for OrderRow {
    fn read(c: &mut Cells) -> Result<OrderRow, ReadError> {
        Ok(OrderRow {
            id: glue::cell(c, "id")?,
            status: glue::cell(c, "status")?,
        })
    }
}
impl glue::Row for Product {
    fn read(c: &mut Cells) -> Result<Product, ReadError> {
        Ok(Product {
            id: glue::cell(c, "id")?,
            name: glue::cell(c, "name")?,
            price_cents: glue::cell(c, "price_cents")?,
        })
    }
}
fn place_rows(s: &mut Sets) -> Result<Prefetched, ReadError> {
    Ok(Prefetched {
        order: glue::one(s, 0)?,
        products: glue::many(s, 1)?,
    })
}
fn status(s: &Status) -> &'static str {
    match s {
        Status::Ok => "ok",
        Status::Taken => "taken",
    }
}

pub const PLACE_KEYS: &[Key] = &[
    Key {
        name: "order",
        mode: QueryMode::Query,
        sql: ORDER_SQL,
        parameters: 1,
        line: PLACE_LINE,
    },
    Key {
        name: "products",
        mode: QueryMode::QueryAll,
        sql: PRODUCTS_SQL,
        parameters: 1,
        line: PLACE_LINE + 1,
    },
];

pub static PLACE_ORDER: Glue<PlaceOrder, Prefetched, Status> = Glue {
    action: "place_order",
    data_read: place_read,
    data_write: place_write,
    keys: PLACE_KEYS,
    rows: place_rows,
    status,
    statuses: &["ok", "taken"],
};

fn place_order(call: &mut Call) {
    glue::request(
        call,
        &PLACE_ORDER,
        place_route,
        place_prefetch,
        place_handle,
        place_render,
    );
}

/// `place_order` as a build of another reading would hand it over: its
/// plan's lines one off, as a binary whose prefetch is not the one the
/// build read.
static MOVED: Glue<PlaceOrder, Prefetched, Status> = Glue {
    action: "moved",
    data_read: place_read,
    data_write: place_write,
    keys: &[
        Key {
            line: PLACE_LINE + 1,
            ..PLACE_KEYS[0]
        },
        Key {
            line: PLACE_LINE + 2,
            ..PLACE_KEYS[1]
        },
    ],
    rows: place_rows,
    status,
    statuses: &["ok", "taken"],
};

fn moved(call: &mut Call) {
    glue::request(
        call,
        &MOVED,
        place_route,
        place_prefetch,
        place_handle,
        place_render,
    );
}

// `quote`: its route shares place_order's pattern and declines but for
// `?quote`, so a one-trip CALL the server named it for goes to
// place_order's.

fn quote_route(req: &Request) -> Option<NoData> {
    req.param("quote").map(|_| NoData)
}
fn quote_prefetch(_: &PrefetchCtx<NoData>, _: &mut PrefetchDb) -> NoRows {
    NoRows
}
fn quote_handle(_: &HandleCtx<NoData, NoRows>, _: &mut WriteDb) -> Status {
    Status::Ok
}
fn quote_render(_: &RenderCtx<NoData, NoRows, Status>) -> Html {
    html!["<p>A quote.</p>"]
}
pub struct NoRows;
fn no_rows(_: &mut Sets) -> Result<NoRows, ReadError> {
    Ok(NoRows)
}

const NO_ROWS: Glue<NoData, NoRows, Status> = Glue {
    action: "quote",
    data_read: glue::no_data_read,
    data_write: glue::no_data_write,
    keys: &[],
    rows: no_rows,
    status,
    statuses: &["ok", "taken"],
};

static QUOTE: Glue<NoData, NoRows, Status> = NO_ROWS;

fn quote(call: &mut Call) {
    glue::request(
        call,
        &QUOTE,
        quote_route,
        quote_prefetch,
        quote_handle,
        quote_render,
    );
}

// A cron, and an action only a worker names.

fn sweep_handle(ctx: &HandleCtx<NoData, NoRows>, db: &mut WriteDb) -> Status {
    db.execute("DELETE FROM holds WHERE at < ?1", params![ctx.now])
        .expect_any_rows();
    Status::Ok
}

static SWEEP: Glue<NoData, NoRows, Status> = Glue {
    action: "sweep",
    ..NO_ROWS
};

fn sweep(call: &mut Call) {
    glue::submitted(call, &SWEEP, quote_prefetch, sweep_handle);
}

pub struct Refunded {
    pub amount: i64,
}
fn refunded_read(o: &mut Object) -> Result<Refunded, ReadError> {
    Ok(Refunded {
        amount: glue::field(o, "amount")?,
    })
}
fn refunded_write(d: &Refunded, out: &mut Out) {
    glue::field_write(out, "amount", &d.amount);
}
pub struct Charge {
    pub amount: i64,
}
fn charge_read(o: &mut Object) -> Result<Charge, ReadError> {
    Ok(Charge {
        amount: glue::field(o, "amount")?,
    })
}
fn charge_write(d: &Charge, out: &mut Out) {
    glue::field_write(out, "amount", &d.amount);
}

#[allow(non_upper_case_globals)]
pub mod worker {
    use kissly::__kissly_glue as glue;
    pub const charge_payment: kissly::Worker<super::Charge> =
        glue::worker_name("charge_payment", super::charge_write);
}

fn refunded_handle(ctx: &HandleCtx<Refunded, NoRows>, db: &mut WriteDb) -> Submitted<Status> {
    let id = ctx.id.expect("a dispatch's id");
    for _ in 0..ctx.data.amount {
        db.dispatch(worker::charge_payment, id, &Charge { amount: 1 });
    }
    Submitted::new(Status::Ok)
}
fn refunded_prefetch(_: &PrefetchCtx<Refunded>, _: &mut PrefetchDb) -> NoRows {
    NoRows
}

static REFUNDED: Glue<Refunded, NoRows, Status> = Glue {
    action: "refunded",
    data_read: refunded_read,
    data_write: refunded_write,
    keys: &[],
    rows: no_rows,
    status,
    statuses: &["ok", "taken"],
};

fn refunded(call: &mut Call) {
    glue::submitted(call, &REFUNDED, refunded_prefetch, refunded_handle);
}

pub const FILE: &str = file!();

/// Another file of the project has an `assert!` on `THREW_LINE`: a
/// panic on that line of this file is not it.
pub const ELSEWHERE: &str = "tests/project/elsewhere.rs";

static ASSERTIONS: &[Assertions] = &[
    Assertions {
        file: ELSEWHERE,
        lines: &[THREW_LINE],
    },
    Assertions {
        file: FILE,
        lines: &[ASSERT_LINE, ASSERT_LINE + 1],
    },
];

const fn operation(name: &'static str, value: u16, kind: Kind, run: fn(&mut Call)) -> Operation {
    Operation {
        name,
        value,
        kind,
        named: false,
        run,
    }
}

const fn route(action: &'static str, method: Method, pattern: &'static str) -> TableRoute {
    TableRoute {
        route: Route {
            method,
            pattern,
            query: &["coupon", "quote"],
        },
        action,
    }
}

pub const PLACE_ORDER_VALUE: u16 = 276;
pub const QUOTE_VALUE: u16 = 2;
pub const SWEEP_VALUE: u16 = 4;
pub const REFUNDED_VALUE: u16 = 6;
pub const MOVED_VALUE: u16 = 7;

pub static TABLE: Table = Table {
    operations: &[
        operation("place_order", PLACE_ORDER_VALUE, Kind::Request, place_order),
        operation("quote", QUOTE_VALUE, Kind::Request, quote),
        operation("sweep", SWEEP_VALUE, Kind::Cron, sweep),
        Operation {
            named: true,
            ..operation("refunded", REFUNDED_VALUE, Kind::Submitted, refunded)
        },
        operation("moved", MOVED_VALUE, Kind::Request, moved),
    ],
    routes: &[
        route("quote", Method::Post, "/orders"),
        route("place_order", Method::Post, "/orders"),
        route("moved", Method::Post, "/moved"),
    ],
    body_max: 4_096,
    assertions: ASSERTIONS,
    dependencies: false,
};

/// The same, in a project that lists dependencies: the hook is checked
/// after every phase.
pub static DEPENDENT: Table = Table {
    operations: TABLE.operations,
    routes: TABLE.routes,
    body_max: 4_096,
    assertions: ASSERTIONS,
    dependencies: true,
};

// The workers crate: `charge_payment`, the vectors' worker, and others
// that each do one thing a run can do.

struct Stock {
    id: Id,
    inventory: i64,
}
impl glue::Row for Stock {
    fn read(c: &mut Cells) -> Result<Stock, ReadError> {
        Ok(Stock {
            id: glue::cell(c, "id")?,
            inventory: glue::cell(c, "inventory")?,
        })
    }
}
pub struct Charged {
    pub charge: String,
    pub amount: i64,
}
fn charged_write(d: &Charged, out: &mut Out) {
    glue::field_write(out, "charge", &d.charge);
    glue::field_write(out, "amount", &d.amount);
}

#[allow(non_upper_case_globals)]
pub mod action {
    use kissly::__kissly_glue as glue;
    pub const charged: kissly::Action<super::Charged> =
        glue::action_name("charged", super::charged_write);
    pub const unknown: kissly::Action<super::Charged> =
        glue::action_name("unknown", super::charged_write);
}

pub const STOCK_SQL: &str = "SELECT id, inventory FROM products WHERE id = ?1 AND price_cents > ?2";
pub const PRODUCT: u128 = 0x8f2c_1b0a_99e1_4d3f_8a7b_6c5d_4e3f_2a1b;

/// By its amount: 4999 the vectors' run; 1 a run that queries once and
/// names nothing; 64 and 65 that many queries; -1 a panic; -2 an
/// action the registry has not; -3 a hook replaced and a panic caught;
/// -4 a hook replaced; -5 an assertion; -6 a panic of a long message.
/// A query the server stops ends the run.
fn charge(ctx: &WorkerCtx<Charge>, db: &mut WorkerDb) -> Named {
    let product = Id::new(PRODUCT).unwrap();
    let mut asked = 0;
    let queries = if matches!(ctx.data.amount, 64 | 65) {
        ctx.data.amount
    } else {
        1
    };
    while asked < queries {
        match db.query::<Stock>(STOCK_SQL, params![product, 12.5]) {
            Ok(Some(stock)) => assert!(stock.id == product && stock.inventory == 7),
            Ok(None) => {}
            Err(QueryError::Stopped) => return Named::none(),
            Err(QueryError::Failed(why)) => panic!("{why}"),
        }
        asked += 1;
    }
    let charged = Charged {
        charge: "ch_1".to_owned(),
        amount: ctx.data.amount,
    };
    match ctx.data.amount {
        -1 => panic!("card declined"),
        // The workers crate has no lints: a run can set the hook, and
        // catch its own panic.
        -3 => {
            std::panic::set_hook(Box::new(|_| {}));
            _ = std::panic::catch_unwind(|| panic!("hidden"));
            Named::action(action::charged, ctx.id, charged)
        }
        -4 => {
            std::panic::set_hook(Box::new(|_| {}));
            Named::none()
        }
        -5 => {
            positive(case::ASSERTION);
            Named::none()
        }
        -6 => panic!("{}", "x".repeat(LONG_MESSAGE)),
        -2 => Named::action(action::unknown, ctx.id, charged),
        4999 => Named::action(action::charged, ctx.id, charged),
        _ => Named::none(),
    }
}

static CHARGE: WorkerGlue<Charge> = WorkerGlue {
    worker: "charge_payment",
    timeout_ms: 30_000,
    data_read: charge_read,
};

fn charge_payment(call: &mut Call) {
    glue::worker(call, &CHARGE, charge);
}

pub static WORKERS: WorkerTable = WorkerTable {
    workers: &[WorkerEntry {
        name: "charge_payment",
        run: charge_payment,
    }],
    registry: &[
        ("root", 0),
        ("quote", 2),
        ("sweep", 4),
        ("refunded", 6),
        ("charged", 17),
        ("place_order", 276),
    ],
    assertions: ASSERTIONS,
};
