//! The three `db` types, each with only what its phase may do (4.5):
//!
//! - `PrefetchDb` records the queries a prefetch makes. Nothing is read:
//!   no row is in the process until the capture has ended, so `query`
//!   returns `None` and `query_all` an empty `Vec`, and the struct the
//!   prefetch returns is filled with the rows when `handle` runs. It has
//!   no `execute` and no `dispatch`.
//! - `WriteDb` records a handle's writes and dispatches. It has no
//!   `query`: a handle reads only the rows its prefetch named.
//! - `WorkerDb` (`kissly::worker`) reads, for a worker alone: each query
//!   goes to the server and back. It has no `execute`.
//!
//! None has a constructor a project can call. SQL is a `&'static str`,
//! which keeps out a `String` made at run time but not one leaked to
//! `'static` (`format!(..).leak()` compiles): what holds SQL to the
//! literal the build read is the build's rule (4.6: the SQL of a call is
//! a string literal at the call), and R8a's `disallowed-methods` list,
//! which has `Box::leak` and must have `String::leak` and `Vec::leak`
//! beside it. The capture's check compares the SQL with the plan's as
//! well, at each call. Each limit of the wire is refused at the call
//! that passes it, as a panic at the developer's line whose payload is
//! the refusal (`Refused`), class `limit` (or `threw` for a value SQL
//! cannot be given).

use std::panic::Location;

use crate::answer::{Declarations, Declared, Dispatch, Dispatches, Rows, Write, Writes};
use crate::data::data_json;
use crate::failure::Refusal;
use crate::glue::Key;
use crate::id::Id;
use crate::outcome::Worker;
use crate::protocol_generated::{QUERIES_MAX, QueryMode};
use crate::value::Value;

/// A refusal at a call of the SDK's: the payload of its panic, which the
/// failure boundary takes as the CALL's failure.
///
/// The boundary (`boundary.rs`) downcasts a panic's payload to this
/// type alone, never to the public `Refusal`: this one only the SDK can
/// make, so a phase cannot `panic_any(Refusal::limit(..))` to fail with
/// a class of its choosing.
#[derive(Debug)]
pub(crate) struct Refused(pub Refusal);

/// Fails the phase at the caller's line with `refusal`.
#[track_caller]
pub(crate) fn refuse(refusal: Refusal) -> ! {
    std::panic::panic_any(Refused(refusal))
}

/// A prefetch's `db`: it records the queries made, and reads nothing.
/// Each is checked at its call against the build's plan for its
/// position (the capture's check, 4.5): the mode, the SQL byte for byte,
/// the number of parameters and the line of the call. A difference
/// fails the phase at that line, as `threw`; a limit of the
/// declarations (`Declarations::push`) as `limit`.
#[derive(Debug)]
pub struct PrefetchDb {
    keys: &'static [Key],
    declarations: Declarations<'static>,
}

impl PrefetchDb {
    pub(crate) fn new(keys: &'static [Key]) -> PrefetchDb {
        PrefetchDb {
            keys,
            declarations: Declarations::new(),
        }
    }

    #[cfg(test)]
    pub(crate) fn declarations(&self) -> &Declarations<'static> {
        &self.declarations
    }

    /// The queries made, once the prefetch has returned: every query of
    /// the plan, or the phase fails.
    pub(crate) fn finish(self) -> Result<Declarations<'static>, Refusal> {
        let made = self.declarations.queries().len();
        assert!(made <= self.keys.len());
        if made < self.keys.len() {
            let key = &self.keys[made];
            return Err(Refusal::threw(format!(
                "the prefetch made {made} of the {} queries the build read; the next is {} on \
                 line {}: every query is a field of the struct it returns, as name: db.query(..)",
                self.keys.len(),
                key.name,
                key.line
            )));
        }
        Ok(self.declarations)
    }

    #[track_caller]
    fn record(&mut self, mode: QueryMode, sql: &'static str, parameters: &[Value<'_>]) {
        let at = self.declarations.queries().len();
        if at == QUERIES_MAX {
            refuse(Refusal::limit(format!(
                "a prefetch makes at most {QUERIES_MAX} queries (queries_max); this would be {}",
                QUERIES_MAX + 1
            )));
        }
        let line = Location::caller().line();
        if let Some(why) = plan_differs(self.keys, at, mode, sql, parameters.len(), line) {
            refuse(Refusal::threw(why));
        }
        let declared = Declared {
            key: self.keys[at].name,
            mode,
            sql,
            parameters: parameters.iter().cloned().map(Value::into_owned).collect(),
        };
        if let Err(refusal) = self.declarations.push(declared) {
            refuse(refusal);
        }
    }

    /// A query for one row, or none: a field of the struct the prefetch
    /// returns, as `name: db.query(sql, params![..])`. It returns `None`
    /// here; `handle` and `render` find the row in the same field.
    ///
    /// ```
    /// # use kissly::prelude::*;
    /// # pub struct AddTodo { title: String }
    /// # pub struct TodoId { id: Id }
    /// pub struct Prefetched {
    ///     same: Option<TodoId>,
    /// }
    ///
    /// pub fn prefetch(ctx: &PrefetchCtx<AddTodo>, db: &mut PrefetchDb) -> Prefetched {
    ///     Prefetched {
    ///         same: db.query("SELECT id FROM todos WHERE title = ?1", params![ctx.data.title]),
    ///     }
    /// }
    /// ```
    #[must_use = "a query is a field of the struct the prefetch returns"]
    #[track_caller]
    pub fn query<R>(&mut self, sql: &'static str, parameters: &[Value<'_>]) -> Option<R> {
        self.record(QueryMode::Query, sql, parameters);
        None
    }

    /// A query for every row it finds: a field of the struct the prefetch
    /// returns. It returns an empty `Vec` here.
    ///
    /// ```
    /// # use kissly::prelude::*;
    /// # pub struct Line { sku: String }
    /// pub struct Prefetched {
    ///     lines: Vec<Line>,
    /// }
    ///
    /// pub fn prefetch(ctx: &PrefetchCtx<NoData>, db: &mut PrefetchDb) -> Prefetched {
    ///     Prefetched {
    ///         lines: db.query_all(
    ///             "SELECT sku FROM lines WHERE order_id = ?1 LIMIT 8",
    ///             params![ctx.id],
    ///         ),
    ///     }
    /// }
    /// ```
    #[must_use = "a query is a field of the struct the prefetch returns"]
    #[track_caller]
    pub fn query_all<R>(&mut self, sql: &'static str, parameters: &[Value<'_>]) -> Vec<R> {
        self.record(QueryMode::QueryAll, sql, parameters);
        Vec::new()
    }
}

/// Why the query at position `at` is not the one the build read there,
/// or none when it is.
fn plan_differs(
    keys: &[Key],
    at: usize,
    mode: QueryMode,
    sql: &str,
    parameters: usize,
    line: u32,
) -> Option<String> {
    let call = match mode {
        QueryMode::Query => "db.query",
        QueryMode::QueryAll => "db.query_all",
    };
    let Some(key) = keys.get(at) else {
        return Some(format!(
            "query {} ({call}), and the build read {} queries in this prefetch: every query is \
             a field of the struct it returns, as name: db.query(..)",
            at + 1,
            keys.len()
        ));
    };
    let why = if key.line != line {
        format!("on line {line}, and the build read it on line {}", key.line)
    } else if key.mode != mode {
        format!("a {call}, and the build read the other mode")
    } else if key.sql != sql {
        "its SQL is not the SQL the build read".to_owned()
    } else if usize::from(key.parameters) != parameters {
        format!(
            "{parameters} parameters, and the build read {}",
            key.parameters
        )
    } else {
        return None;
    };
    Some(format!(
        "query {} ({}) is not the one the build read: {why}. Build the project again",
        at + 1,
        key.name
    ))
}

/// A handle's `db`: it records writes, saved together when the handle
/// returns and its status is `ok` (or kept), and dispatches, each a
/// worker to run once they are saved.
#[derive(Debug)]
pub struct WriteDb {
    writes: Writes<'static>,
    dispatches: Dispatches<'static>,
}

impl WriteDb {
    /// `submitted`: the handle of an action a worker named, which
    /// dispatches at most one worker.
    pub(crate) fn new(submitted: bool) -> WriteDb {
        WriteDb {
            writes: Writes::new(),
            dispatches: Dispatches::new(submitted),
        }
    }

    pub(crate) fn into_parts(self) -> (Writes<'static>, Dispatches<'static>) {
        (self.writes, self.dispatches)
    }

    /// Whether the handle wrote or dispatched anything.
    pub(crate) fn wrote(&self) -> bool {
        !self.writes.list().is_empty() || !self.dispatches.list().is_empty()
    }

    /// A write: `INSERT`, `UPDATE` or `DELETE`. One that can change
    /// another number of rows than one says how many it expects
    /// (`Execute`); an `INSERT` of one row with no conflict clause needs
    /// none.
    ///
    /// ```
    /// # use kissly::prelude::*;
    /// # pub struct Order { id: Id }
    /// # pub struct Prefetched { order: Order }
    /// # pub enum Status { Ok }
    /// pub fn handle(ctx: &HandleCtx<NoData, Prefetched>, db: &mut WriteDb) -> Status {
    ///     let order = &ctx.prefetched.order;
    ///     db.execute("INSERT INTO events (order_id) VALUES (?1)", params![order.id]);
    ///     db.execute("UPDATE orders SET cancelled = 1 WHERE id = ?1", params![order.id])
    ///         .expect_rows(1);
    ///     db.execute("DELETE FROM holds WHERE order_id = ?1", params![order.id])
    ///         .expect_any_rows();
    ///     Status::Ok
    /// }
    /// ```
    #[track_caller]
    pub fn execute(&mut self, sql: &'static str, parameters: &[Value<'_>]) -> Execute<'_> {
        let parameters = parameters.iter().cloned().map(Value::into_owned).collect();
        match self.writes.push(sql, parameters) {
            Ok(write) => Execute { write },
            Err(refusal) => refuse(refusal),
        }
    }

    /// Asks for `worker` to run once this handle's writes are saved, with
    /// `id` and `data`. `worker` is the build's `worker::<name>`, whose
    /// type is the worker's data type: other data does not build, and
    /// neither does a name that is no worker.
    ///
    /// ```
    /// # use kissly::prelude::*;
    /// # pub struct Refund { amount: i64 }
    /// # pub struct Order { id: Id, total: i64 }
    /// # pub struct Prefetched { order: Order }
    /// # pub enum Status { Ok }
    /// # #[allow(non_upper_case_globals)]
    /// # mod worker {
    /// #     fn write(_: &super::Refund, _: &mut kissly::__kissly_glue::Out) {}
    /// #     pub const refund_payment: kissly::Worker<super::Refund> =
    /// #         kissly::__kissly_glue::worker_name("refund_payment", write);
    /// # }
    /// # fn main() {}
    /// pub fn handle(ctx: &HandleCtx<NoData, Prefetched>, db: &mut WriteDb) -> Status {
    ///     let order = &ctx.prefetched.order;
    ///     db.dispatch(worker::refund_payment, order.id, &Refund { amount: order.total });
    ///     Status::Ok
    /// }
    /// ```
    #[track_caller]
    pub fn dispatch<D>(&mut self, worker: Worker<D>, id: Id, data: &D) {
        let data = match data_json(data, worker.write) {
            Ok(data) => data,
            Err(refusal) => refuse(refusal),
        };
        let dispatch = Dispatch {
            worker: worker.name,
            id,
            data,
        };
        if let Err(refusal) = self.dispatches.push(dispatch) {
            refuse(refusal);
        }
    }
}

/// A write just recorded: say how many rows it changes. The server
/// counts them as SQLite does (not the rows a trigger or a foreign key's
/// action changes), and a different number fails the action, with
/// nothing of it saved.
#[derive(Debug)]
pub struct Execute<'w> {
    write: &'w mut Write<'static>,
}

impl Execute<'_> {
    /// Exactly `rows` rows changed: `.expect_rows(1)` for an `UPDATE` of
    /// one row by its id.
    pub fn expect_rows(self, rows: u32) {
        assert!(self.write.rows == Rows::Unstated);
        self.write.rows = Rows::Exactly(rows);
    }

    /// Any number of rows, none included.
    pub fn expect_any_rows(self) {
        assert!(self.write.rows == Rows::Unstated);
        self.write.rows = Rows::Any;
    }
}

/// The refusal `call` panicked with: a test's view of a limit refused
/// at the call, through the failure boundary.
#[cfg(test)]
pub(crate) fn refused(call: impl FnOnce()) -> Refusal {
    crate::boundary::refused_at(call).0
}

#[cfg(test)]
mod tests;
