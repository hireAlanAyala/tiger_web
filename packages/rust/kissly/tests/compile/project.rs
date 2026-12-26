// expect: ok
//
// A project's crate root as the build writes it (design 4.7), with the
// developer's files written in place of their `include!`: 4.3's
// `todos.rs`, an `orders.rs` with rows in an Option and a Vec, nested
// data, a dispatch and an Outcome, a live page, a cron, and a worker.
// Compiled against the SDK with every warning an error: what the
// emitter (R8b) writes, and what a developer writes, build.
#![deny(warnings)]

pub mod todos {
    #[allow(unused_imports)]
    use kissly::prelude::*;

    pub struct AddTodo {
        pub title: String,
    }
    pub struct TodoId {
        pub id: Id,
    }
    pub struct Prefetched {
        pub same: Option<TodoId>,
    }
    pub enum Status {
        Ok,
        Taken,
    }

    // [route] .add_todo
    // match POST /todos
    pub fn route(req: &Request) -> Option<AddTodo> {
        let body = req.json()?;
        Some(AddTodo {
            title: body.text("title")?.to_owned(),
        })
    }

    // [prefetch] .add_todo
    pub fn prefetch(ctx: &PrefetchCtx<AddTodo>, db: &mut PrefetchDb) -> Prefetched {
        Prefetched {
            same: db.query("SELECT id FROM todos WHERE title = ?1", params![ctx.data.title]),
        }
    }

    // [handle] .add_todo
    pub fn handle(ctx: &HandleCtx<AddTodo, Prefetched>, db: &mut WriteDb) -> Status {
        if ctx.prefetched.same.is_some() {
            return Status::Taken;
        }
        assert!(!ctx.data.title.is_empty());
        db.execute(
            "INSERT INTO todos (id, title) VALUES (?1, ?2)",
            params![ctx.random.id("todo"), ctx.data.title],
        );
        Status::Ok
    }

    // [render] .add_todo
    pub fn render(ctx: &RenderCtx<AddTodo, Prefetched, Status>) -> Html {
        match ctx.status {
            Status::Ok => html!["<p>Added ", ctx.data.title, ".</p>"],
            Status::Taken => html!["<p>Already on your list.</p>"],
        }
    }

    #[doc(hidden)]
    pub mod __kissly {
        use super::*;
        use kissly::__kissly_glue::{
            self as glue, Call, Cells, Glue, Key, Object, Out, QueryMode, ReadError, Sets,
        };
        fn data_read(o: &mut Object) -> Result<AddTodo, ReadError> {
            Ok(AddTodo { title: glue::field(o, "title")? })
        }
        fn data_write(d: &AddTodo, out: &mut Out) {
            let AddTodo { title } = d;
            glue::field_write(out, "title", title);
        }
        impl glue::Row for TodoId {
            fn read(c: &mut Cells) -> Result<TodoId, ReadError> {
                Ok(TodoId { id: glue::cell(c, "id")? })
            }
        }
        fn rows(s: &mut Sets) -> Result<Prefetched, ReadError> {
            Ok(Prefetched { same: glue::one(s, 0)? })
        }
        fn status(s: &Status) -> &'static str {
            match s {
                Status::Ok => "ok",
                Status::Taken => "taken",
            }
        }
        pub static ADD_TODO: Glue<AddTodo, Prefetched, Status> = Glue {
            action: "add_todo",
            data_read,
            data_write,
            keys: &[Key {
                name: "same",
                mode: QueryMode::Query,
                sql: "SELECT id FROM todos WHERE title = ?1",
                parameters: 1,
                line: 41,
            }],
            rows,
            status,
            statuses: &["ok", "taken"],
        };
        pub fn add_todo(call: &mut Call) {
            glue::request(call, &ADD_TODO, route, prefetch, handle, render)
        }
    }
}

pub mod orders {
    #[allow(unused_imports)]
    use kissly::prelude::*;
    #[allow(unused_imports)]
    use crate::worker;
    use std::collections::BTreeMap;

    // Private, with private fields: the glue is a child module.
    struct Order {
        id: Id,
        total: i64,
        note: Option<String>,
    }
    struct Line {
        sku: String,
        count: u32,
    }
    pub struct Cancel {
        reason: Option<String>,
        tags: BTreeMap<String, i64>,
    }
    pub struct Prefetched {
        order: Option<Order>,
        lines: Vec<Line>,
    }
    pub enum Status {
        Ok,
        NotFound,
        TooLate,
    }
    pub struct Refund {
        pub amount: i64,
        pub lines: Vec<RefundLine>,
    }
    pub struct RefundLine {
        pub sku: String,
        pub count: u32,
    }
    pub struct Refunded {
        pub amount: i64,
    }

    // [route] .cancel_order
    // match POST /orders/:id/cancel
    pub fn route(req: &Request) -> Option<Routed<Cancel>> {
        let id = req.param("id")?;
        let id = Id::new(u128::from_str_radix(id, 16).ok()?)?;
        let data = Cancel { reason: None, tags: BTreeMap::new() };
        Some(Routed::new(data).id(id))
    }

    // [prefetch] .cancel_order
    pub fn prefetch(ctx: &PrefetchCtx<Cancel>, db: &mut PrefetchDb) -> Prefetched {
        Prefetched {
            order: db.query("SELECT id, total, note FROM orders WHERE id = ?1", params![ctx.id]),
            lines: db.query_all(
                "SELECT sku, count FROM lines WHERE order_id = ?1 LIMIT 8",
                params![ctx.id],
            ),
        }
    }

    // [handle] .cancel_order
    pub fn handle(ctx: &HandleCtx<Cancel, Prefetched>, db: &mut WriteDb) -> Outcome<Status> {
        let Some(order) = &ctx.prefetched.order else {
            return Outcome::new(Status::NotFound);
        };
        if order.note.is_some() || ctx.data.reason.is_some() || !ctx.data.tags.is_empty() {
            return Outcome::new(Status::TooLate).keep();
        }
        db.execute("UPDATE orders SET cancelled = 1 WHERE id = ?1", params![order.id])
            .expect_rows(1);
        db.execute("DELETE FROM holds WHERE order_id = ?1", params![order.id]).expect_any_rows();
        let lines = ctx.prefetched.lines.iter();
        let refund = Refund {
            amount: order.total,
            lines: lines
                .map(|line| RefundLine { sku: line.sku.clone(), count: line.count })
                .collect(),
        };
        db.dispatch(worker::refund_payment, order.id, &refund);
        Outcome::new(Status::Ok).sign_out()
    }

    // [render] .cancel_order
    pub fn render(ctx: &RenderCtx<Cancel, Prefetched, Status>) -> Page {
        let mut page = Page::new();
        let text = match ctx.status {
            Status::Ok => "Cancelled.",
            Status::NotFound => "No such order.",
            Status::TooLate => "Too late to cancel.",
        };
        // A limit refused here stays refused on the page.
        let _ = page.html_at(Place::Append, "#orders", html!["<p>", text, "</p>"]);
        let _ = page.signals(Signals::new().int("lines", ctx.prefetched.lines.len() as i64));
        page
    }

    #[doc(hidden)]
    pub mod __kissly {
        use super::*;
        use kissly::__kissly_glue::{
            self as glue, Call, Cells, Glue, Key, Object, Out, QueryMode, ReadError, Sets,
        };
        fn data_read(o: &mut Object) -> Result<Cancel, ReadError> {
            Ok(Cancel { reason: glue::field(o, "reason")?, tags: glue::field(o, "tags")? })
        }
        fn data_write(d: &Cancel, out: &mut Out) {
            let Cancel { reason, tags } = d;
            glue::field_write(out, "reason", reason);
            glue::field_write(out, "tags", tags);
        }
        impl glue::Row for Order {
            fn read(c: &mut Cells) -> Result<Order, ReadError> {
                Ok(Order {
                    id: glue::cell(c, "id")?,
                    total: glue::cell(c, "total")?,
                    note: glue::cell(c, "note")?,
                })
            }
        }
        impl glue::Row for Line {
            fn read(c: &mut Cells) -> Result<Line, ReadError> {
                Ok(Line { sku: glue::cell(c, "sku")?, count: glue::cell(c, "count")? })
            }
        }
        fn rows(s: &mut Sets) -> Result<Prefetched, ReadError> {
            Ok(Prefetched { order: glue::one(s, 0)?, lines: glue::many(s, 1)? })
        }
        fn status(s: &Status) -> &'static str {
            match s {
                Status::Ok => "ok",
                Status::NotFound => "not_found",
                Status::TooLate => "too_late",
            }
        }
        pub static CANCEL_ORDER: Glue<Cancel, Prefetched, Status> = Glue {
            action: "cancel_order",
            data_read,
            data_write,
            keys: &[
                Key {
                    name: "order",
                    mode: QueryMode::Query,
                    sql: "SELECT id, total, note FROM orders WHERE id = ?1",
                    parameters: 1,
                    line: 169,
                },
                Key {
                    name: "lines",
                    mode: QueryMode::QueryAll,
                    sql: "SELECT sku, count FROM lines WHERE order_id = ?1 LIMIT 8",
                    parameters: 1,
                    line: 170,
                },
            ],
            rows,
            status,
            statuses: &["ok", "not_found", "too_late"],
        };
        pub fn cancel_order(call: &mut Call) {
            glue::request(call, &CANCEL_ORDER, route, prefetch, handle, render)
        }
        fn refund_line_read(o: &mut Object) -> Result<RefundLine, ReadError> {
            Ok(RefundLine { sku: glue::field(o, "sku")?, count: glue::field(o, "count")? })
        }
        fn refund_line_write(d: &RefundLine, out: &mut Out) {
            let RefundLine { sku, count } = d;
            glue::field_write(out, "sku", sku);
            glue::field_write(out, "count", count);
        }
        pub fn refund_read(o: &mut Object) -> Result<Refund, ReadError> {
            Ok(Refund {
                amount: glue::field(o, "amount")?,
                lines: glue::field_with(o, "lines", |v| {
                    glue::vec(v, |v| glue::object(v, refund_line_read))
                })?,
            })
        }
        pub fn refund_write(d: &Refund, out: &mut Out) {
            let Refund { amount, lines } = d;
            glue::field_write(out, "amount", amount);
            glue::field_write_with(out, "lines", |out| {
                glue::vec_write(out, lines, |line, out| {
                    glue::object_write(out, |out| refund_line_write(line, out))
                })
            });
        }
        pub fn refunded_write(d: &Refunded, out: &mut Out) {
            let Refunded { amount } = d;
            glue::field_write(out, "amount", amount);
        }
    }
}

pub mod stock {
    #[allow(unused_imports)]
    use kissly::prelude::*;

    pub struct Item {
        pub count: i64,
    }
    pub struct Prefetched {
        pub item: Option<Item>,
    }
    pub enum Status {
        Ok,
    }

    // [route] .stock
    // match GET /stock/:id
    // live
    pub fn route(req: &Request) -> Option<Routed<NoData>> {
        let id = Id::new(u128::from_str_radix(req.param("id")?, 16).ok()?)?;
        Some(Routed::new(NoData).id(id))
    }

    // [prefetch] .stock
    pub fn prefetch(ctx: &LivePrefetchCtx<NoData>, db: &mut PrefetchDb) -> Prefetched {
        Prefetched { item: db.query("SELECT count FROM stock WHERE id = ?1", params![ctx.id]) }
    }

    // [handle] .stock
    pub fn handle(_: &LiveHandleCtx<NoData, Prefetched>) -> Status {
        Status::Ok
    }

    // [render] .stock
    pub fn render(ctx: &LiveRenderCtx<NoData, Prefetched, Status>) -> Html {
        let count = ctx.prefetched.item.as_ref().map_or(0, |item| item.count);
        html!["<p id=\"stock\">", count, " left</p>"]
    }

    #[doc(hidden)]
    pub mod __kissly {
        use super::*;
        use kissly::__kissly_glue::{
            self as glue, Call, Cells, Glue, Key, QueryMode, ReadError, Sets,
        };
        impl glue::Row for Item {
            fn read(c: &mut Cells) -> Result<Item, ReadError> {
                Ok(Item { count: glue::cell(c, "count")? })
            }
        }
        fn rows(s: &mut Sets) -> Result<Prefetched, ReadError> {
            Ok(Prefetched { item: glue::one(s, 0)? })
        }
        fn status(s: &Status) -> &'static str {
            match s {
                Status::Ok => "ok",
            }
        }
        pub static STOCK: Glue<NoData, Prefetched, Status> = Glue {
            action: "stock",
            data_read: glue::no_data_read,
            data_write: glue::no_data_write,
            keys: &[Key {
                name: "item",
                mode: QueryMode::Query,
                sql: "SELECT count FROM stock WHERE id = ?1",
                parameters: 1,
                line: 335,
            }],
            rows,
            status,
            statuses: &["ok"],
        };
        pub fn stock(call: &mut Call) {
            glue::live(call, &STOCK, route, prefetch, handle, render)
        }
    }
}

pub mod sweep {
    #[allow(unused_imports)]
    use kissly::prelude::*;

    pub struct Prefetched {}
    pub enum Status {
        Ok,
    }

    // [prefetch] .sweep
    // cron every 1h
    pub fn prefetch(_: &PrefetchCtx<NoData>, _: &mut PrefetchDb) -> Prefetched {
        Prefetched {}
    }

    // [handle] .sweep
    pub fn handle(ctx: &HandleCtx<NoData, Prefetched>, db: &mut WriteDb) -> Status {
        db.execute("DELETE FROM sessions WHERE ends < ?1", params![ctx.now]).expect_any_rows();
        Status::Ok
    }

    #[doc(hidden)]
    pub mod __kissly {
        use super::*;
        use kissly::__kissly_glue::{self as glue, Call, Glue, ReadError, Sets};
        fn rows(_: &mut Sets) -> Result<Prefetched, ReadError> {
            Ok(Prefetched {})
        }
        fn status(s: &Status) -> &'static str {
            match s {
                Status::Ok => "ok",
            }
        }
        pub static SWEEP: Glue<NoData, Prefetched, Status> = Glue {
            action: "sweep",
            data_read: glue::no_data_read,
            data_write: glue::no_data_write,
            keys: &[],
            rows,
            status,
            statuses: &["ok"],
        };
        pub fn sweep(call: &mut Call) {
            glue::submitted(call, &SWEEP, prefetch, handle)
        }
    }
}

// The action the worker names: a submitted action, which has no
// browser (`Submitted`: keep and revoke, no sign-in).
pub mod refunds {
    #[allow(unused_imports)]
    use kissly::prelude::*;
    use crate::orders::Refunded;

    pub struct Prefetched {}
    pub enum Status {
        Ok,
        TooMuch,
    }

    // [prefetch] .payment_refunded
    pub fn prefetch(_: &PrefetchCtx<Refunded>, _: &mut PrefetchDb) -> Prefetched {
        Prefetched {}
    }

    // [handle] .payment_refunded
    pub fn handle(ctx: &HandleCtx<Refunded, Prefetched>, db: &mut WriteDb) -> Submitted<Status> {
        let amount = ctx.data.amount;
        db.execute("INSERT INTO refunds (id, amount) VALUES (?1, ?2)", params![ctx.id, amount]);
        match (amount > 1_000, ctx.id) {
            (true, Some(id)) => Submitted::new(Status::TooMuch).keep().revoke(id),
            _ => Submitted::new(Status::Ok),
        }
    }

    #[doc(hidden)]
    pub mod __kissly {
        use super::*;
        use kissly::__kissly_glue::{self as glue, Call, Glue, Object, ReadError, Sets};
        fn data_read(o: &mut Object) -> Result<Refunded, ReadError> {
            Ok(Refunded { amount: glue::field(o, "amount")? })
        }
        fn rows(_: &mut Sets) -> Result<Prefetched, ReadError> {
            Ok(Prefetched {})
        }
        fn status(s: &Status) -> &'static str {
            match s {
                Status::Ok => "ok",
                Status::TooMuch => "too_much",
            }
        }
        pub static PAYMENT_REFUNDED: Glue<Refunded, Prefetched, Status> = Glue {
            action: "payment_refunded",
            data_read,
            data_write: crate::orders::__kissly::refunded_write,
            keys: &[],
            rows,
            status,
            statuses: &["ok", "too_much"],
        };
        pub fn payment_refunded(call: &mut Call) {
            glue::submitted(call, &PAYMENT_REFUNDED, prefetch, handle)
        }
    }
}

/// A worker's name, as a value that carries the worker's data type.
#[allow(non_upper_case_globals)]
pub mod worker {
    use kissly::__kissly_glue as glue;
    pub const refund_payment: kissly::Worker<crate::orders::Refund> =
        glue::worker_name("refund_payment", crate::orders::__kissly::refund_write);
}

/// An action a worker may name, the same way.
#[allow(non_upper_case_globals)]
pub mod action {
    use kissly::__kissly_glue as glue;
    pub const payment_refunded: kissly::Action<crate::orders::Refunded> =
        glue::action_name("payment_refunded", crate::orders::__kissly::refunded_write);
}

// The workers crate's file (`workers/src/pay.rs`), here as a module.
pub mod pay {
    #[allow(unused_imports)]
    use kissly::prelude::*;
    #[allow(unused_imports)]
    use crate::action;
    use crate::orders::{Refund, Refunded};

    struct Customer {
        email: String,
        refunds: i64,
    }

    // [worker] .refund_payment
    // timeout 30s
    pub fn refund(ctx: &WorkerCtx<Refund>, db: &mut WorkerDb) -> Named {
        if ctx.signal.stopped() || ctx.timeout_ms < 1_000 {
            return Named::none();
        }
        let customer = db.query::<Customer>(
            "SELECT email, refunds FROM customers WHERE order_id = ?1",
            params![ctx.id],
        );
        let customer = match customer {
            Ok(customer) => customer,
            Err(QueryError::Stopped) => return Named::none(),
            // The server refused the SQL: the run fails, and is recorded.
            Err(QueryError::Failed(why)) => panic!("{why}"),
        };
        let refunds = db.query_all::<Customer>("SELECT email, refunds FROM customers", params![]);
        assert!(customer.is_none_or(|found| !found.email.is_empty() && found.refunds >= 0));
        assert!(refunds.is_ok() && ctx.data.lines.len() < 100);
        Named::action(action::payment_refunded, ctx.id, Refunded { amount: ctx.data.amount })
    }

    #[doc(hidden)]
    pub mod __kissly {
        use super::*;
        use kissly::__kissly_glue::{self as glue, Call, Cells, ReadError, WorkerGlue};
        impl glue::Row for Customer {
            fn read(c: &mut Cells) -> Result<Customer, ReadError> {
                Ok(Customer { email: glue::cell(c, "email")?, refunds: glue::cell(c, "refunds")? })
            }
        }
        static REFUND: WorkerGlue<Refund> = WorkerGlue {
            worker: "refund_payment",
            timeout_ms: 30_000,
            data_read: crate::orders::__kissly::refund_read,
        };
        pub fn refund_payment(call: &mut Call) {
            glue::worker(call, &REFUND, refund)
        }
    }
}

/// The tables, as the build writes them: the request processes' and the
/// worker processes', and the line of every `assert!`.
#[doc(hidden)]
pub mod __kissly {
    use kissly::__kissly_glue::{
        Assertions, Kind, Operation, Route, Table, TableRoute, WorkerEntry, WorkerTable,
    };
    use kissly::Method;
    static ASSERTIONS: &[Assertions] = &[
        Assertions { file: "src/todos.rs", lines: &[50] },
        Assertions { file: "workers/src/pay.rs", lines: &[45, 46] },
    ];
    pub static TABLE: Table = Table {
        operations: &[
            Operation { name: "add_todo", value: 1, kind: Kind::Request, named: false,
                run: crate::todos::__kissly::add_todo },
            Operation { name: "cancel_order", value: 2, kind: Kind::Request, named: false,
                run: crate::orders::__kissly::cancel_order },
            Operation { name: "stock", value: 3, kind: Kind::Live, named: false,
                run: crate::stock::__kissly::stock },
            Operation { name: "sweep", value: 4, kind: Kind::Cron, named: false,
                run: crate::sweep::__kissly::sweep },
            Operation { name: "payment_refunded", value: 6, kind: Kind::Submitted, named: true,
                run: crate::refunds::__kissly::payment_refunded },
        ],
        routes: &[
            TableRoute { action: "add_todo",
                route: Route { method: Method::Post, pattern: "/todos", query: &[] } },
            TableRoute { action: "cancel_order",
                route: Route { method: Method::Post, pattern: "/orders/:id/cancel", query: &[] } },
            TableRoute { action: "stock",
                route: Route { method: Method::Get, pattern: "/stock/:id", query: &[] } },
        ],
        body_max: 4_096,
        assertions: ASSERTIONS,
        dependencies: false,
    };
    pub static WORKERS: WorkerTable = WorkerTable {
        workers: &[WorkerEntry {
            name: "refund_payment",
            run: crate::pay::__kissly::refund_payment,
        }],
        registry: &[
            ("root", 0), ("add_todo", 1), ("cancel_order", 2), ("stock", 3), ("sweep", 4),
            ("refund_payment", 5), ("payment_refunded", 6),
        ],
        assertions: ASSERTIONS,
    };
}
