//! The SDK's half of the glue (`kissly::__kissly_glue`): what the code
//! the build writes into a project's crate (4.7) calls, and a project's
//! own source may not name (no identifier there begins with
//! `__kissly`).
//!
//! The build writes, for each action, the readers and writers of its
//! types out of the functions here (`data`'s for JSON; for rows, a
//! `Row` for each row's struct out of `cell`, and the prefetch's struct
//! out of `one` and `many`), its plan of queries (`Key`), its statuses,
//! the lines of its assertions, and one function for the table that
//! hands its four phases to `request` (or `live`, `submitted`; a
//! worker's to `worker`).
//! Those take the phases at their own types, so rustc holds one `D`, one
//! `P` and one `S` across the phases and the glue: a phase of another
//! action's types, a render that takes a `db`, an `async` handle, a
//! wrong arity, a handle that returns another type (`HandleReturn`), a
//! sign-in from a cron (`SubmittedReturn`), a live handle with a `db`,
//! do not build. Each then hands the SDK's loop the
//! phases with their types put away (`RequestPhases`, `WorkerRun`):
//! what the loop runs is compiled once, not once per action.

use crate::answer::{Handle, Session};
use crate::context::{
    Given, HandleCtx, LiveHandleCtx, LivePrefetchCtx, LiveRenderCtx, PrefetchCtx, RenderCtx,
};
use crate::data::{Object, Out, ReadError, data_json, data_read};
use crate::db::{PrefetchDb, WriteDb};
use crate::failure::Refusal;
use crate::html::Html;
use crate::id::Id;
use crate::items::Page;
use crate::outcome::{HandleReturn, Outcome, RouteReturn, SubmittedReturn, Worker};
use crate::protocol_generated::QueryMode;
use crate::route::Request;
use crate::rows::{CellType, Cells, RowSet};
use crate::worker::{Action, Named, TypedWorker, WorkerCtx, WorkerDb, WorkerRun};

pub use crate::context::NoData;

/// One query of a prefetch's plan, as the build read it: the field's
/// name, the mode, the SQL, its parameter count and the line of the call
/// in the developer's file. The capture compares what the prefetch made
/// with it, position by position.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Key {
    pub name: &'static str,
    pub mode: QueryMode,
    pub sql: &'static str,
    pub parameters: u8,
    pub line: u32,
}

/// Everything the SDK knows of one action's types, written by the build.
pub struct Glue<D, P, S: 'static> {
    /// The action's name (`add_todo`).
    pub action: &'static str,
    pub data_read: fn(&mut Object<'_>) -> Result<D, ReadError>,
    pub data_write: fn(&D, &mut Out),
    /// The prefetch's queries, in the order of its struct's fields.
    pub keys: &'static [Key],
    pub rows: fn(&mut Sets<'_, '_>) -> Result<P, ReadError>,
    /// A status's name on the wire.
    pub status: fn(&S) -> &'static str,
    pub statuses: &'static [&'static str],
    /// The line of each `assert!` in the action's file, ascending.
    pub assertions: &'static [u32],
}

/// A worker's name for the build's `worker` module.
pub const fn worker_name<D>(name: &'static str, write: fn(&D, &mut Out)) -> Worker<D> {
    Worker { name, write }
}

/// An action's name for the build's `action` module, which a worker
/// names (`Named::action(action::payment_refunded, ..)`).
pub const fn action_name<D>(name: &'static str, write: fn(&D, &mut Out)) -> Action<D> {
    Action { name, write }
}

/// `NoData`'s reader: `{}`, and no member.
pub fn no_data_read(_: &mut Object<'_>) -> Result<NoData, ReadError> {
    Ok(NoData)
}

pub fn no_data_write(_: &NoData, _: &mut Out) {}

/// The column `name` of a row, as a field of the row's struct.
pub fn cell<T: CellType>(cells: &mut Cells<'_, '_>, name: &str) -> Result<T, ReadError> {
    cells.cell(name).map_err(|error| {
        assert!(error.column == name);
        ReadError::new(format!("column {name:?}"), error.why)
    })
}

/// A row's struct, read from a row by column name: the build implements
/// it, in the generated module beside the struct, for each struct a
/// prefetch's field (`Option<R>`, `Vec<R>`) or a worker's
/// `db.query::<R>` names. A project's own source implements nothing.
#[diagnostic::on_unimplemented(
    message = "`{Self}` is not a row the build read",
    note = "a worker names its row's struct at the call: db.query::<Customer>(..) or \
            db.query_all::<Customer>(..); the build writes the reader of each struct named so"
)]
pub trait Row: Sized {
    /// The row: each of the struct's fields from its column
    /// (`cell(cells, "name")`), every column read once.
    fn read(cells: &mut Cells<'_, '_>) -> Result<Self, ReadError>;
}

/// The row sets of a handle_render CALL, one for each query of the plan,
/// each taken once by the reader of the prefetch's struct.
#[derive(Debug)]
pub struct Sets<'s, 'a> {
    sets: &'s [RowSet<'a>],
    keys: &'static [Key],
    taken: u32,
}

impl<'s, 'a> Sets<'s, 'a> {
    fn take(&mut self, at: usize, mode: QueryMode) -> (&'s RowSet<'a>, &'static str) {
        assert!(at < self.sets.len() && self.sets.len() == self.keys.len());
        assert!(
            self.keys[at].mode == mode,
            "the build reads a query by its mode"
        );
        assert!(self.taken & (1 << at) == 0, "the build reads a query once");
        self.taken |= 1 << at;
        (&self.sets[at], self.keys[at].name)
    }
}

const _: () = assert!(crate::protocol_generated::QUERIES_MAX <= u32::BITS as usize);

/// The `db.query` at position `at`: none, or its one row.
pub fn one<R: Row>(sets: &mut Sets<'_, '_>, at: usize) -> Result<Option<R>, ReadError> {
    let (set, key) = sets.take(at, QueryMode::Query);
    let inside = |error: ReadError| ReadError::new(format!("{key}, {}", error.at), error.why);
    let found = set.one().map_err(|error| ReadError::new(key, error.why))?;
    let Some(mut cells) = found else {
        return Ok(None);
    };
    let read = R::read(&mut cells).map_err(inside)?;
    cells
        .finish()
        .map_err(|error| inside(column_error(error)))?;
    Ok(Some(read))
}

/// The `db.query_all` at position `at`: every row.
pub fn many<R: Row>(sets: &mut Sets<'_, '_>, at: usize) -> Result<Vec<R>, ReadError> {
    let (set, key) = sets.take(at, QueryMode::QueryAll);
    let mut rows = Vec::with_capacity(set.len());
    for index in 0..set.len() {
        let inside = |error: ReadError| {
            ReadError::new(format!("{key}, row {index}, {}", error.at), error.why)
        };
        let mut cells = set.cells(index);
        rows.push(R::read(&mut cells).map_err(inside)?);
        cells
            .finish()
            .map_err(|error| inside(column_error(error)))?;
    }
    Ok(rows)
}

fn column_error(error: crate::rows::CellError) -> ReadError {
    ReadError::new(format!("column {:?}", error.column), error.why)
}

/// The rows of a handle_render CALL read into the prefetch's struct.
fn rows_read<P>(
    keys: &'static [Key],
    sets: &[RowSet<'_>],
    rows: fn(&mut Sets<'_, '_>) -> Result<P, ReadError>,
) -> Result<P, Refusal> {
    if sets.len() != keys.len() {
        return Err(Refusal::unreadable(format!(
            "{} row sets for a prefetch of {} queries",
            sets.len(),
            keys.len()
        )));
    }
    let mut sets = Sets {
        sets,
        keys,
        taken: 0,
    };
    let read =
        rows(&mut sets).map_err(|error| Refusal::threw(format!("the prefetched rows, {error}")))?;
    assert!(
        sets.taken.count_ones() as usize == keys.len(),
        "the build reads every query"
    );
    Ok(read)
}

mod sealed {
    pub trait Sealed {}
}

/// What a render returns: its markup, or a page of items.
#[diagnostic::on_unimplemented(
    message = "a render returns Html or a Page, not `{Self}`",
    note = "markup is html![..], or Html::trusted(..) for a String that is markup"
)]
pub trait Rendered: sealed::Sealed {
    fn page(self) -> Result<Page, Refusal>;
}

impl sealed::Sealed for Html {}

impl Rendered for Html {
    fn page(self) -> Result<Page, Refusal> {
        let mut page = Page::new();
        page.html(self)?;
        Ok(page)
    }
}

impl sealed::Sealed for Page {}

impl Rendered for Page {
    fn page(self) -> Result<Page, Refusal> {
        Ok(self)
    }
}

/// One CALL, as the table's function for an action is given it: the
/// SDK's loop makes it, and the build's function hands it the action's
/// phases (`request`, `live`, `submitted`, `worker`'s `worker`).
pub struct Call<'c> {
    pub(crate) runner: &'c mut dyn Runner,
}

impl<'c> Call<'c> {
    pub(crate) fn new(runner: &'c mut dyn Runner) -> Call<'c> {
        Call { runner }
    }
}

/// The SDK's loop, as a CALL's `Call` reaches it.
pub(crate) trait Runner {
    fn request(&mut self, phases: &dyn RequestPhases);
    fn worker(&mut self, run: &dyn WorkerRun);
}

/// What the build read of an action, for the loop's checks.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Plan {
    pub action: &'static str,
    pub keys: &'static [Key],
    pub statuses: &'static [&'static str],
    pub assertions: &'static [u32],
    pub routes: bool,
    pub renders: bool,
}

/// What a route passed on: the id, and the data as JSON.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct RouteData {
    pub id: Option<Id>,
    pub data: String,
}

/// What a handle returned, and its render's page when it rendered.
#[derive(Debug)]
pub(crate) struct Handled {
    pub status: &'static str,
    pub keep: bool,
    pub session: Session,
    pub page: Option<Page>,
}

/// An action's phases, their types put away. Each takes what its CALL
/// gives and returns what its answer is made of; each phase runs inside
/// the call that runs it.
pub(crate) trait RequestPhases {
    fn plan(&self) -> Plan;
    /// The route: none when it declines the request.
    fn route(&self, request: &Request<'_>) -> Result<Option<RouteData>, Refusal>;
    /// The prefetch, over the action's data as JSON: the queries it made
    /// are in `db`, and the struct it returned is dropped.
    fn prefetch(&self, given: &Given, data: &str, db: &mut PrefetchDb) -> Result<(), Refusal>;
    /// The handle, over the action's data and its prefetch's rows, and
    /// then, when `render`, the render.
    fn handle(
        &self,
        given: &Given,
        data: &str,
        sets: &[RowSet<'_>],
        db: &mut WriteDb,
        render: bool,
    ) -> Result<Handled, Refusal>;
}

/// The contexts of one kind of action: a request's, or a live one's.
pub(crate) trait Contexts<D, P, S> {
    type Prefetch;
    type Handle;
    type Render;
    fn prefetch(given: &Given, data: D) -> Self::Prefetch;
    fn handle(given: &Given, data: D, prefetched: P) -> Self::Handle;
    fn render(handle: Self::Handle, status: S) -> Self::Render;
}

pub(crate) struct Plain;

impl<D, P, S> Contexts<D, P, S> for Plain {
    type Prefetch = PrefetchCtx<D>;
    type Handle = HandleCtx<D, P>;
    type Render = RenderCtx<D, P, S>;

    fn prefetch(given: &Given, data: D) -> PrefetchCtx<D> {
        given.prefetch(data)
    }

    fn handle(given: &Given, data: D, prefetched: P) -> HandleCtx<D, P> {
        given.handle(data, prefetched)
    }

    fn render(handle: HandleCtx<D, P>, status: S) -> RenderCtx<D, P, S> {
        handle.render(status)
    }
}

pub(crate) struct Live;

impl<D, P, S> Contexts<D, P, S> for Live {
    type Prefetch = LivePrefetchCtx<D>;
    type Handle = LiveHandleCtx<D, P>;
    type Render = LiveRenderCtx<D, P, S>;

    fn prefetch(given: &Given, data: D) -> LivePrefetchCtx<D> {
        given.live_prefetch(data)
    }

    fn handle(given: &Given, data: D, prefetched: P) -> LiveHandleCtx<D, P> {
        given.live_handle(data, prefetched)
    }

    fn render(handle: LiveHandleCtx<D, P>, status: S) -> LiveRenderCtx<D, P, S> {
        handle.render(status)
    }
}

/// A handle at its own type: the three a table's function may hand over,
/// each giving the loop the same `Outcome`.
pub(crate) trait HandlePhase<C, S> {
    fn run(&self, ctx: &C, db: &mut WriteDb) -> Outcome<S>;
}

/// A request's handle: it writes, and may change the session.
struct Answers<D, P, H>(fn(&HandleCtx<D, P>, &mut WriteDb) -> H);

impl<D, P, S, H: HandleReturn<S>> HandlePhase<HandleCtx<D, P>, S> for Answers<D, P, H> {
    fn run(&self, ctx: &HandleCtx<D, P>, db: &mut WriteDb) -> Outcome<S> {
        (self.0)(ctx, db).outcome()
    }
}

/// A cron's or a submitted action's handle: it writes, has no browser,
/// and so cannot sign one in or out (`Submitted`).
struct Unattended<D, P, H>(fn(&HandleCtx<D, P>, &mut WriteDb) -> H);

impl<D, P, S, H: SubmittedReturn<S>> HandlePhase<HandleCtx<D, P>, S> for Unattended<D, P, H> {
    fn run(&self, ctx: &HandleCtx<D, P>, db: &mut WriteDb) -> Outcome<S> {
        (self.0)(ctx, db).outcome()
    }
}

/// A live action's handle: it answers a GET, which only reads, so it
/// is given no `db` and returns its status alone.
struct Reads<D, P, S>(fn(&LiveHandleCtx<D, P>) -> S);

impl<D, P, S> HandlePhase<LiveHandleCtx<D, P>, S> for Reads<D, P, S> {
    fn run(&self, ctx: &LiveHandleCtx<D, P>, _: &mut WriteDb) -> Outcome<S> {
        Outcome::new((self.0)(ctx))
    }
}

/// An action's phases at their own types.
struct Typed<'g, C: Contexts<D, P, S>, D, P, S: 'static, R, H, V> {
    glue: &'g Glue<D, P, S>,
    route: Option<fn(&Request<'_>) -> Option<R>>,
    prefetch: fn(&C::Prefetch, &mut PrefetchDb) -> P,
    handle: H,
    render: Option<fn(&C::Render) -> V>,
}

impl<C, D, P, S, R, H, V> RequestPhases for Typed<'_, C, D, P, S, R, H, V>
where
    C: Contexts<D, P, S>,
    R: RouteReturn<D>,
    H: HandlePhase<C::Handle, S>,
    V: Rendered,
{
    fn plan(&self) -> Plan {
        Plan {
            action: self.glue.action,
            keys: self.glue.keys,
            statuses: self.glue.statuses,
            assertions: self.glue.assertions,
            routes: self.route.is_some(),
            renders: self.render.is_some(),
        }
    }

    fn route(&self, request: &Request<'_>) -> Result<Option<RouteData>, Refusal> {
        let route = self.route.expect("an action with a route");
        let Some(routed) = route(request) else {
            return Ok(None);
        };
        let routed = routed.routed();
        let data = data_json(&routed.data, self.glue.data_write)?;
        Ok(Some(RouteData {
            id: routed.id,
            data,
        }))
    }

    fn prefetch(&self, given: &Given, data: &str, db: &mut PrefetchDb) -> Result<(), Refusal> {
        assert!(given.action == self.glue.action);
        let data = data_read(data, self.glue.data_read)?;
        let ctx = C::prefetch(given, data);
        let _placeholders: P = (self.prefetch)(&ctx, db);
        Ok(())
    }

    fn handle(
        &self,
        given: &Given,
        data: &str,
        sets: &[RowSet<'_>],
        db: &mut WriteDb,
        render: bool,
    ) -> Result<Handled, Refusal> {
        assert!(given.action == self.glue.action);
        let data = data_read(data, self.glue.data_read)?;
        let prefetched = rows_read(self.glue.keys, sets, self.glue.rows)?;
        let ctx = C::handle(given, data, prefetched);
        let outcome = self.handle.run(&ctx, db);
        let status = (self.glue.status)(&outcome.status);
        assert!(self.glue.statuses.contains(&status));
        // Before the render: a handle that cannot be answered renders
        // nothing.
        returned_check(given, status, &outcome, db)?;
        let page = match (render, self.render) {
            (false, _) => None,
            (true, Some(render)) => Some(render(&C::render(ctx, outcome.status)).page()?),
            (true, None) => panic!("{}: a render asked of an action with none", given.action),
        };
        Ok(Handled {
            status,
            keep: outcome.keep,
            session: outcome.session,
            page,
        })
    }
}

/// What a handle returned, against what it may: `keep()` only beside a
/// status that is not `ok` (as `keepRead`), a status that is not `ok`
/// saves nothing unless kept, and with no browser (a cron's run, an
/// action a worker named) no sign-in or sign-out (as `sessionRead`;
/// `Submitted` has neither, so this is the backstop of its type).
fn returned_check<S>(
    given: &Given,
    status: &str,
    outcome: &Outcome<S>,
    db: &WriteDb,
) -> Result<(), Refusal> {
    let ok = status == "ok";
    if outcome.keep && ok {
        return Err(Refusal::threw(
            "keep() is for a status that is not ok: an ok handle's writes are saved",
        ));
    }
    if !ok && db.wrote() && !outcome.keep {
        return Err(Refusal::threw(format!(
            "status {status:?} after writes or dispatches: a refusal saves nothing; return \
             it kept to save them (Outcome::new(..).keep(), or Submitted's)"
        )));
    }
    let browser = given.context.visitor.is_some();
    let changes_browser = matches!(
        outcome.session,
        Session::SignIn(_) | Session::SignOut | Session::RevokeSignIn(_)
    );
    if !browser && changes_browser {
        return Err(Refusal::threw(
            "an action a worker submits or a cron has no browser, and cannot sign in or out; \
             it can revoke a user: Submitted::new(status).revoke(user)",
        ));
    }
    Ok(())
}

/// A request's four phases.
pub fn request<D, P, S, R, H, V>(
    call: &mut Call<'_>,
    glue: &Glue<D, P, S>,
    route: fn(&Request<'_>) -> Option<R>,
    prefetch: fn(&PrefetchCtx<D>, &mut PrefetchDb) -> P,
    handle: fn(&HandleCtx<D, P>, &mut WriteDb) -> H,
    render: fn(&RenderCtx<D, P, S>) -> V,
) where
    R: RouteReturn<D>,
    H: HandleReturn<S>,
    V: Rendered,
{
    let phases = Typed::<Plain, D, P, S, R, _, V> {
        glue,
        route: Some(route),
        prefetch,
        handle: Answers(handle),
        render: Some(render),
    };
    call.runner.request(&phases);
}

/// A live action's four phases (`// live`): no `now`, no `random`, and
/// a handle with no `db` that returns its status alone, since a live
/// page answers a GET, which only reads (the server refuses a GET's
/// writes, dispatches and session changes).
pub fn live<D, P, S, R, V>(
    call: &mut Call<'_>,
    glue: &Glue<D, P, S>,
    route: fn(&Request<'_>) -> Option<R>,
    prefetch: fn(&LivePrefetchCtx<D>, &mut PrefetchDb) -> P,
    handle: fn(&LiveHandleCtx<D, P>) -> S,
    render: fn(&LiveRenderCtx<D, P, S>) -> V,
) where
    R: RouteReturn<D>,
    V: Rendered,
{
    let phases = Typed::<Live, D, P, S, R, _, V> {
        glue,
        route: Some(route),
        prefetch,
        handle: Reads(handle),
        render: Some(render),
    };
    call.runner.request(&phases);
}

/// A cron's or a submitted action's two phases: a prefetch and a
/// handle, no route, no render. The handle returns its status or a
/// `Submitted`: it has no browser to sign in or out.
pub fn submitted<D, P, S, H>(
    call: &mut Call<'_>,
    glue: &Glue<D, P, S>,
    prefetch: fn(&PrefetchCtx<D>, &mut PrefetchDb) -> P,
    handle: fn(&HandleCtx<D, P>, &mut WriteDb) -> H,
) where
    H: SubmittedReturn<S>,
{
    let phases = Typed::<Plain, D, P, S, D, _, Html> {
        glue,
        route: None,
        prefetch,
        handle: Unattended(handle),
        render: None,
    };
    call.runner.request(&phases);
}

/// A worker's types, written by the build in the workers crate.
pub struct WorkerGlue<D> {
    pub worker: &'static str,
    /// Its `// timeout`.
    pub timeout_ms: u32,
    pub data_read: fn(&mut Object<'_>) -> Result<D, ReadError>,
}

/// A worker's function.
pub fn worker<D>(
    call: &mut Call<'_>,
    glue: &WorkerGlue<D>,
    run: fn(&WorkerCtx<D>, &mut WorkerDb<'_>) -> Named,
) {
    call.runner.worker(&TypedWorker { glue, run });
}

/// A handle's answer from what it returned and what its `db` recorded,
/// which `Typed::handle` checked before the render (`returned_check`).
pub(crate) fn handle_answer(handled: &Handled, db: WriteDb) -> Handle<'static> {
    let ok = handled.status == "ok";
    assert!(!(handled.keep && ok), "checked after the handle");
    assert!(
        ok || handled.keep || !db.wrote(),
        "checked after the handle"
    );
    let (writes, dispatches) = db.into_parts();
    Handle {
        status: handled.status,
        session: handled.session,
        keep: handled.keep,
        writes,
        dispatches,
    }
}

#[cfg(test)]
mod tests;
