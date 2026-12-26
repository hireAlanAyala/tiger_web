//! A worker, for the workers crate (4.3, 4.8): what its function is
//! given (`WorkerCtx`, `WorkerDb`) and what it returns (`Named`, naming
//! an `Action<D>` the build made). The glue the build writes for it
//! (`WorkerGlue`, `worker`, `action_name`) is `__kissly_glue`'s, which a
//! project's own source does not name. A worker runs outside any
//! action, in a process of its own: it may block and reach the network,
//! and is given no `now` and no `random` of an action's. Its queries
//! really read, each one a trip to the server.

use crate::data::{Out, ReadError, data_json, data_read};
use crate::db::refuse;
use crate::failure::Refusal;
use crate::glue::{Row, WorkerGlue};
use crate::id::Id;
use crate::protocol_generated::{QueryMode, WORKER_QUERIES_MAX, WORKER_RESULT_MAX};
use crate::rows::RowSet;
use crate::value::{Value, statement_check};

/// Whether the server has stopped a worker's run: past its timeout, or
/// at a shutdown. A worker that waits on something long checks it, or
/// returns before `timeout_ms`; one that goes on past the grace is
/// killed.
pub struct Signal {
    // Send and Sync, so that a worker may hand it to a thread of its
    // own; the loop's is a read of the slot's cancel word (4.10).
    stopped: Box<dyn Fn() -> bool + Send + Sync>,
}

impl Signal {
    pub(crate) fn new(stopped: Box<dyn Fn() -> bool + Send + Sync>) -> Signal {
        Signal { stopped }
    }

    pub fn stopped(&self) -> bool {
        (self.stopped)()
    }
}

/// What a worker is given beside its `db`: the id and data of the
/// dispatch that asked for it. A worker runs outside any action: no
/// `now`, no `random`, no visitor.
#[non_exhaustive]
pub struct WorkerCtx<D> {
    pub id: Id,
    pub data: D,
    pub signal: Signal,
    /// The run's timeout (`// timeout`), for a client's own timeouts.
    pub timeout_ms: u32,
}

impl<D> WorkerCtx<D> {
    pub(crate) fn new(id: Id, data: D, signal: Signal, timeout_ms: u32) -> WorkerCtx<D> {
        WorkerCtx {
            id,
            data,
            signal,
            timeout_ms,
        }
    }
}

/// Why a worker's query gave no rows. Rows that are not the row's
/// struct (a column missing or of another type, a second row for
/// `query`) are no `QueryError`: the build's struct and the SQL differ,
/// which is the worker's mistake, and the run fails at the query's line
/// (`threw`), as a phase's does.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum QueryError {
    /// The run was stopped (`ctx.signal`); every query after is refused.
    Stopped,
    /// The server refused the query (SQL the database refused, a
    /// write): why.
    Failed(String),
}

/// Why a query of the loop's gave no rows: a `QueryError` the worker
/// reads, or a refusal that fails the run at the query's line (a QUERY
/// over a frame, an answer that is not the query's).
#[derive(Debug)]
pub(crate) enum Unanswered {
    Error(QueryError),
    Refused(Refusal),
}

/// What a worker's queries go through: the loop that holds its slot.
pub(crate) trait Queries {
    /// Runs one query, and gives its rows to `read`.
    fn query(
        &mut self,
        mode: QueryMode,
        sql: &str,
        parameters: &[Value<'_>],
        read: &mut dyn FnMut(&RowSet<'_>),
    ) -> Result<(), Unanswered>;
}

/// A worker's `db`: it reads, and writes nothing. Each query is its own
/// read; two are not one snapshot. At most `WORKER_QUERIES_MAX` a run.
pub struct WorkerDb<'q> {
    queries: &'q mut dyn Queries,
    made: usize,
}

impl<'q> WorkerDb<'q> {
    pub(crate) fn new(queries: &'q mut dyn Queries) -> WorkerDb<'q> {
        WorkerDb { queries, made: 0 }
    }

    /// The one row the query finds, or none, read into `R`, which the
    /// call names (the build writes `R`'s reader). A second row fails
    /// the run at this line: `query_all` is for more.
    ///
    /// ```
    /// # use kissly::prelude::*;
    /// # use kissly::__kissly_glue::{self as glue, Cells, ReadError};
    /// # pub struct Refund { order: Id }
    /// # struct Customer { email: String }
    /// # impl glue::Row for Customer {
    /// #     fn read(c: &mut Cells) -> Result<Self, ReadError> {
    /// #         Ok(Customer { email: glue::cell(c, "email")? })
    /// #     }
    /// # }
    /// pub fn refund(ctx: &WorkerCtx<Refund>, db: &mut WorkerDb) -> Named {
    ///     let customer = db.query::<Customer>(
    ///         "SELECT email FROM customers WHERE order_id = ?1",
    ///         params![ctx.data.order],
    ///     );
    ///     match customer {
    ///         Ok(Some(customer)) => assert!(!customer.email.is_empty()),
    ///         Ok(None) | Err(QueryError::Stopped) => return Named::none(),
    ///         Err(QueryError::Failed(why)) => panic!("{why}"),
    ///     }
    ///     Named::none()
    /// }
    /// ```
    #[track_caller]
    pub fn query<R: Row>(
        &mut self,
        sql: &'static str,
        parameters: &[Value<'_>],
    ) -> Result<Option<R>, QueryError> {
        let mut found = None;
        self.run::<R>(QueryMode::Query, sql, parameters, &mut |rows| {
            let Some(mut cells) = rows.one().map_err(cell_error)? else {
                return Ok(());
            };
            found = Some(R::read(&mut cells)?);
            cells.finish().map_err(cell_error)
        })?;
        Ok(found)
    }

    /// Every row the query finds, each read into `R`, which the call
    /// names: `db.query_all::<Customer>(sql, params![..])`.
    #[track_caller]
    pub fn query_all<R: Row>(
        &mut self,
        sql: &'static str,
        parameters: &[Value<'_>],
    ) -> Result<Vec<R>, QueryError> {
        let mut found = Vec::new();
        self.run::<R>(QueryMode::QueryAll, sql, parameters, &mut |rows| {
            for index in 0..rows.len() {
                let mut cells = rows.cells(index);
                let row = R::read(&mut cells)
                    .and_then(|row| cells.finish().map_err(cell_error).map(|()| row));
                found.push(row.map_err(|error| ReadError {
                    at: format!("row {index}, {}", error.at),
                    why: error.why,
                })?);
            }
            Ok(())
        })?;
        Ok(found)
    }

    /// Runs a query whose rows are `R`s, its row set given to `each`.
    /// Rows that do not fit `R` fail the run at the caller's line.
    #[track_caller]
    fn run<R: Row>(
        &mut self,
        mode: QueryMode,
        sql: &'static str,
        parameters: &[Value<'_>],
        each: &mut dyn FnMut(&RowSet<'_>) -> Result<(), ReadError>,
    ) -> Result<(), QueryError> {
        if self.made == WORKER_QUERIES_MAX {
            refuse(Refusal::limit(format!(
                "a worker makes at most {WORKER_QUERIES_MAX} queries a run (worker_queries_max)"
            )));
        }
        if let Err(refusal) = statement_check(sql, parameters) {
            refuse(refusal);
        }
        self.made += 1;
        let mut unread = None;
        let mut read = |rows: &RowSet<'_>| {
            assert!(unread.is_none(), "one row set a query");
            unread = each(rows).err();
        };
        match self.queries.query(mode, sql, parameters, &mut read) {
            Ok(()) => {}
            Err(Unanswered::Error(error)) => return Err(error),
            Err(Unanswered::Refused(refusal)) => refuse(refusal),
        }
        if let Some(error) = unread {
            refuse(Refusal::threw(format!(
                "a worker's query: the rows are not {}'s: {error}",
                std::any::type_name::<R>()
            )));
        }
        Ok(())
    }
}

fn cell_error(error: crate::rows::CellError) -> ReadError {
    if error.column.is_empty() {
        return ReadError::new("", error.why);
    }
    ReadError::new(format!("column {:?}", error.column), error.why)
}

/// An action a worker may name, the same way:
/// `Named::action(action::payment_refunded, id, data)`.
pub struct Action<D: 'static> {
    pub(crate) name: &'static str,
    pub(crate) write: fn(&D, &mut Out),
}

impl<D> Clone for Action<D> {
    fn clone(&self) -> Action<D> {
        *self
    }
}

impl<D> Copy for Action<D> {}

/// What a worker's run did: the one action it names, which the server
/// then runs, or none. It is the run's return value, so a second name,
/// or a failure after one, cannot be written.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Named {
    pub(crate) action: Option<NamedAction>,
}

/// The action a run named, its data written.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct NamedAction {
    pub name: &'static str,
    pub id: Id,
    pub data: String,
}

impl Named {
    /// The run did what it was for, and nothing runs after it.
    pub fn none() -> Named {
        Named { action: None }
    }

    /// The server runs `action` (its prefetch and its handle) with `id`
    /// and `data`: at most `WORKER_RESULT_MAX` bytes of JSON. `action` is
    /// the build's `action::<name>`, whose type is the action's data
    /// type, so other data does not build.
    ///
    /// ```
    /// # use kissly::prelude::*;
    /// # pub struct Refund { amount: i64 }
    /// # pub struct Refunded { amount: i64 }
    /// # #[allow(non_upper_case_globals)]
    /// # mod action {
    /// #     fn write(_: &super::Refunded, _: &mut kissly::__kissly_glue::Out) {}
    /// #     pub const payment_refunded: kissly::Action<super::Refunded> =
    /// #         kissly::__kissly_glue::action_name("payment_refunded", write);
    /// # }
    /// # fn main() {}
    /// pub fn refund(ctx: &WorkerCtx<Refund>, _: &mut WorkerDb) -> Named {
    ///     let refunded = Refunded { amount: ctx.data.amount };
    ///     Named::action(action::payment_refunded, ctx.id, refunded)
    /// }
    /// ```
    #[track_caller]
    pub fn action<D>(action: Action<D>, id: Id, data: D) -> Named {
        let data = match data_json(&data, action.write) {
            Ok(data) => data,
            Err(refusal) => refuse(refusal),
        };
        if data.len() > WORKER_RESULT_MAX {
            refuse(Refusal::limit(format!(
                "{}'s data is {} bytes of JSON; the most is {WORKER_RESULT_MAX} \
                 (worker_result_max)",
                action.name,
                data.len()
            )));
        }
        Named {
            action: Some(NamedAction {
                name: action.name,
                id,
                data,
            }),
        }
    }
}

/// A worker's function, its types put away.
pub(crate) trait WorkerRun {
    fn worker(&self) -> &'static str;
    fn run(
        &self,
        id: Option<Id>,
        data: &str,
        signal: Signal,
        queries: &mut dyn Queries,
    ) -> Result<Named, Refusal>;
}

pub(crate) struct TypedWorker<'g, D> {
    pub glue: &'g WorkerGlue<D>,
    pub run: fn(&WorkerCtx<D>, &mut WorkerDb<'_>) -> Named,
}

impl<D> WorkerRun for TypedWorker<'_, D> {
    fn worker(&self) -> &'static str {
        self.glue.worker
    }

    fn run(
        &self,
        id: Option<Id>,
        data: &str,
        signal: Signal,
        queries: &mut dyn Queries,
    ) -> Result<Named, Refusal> {
        let Some(id) = id else {
            return Err(Refusal::unreadable(format!(
                "{}: a worker's CALL with no id; a dispatch always has one",
                self.glue.worker
            )));
        };
        let data = data_read(data, self.glue.data_read)?;
        let ctx = WorkerCtx::new(id, data, signal, self.glue.timeout_ms);
        let mut db = WorkerDb::new(queries);
        Ok((self.run)(&ctx, &mut db))
    }
}

#[cfg(test)]
mod tests;
