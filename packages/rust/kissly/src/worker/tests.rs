//! A worker as the build's code hands it over, run through a loop of
//! the test's own; its queries against a server of the test's own.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use super::{Named, Queries, QueryError, Signal, WorkerCtx, WorkerDb, WorkerRun};
use crate::call::Reader;
use crate::data::{Object, Out, ReadError, field, field_write};
use crate::db::refused;
use crate::glue::{Call, RequestPhases, Row, Runner, WorkerGlue, action_name, cell, worker};
use crate::id::Id;
use crate::params;
use crate::protocol_generated::{FailureClass, QueryMode, WORKER_QUERIES_MAX, WORKER_RESULT_MAX};
use crate::rows::{Cells, RowSet};
use crate::value::Value;

struct Big {
    text: String,
}

fn big_write(d: &Big, out: &mut Out) {
    field_write(out, "text", &d.text);
}

#[test]
fn a_worker_names_one_action_its_data_at_most_a_result() {
    let action = action_name("paid", big_write);
    let id = Id::new(9).unwrap();
    assert!(Named::none().action.is_none());
    let named = Named::action(action, id, Big { text: "x".into() });
    let named = named.action.unwrap();
    assert!(named.name == "paid" && named.id == id && named.data == "{\"text\":\"x\"}");
    // {"text":"..."} is 11 bytes and the text.
    let fits = "x".repeat(WORKER_RESULT_MAX - 11);
    assert!(
        Named::action(action, id, Big { text: fits.clone() })
            .action
            .is_some()
    );
    let refusal = refused(|| _ = Named::action(action, id, Big { text: fits + "x" }));
    assert!(refusal.class == FailureClass::Limit && refusal.text.contains("worker_result_max"));
}

/// The server's side of a worker's queries: each answered with `rows`.
struct Server {
    rows: Vec<u8>,
    asked: Vec<(QueryMode, String, usize)>,
    stopped: bool,
}

impl Queries for Server {
    fn query(
        &mut self,
        mode: QueryMode,
        sql: &str,
        parameters: &[Value<'_>],
        read: &mut dyn FnMut(&RowSet<'_>),
    ) -> Result<(), QueryError> {
        if self.stopped {
            return Err(QueryError::Stopped);
        }
        self.asked.push((mode, sql.to_owned(), parameters.len()));
        let mut reader = Reader::new(&self.rows);
        read(&RowSet::read(&mut reader).unwrap());
        Ok(())
    }
}

#[derive(Debug, PartialEq)]
struct Customer {
    name: String,
    refunds: u8,
}

impl Row for Customer {
    fn read(c: &mut Cells<'_, '_>) -> Result<Customer, ReadError> {
        Ok(Customer {
            name: cell(c, "name")?,
            refunds: cell(c, "refunds")?,
        })
    }
}

/// Columns name and refunds; rows ("a", 1) and ("b", 300).
const TWO: &[u8] = &[
    0, 2, 0, 4, b'n', b'a', b'm', b'e', 0, 7, b'r', b'e', b'f', b'u', b'n', b'd', b's', 0, 0, 0, 2,
    3, 0, 1, b'a', 1, 1, 0, 0, 0, 0, 0, 0, 0, 3, 0, 1, b'b', 1, 44, 1, 0, 0, 0, 0, 0, 0,
];

#[test]
fn a_worker_reads_rows_into_its_struct() {
    let mut server = Server {
        rows: TWO[..TWO.len() - 13].to_vec(),
        asked: Vec::new(),
        stopped: false,
    };
    // One row: the count says 2, cut to 1.
    server.rows[20] = 1;
    let one = WorkerDb::new(&mut server)
        .query::<Customer>("SELECT name, refunds FROM customers", crate::params![1]);
    assert!(
        one.unwrap()
            == Some(Customer {
                name: "a".into(),
                refunds: 1
            })
    );
    assert!(
        server.asked
            == [(
                QueryMode::Query,
                "SELECT name, refunds FROM customers".into(),
                1
            )]
    );

    let mut server = Server {
        rows: TWO.to_vec(),
        asked: Vec::new(),
        stopped: false,
    };
    let mut db = WorkerDb::new(&mut server);
    // 300 is not a u8: the run fails at the query, saying where.
    let refusal = refused(|| _ = db.query_all::<Customer>("SELECT 1", crate::params![]));
    assert!(refusal.class == FailureClass::Threw);
    assert!(
        refusal
            .text
            .contains("row 1, column \"refunds\": 300 is out of u8's range"),
        "{refusal}"
    );
    let refusal = refused(|| _ = db.query::<Customer>("SELECT 1", crate::params![]));
    assert!(refusal.class == FailureClass::Threw);
    assert!(
        refusal.text.contains("a query of one row gave 2"),
        "{refusal}"
    );
    // At the developer's line: the panic's location is the call's.
    let line = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let hook = std::panic::take_hook();
        let at = Arc::new(std::sync::Mutex::new(0));
        let seen = Arc::clone(&at);
        std::panic::set_hook(Box::new(move |info| {
            *seen.lock().unwrap() = info.location().unwrap().line();
        }));
        let call = line!() + 1;
        let read = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            _ = db.query::<Customer>("SELECT 1", crate::params![]);
        }));
        std::panic::set_hook(hook);
        assert!(read.is_err());
        let line = *at.lock().unwrap();
        (call, line)
    }))
    .unwrap();
    assert!(line.0 + 1 == line.1, "{line:?}");

    let mut stopped = Server {
        rows: TWO.to_vec(),
        asked: Vec::new(),
        stopped: true,
    };
    let mut db = WorkerDb::new(&mut stopped);
    let stop = db.query::<Customer>("SELECT 1", crate::params![]);
    assert!(stop.unwrap_err() == QueryError::Stopped);
}

#[test]
fn a_worker_makes_at_most_its_queries() {
    let mut server = Server {
        rows: vec![0, 0, 0, 0, 0, 0],
        asked: Vec::new(),
        stopped: false,
    };
    let mut db = WorkerDb::new(&mut server);
    for _ in 0..WORKER_QUERIES_MAX {
        assert!(
            db.query_all::<Customer>("SELECT 1", crate::params![])
                .unwrap()
                .is_empty()
        );
    }
    let refusal = refused(|| _ = db.query_all::<Customer>("SELECT 1", crate::params![]));
    assert!(refusal.class == FailureClass::Limit && refusal.text.contains("worker_queries_max"));
}

struct Refund {
    amount: i64,
}
struct Payer {
    name: String,
}

fn refund_read(o: &mut Object<'_>) -> Result<Refund, ReadError> {
    Ok(Refund {
        amount: field(o, "amount")?,
    })
}
fn refunded_write(d: &Refund, out: &mut Out) {
    field_write(out, "amount", &d.amount);
}
impl Row for Payer {
    fn read(c: &mut Cells<'_, '_>) -> Result<Payer, ReadError> {
        Ok(Payer {
            name: cell(c, "name")?,
        })
    }
}

fn refund(ctx: &WorkerCtx<Refund>, db: &mut WorkerDb<'_>) -> Named {
    if ctx.signal.stopped() {
        return Named::none();
    }
    let customer = db.query::<Payer>("SELECT name FROM customers", params![]);
    let paid = action_name("payment_refunded", refunded_write);
    match customer {
        Ok(Some(payer)) if payer.name == "a" && ctx.timeout_ms == 30_000 => Named::action(
            paid,
            ctx.id,
            Refund {
                amount: -ctx.data.amount,
            },
        ),
        _ => Named::none(),
    }
}

static REFUND: WorkerGlue<Refund> = WorkerGlue {
    worker: "refund_payment",
    timeout_ms: 30_000,
    data_read: refund_read,
};

fn refund_payment(call: &mut Call<'_>) {
    worker(call, &REFUND, refund);
}

struct Workers<'f> {
    with: &'f mut dyn FnMut(&dyn WorkerRun),
}

impl Runner for Workers<'_> {
    fn request(&mut self, _: &dyn RequestPhases) {
        panic!("a worker's function hands over a worker");
    }

    fn worker(&mut self, run: &dyn WorkerRun) {
        (self.with)(run);
    }
}

struct Customers;

impl Queries for Customers {
    fn query(
        &mut self,
        mode: QueryMode,
        sql: &str,
        _: &[Value<'_>],
        read: &mut dyn FnMut(&RowSet<'_>),
    ) -> Result<(), QueryError> {
        assert!(mode == QueryMode::Query && sql == "SELECT name FROM customers");
        let bytes = [
            0, 1, 0, 4, b'n', b'a', b'm', b'e', 0, 0, 0, 1, 3, 0, 1, b'a',
        ];
        read(&RowSet::read(&mut Reader::new(&bytes)).unwrap());
        Ok(())
    }
}

#[test]
fn a_worker_through_its_run() {
    let mut ran = false;
    let mut with = |run: &dyn WorkerRun| {
        assert!(run.worker() == "refund_payment");
        let stopped = Arc::new(AtomicBool::new(false));
        let signal = {
            let stopped = Arc::clone(&stopped);
            Signal::new(Box::new(move || stopped.load(Ordering::Relaxed)))
        };
        let id = Id::new(5);
        let named = run
            .run(id, "{\"amount\":3}", signal, &mut Customers)
            .unwrap();
        let named = named.action.unwrap();
        assert!(named.name == "payment_refunded" && Some(named.id) == id);
        assert!(named.data == "{\"amount\":-3}");
        stopped.store(true, Ordering::Relaxed);
        let signal = Signal::new(Box::new(move || stopped.load(Ordering::Relaxed)));
        let stop = run
            .run(id, "{\"amount\":3}", signal, &mut Customers)
            .unwrap();
        assert!(stop.action.is_none());
        let none = Signal::new(Box::new(|| false));
        let refusal = run
            .run(None, "{\"amount\":3}", none, &mut Customers)
            .unwrap_err();
        assert!(refusal.class == FailureClass::CallUnreadable);
        let none = Signal::new(Box::new(|| false));
        let refusal = run
            .run(id, "{\"amount\":1.5}", none, &mut Customers)
            .unwrap_err();
        assert!(refusal.class == FailureClass::Threw && refusal.text.contains("amount: 1.5"));
        ran = true;
    };
    let mut runner = Workers { with: &mut with };
    refund_payment(&mut Call::new(&mut runner));
    assert!(ran);
}
