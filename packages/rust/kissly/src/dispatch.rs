//! The SDK's loop over a request process's CALLs (2.4): a CALL's bytes
//! in, its RESULT's out, through the table the build writes and each
//! action's phases, every phase inside the failure boundary
//! (`boundary.rs`). The transport (`shm.rs`) and replay (`replay.rs`)
//! hand it frames; it holds no transport, no database and no worker.
//!
//! - `route_prefetch`: each route of the table in order, until one's
//!   `route` accepts, and that action's prefetch as a capture; the route
//!   result and its declarations, or `route_declined`.
//! - `handle_render` with a route section (one trip): the named action's
//!   routes and its capture, and the parameters the capture calls for
//!   compared byte for byte with the server's. Equal: its handle and
//!   render on the rows given. Otherwise `rerouted` and its route
//!   result; when its routes decline, as `route_prefetch` over the
//!   table's other routes.
//! - `handle_render` with none: its handle, and its render when the
//!   CALL has a visitor; the handle's answer.
//! - `submitted_prefetch`: the capture of an action a worker names; its
//!   declarations.
//!
//! A failed CALL fails that CALL, and the next is answered as if it had
//! not been (decision 60): what a CALL uses is made at its start
//! (`reset`; the contexts, `db`s and draws by each phase's call), so a
//! panic cannot leave it for the next. The one state kept between CALLs
//! is the table, which nothing changes.

use crate::answer::{self, Declarations, Handle, ROUTE_DATA_MAX, Routed, route_data_check};
use crate::boundary::{Assertions, Boundary, Phase, prefix};
use crate::call::{Call, Context, HandleRender, RoutePrefetch, SubmittedPrefetch};
use crate::context::Given;
use crate::db::{PrefetchDb, WriteDb};
use crate::failure::Refusal;
use crate::glue::{self, Handled, Plan, RequestPhases, RouteData, Runner, handle_answer};
use crate::id::Id;
use crate::items::Page;
use crate::protocol_generated::{FRAME_MAX, ItemKind};
use crate::route::Route;
use crate::rows::RowSet;
use crate::worker::WorkerRun;

/// What kind of action an entry of the table is: which CALLs it takes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    /// A request's: a route, a prefetch, a handle and a render.
    Request,
    /// A live page's (`// live`): a request's phases, its contexts with
    /// no `now` and no `random`.
    Live,
    /// A cron's: a prefetch and a handle, run with no visitor.
    Cron,
    /// An action only a worker names: a prefetch and a handle.
    Submitted,
}

impl Kind {
    fn routes(self) -> bool {
        matches!(self, Kind::Request | Kind::Live)
    }
}

/// One action of the table: its name and number in the registry, its
/// kind, whether a worker names it (so that it comes as a
/// `submitted_prefetch`, then a `handle_render` with no visitor), and
/// the function that hands its phases over (`glue::request` and kin).
#[derive(Clone, Copy, Debug)]
pub struct Operation {
    pub name: &'static str,
    pub value: u16,
    pub kind: Kind,
    pub named: bool,
    pub run: fn(&mut glue::Call<'_>),
}

/// A route of the table: a `// match` line and the action it names.
#[derive(Clone, Copy, Debug)]
pub struct TableRoute {
    pub route: Route,
    pub action: &'static str,
}

/// A request process's table, as the build writes it.
#[derive(Debug)]
pub struct Table {
    pub operations: &'static [Operation],
    /// In the order a request tries them.
    pub routes: &'static [TableRoute],
    /// The project's `body_max`: the most bytes of JSON a route returns.
    pub body_max: usize,
    /// Every `assert!` of the project's source, by file.
    pub assertions: &'static [Assertions],
    /// The project lists dependencies (`rust_dependencies`): the panic
    /// hook, put back before every phase, is also checked after it.
    pub dependencies: bool,
}

/// A `Runner` that hands the phases it is given to one function.
struct With<F, R> {
    with: Option<F>,
    out: Option<R>,
}

impl<F: FnOnce(&dyn RequestPhases) -> R, R> Runner for With<F, R> {
    fn request(&mut self, phases: &dyn RequestPhases) {
        let with = self
            .with
            .take()
            .expect("a table's function hands its phases over once");
        self.out = Some(with(phases));
    }

    fn worker(&mut self, _: &dyn WorkerRun) {
        panic!("an action's function handed over a worker");
    }
}

/// `with` given the phases of `operation`.
fn with_phases<R>(operation: &Operation, with: impl FnOnce(&dyn RequestPhases) -> R) -> R {
    let mut runner = With {
        with: Some(with),
        out: None,
    };
    (operation.run)(&mut glue::Call::new(&mut runner));
    runner
        .out
        .expect("a table's function hands its phases over")
}

/// The checks of the table before READY (4.7, check 4): each action's
/// function hands over the phases of the action the table names, of its
/// kind.
fn table_check(table: &Table) -> Result<(), String> {
    if table.body_max == 0 || table.body_max > ROUTE_DATA_MAX {
        return Err(format!(
            "body_max {}: it is 1 to {ROUTE_DATA_MAX} bytes",
            table.body_max
        ));
    }
    for (index, operation) in table.operations.iter().enumerate() {
        let name = operation.name;
        let earlier = &table.operations[..index];
        if operation.value == 0 || earlier.iter().any(|other| other.value == operation.value) {
            return Err(format!(
                "{name}: its number {} is root or taken",
                operation.value
            ));
        }
        if earlier.iter().any(|other| other.name == name) {
            return Err(format!("{name}: in the table twice"));
        }
        if operation.kind == Kind::Submitted && !operation.named {
            return Err(format!("{name}: no worker names it, and it has no route"));
        }
        let plan = with_phases(operation, |phases| phases.plan());
        if plan.action != name {
            return Err(format!("{name}: its function hands over .{}", plan.action));
        }
        let routes = operation.kind.routes();
        if plan.routes != routes || plan.renders != routes || !plan.statuses.contains(&"ok") {
            return Err(format!(
                "{name}: its phases are not a {:?}'s",
                operation.kind
            ));
        }
    }
    for route in table.routes {
        let found = table.operations.iter().find(|o| o.name == route.action);
        if !found.is_some_and(|operation| operation.kind.routes()) {
            return Err(format!(
                "{}: a route names it, and it has none",
                route.action
            ));
        }
    }
    assertions_check(table.assertions)
}

pub(crate) fn assertions_check(assertions: &[Assertions]) -> Result<(), String> {
    for file in assertions {
        if file.file.is_empty() || !file.lines.is_sorted_by(|a, b| a < b) {
            return Err(format!("{:?}: its assertions' lines, ascending", file.file));
        }
    }
    Ok(())
}

/// A request process's answers: its table, its boundary, and the frame
/// each answer is written in.
#[derive(Debug)]
pub struct Process {
    table: &'static Table,
    boundary: Boundary,
    out: Vec<u8>,
    /// The parameters a one-trip CALL's prefetch calls for.
    parameters: Vec<u8>,
    failed: Option<Refusal>,
}

/// What a route accepted, and the queries its prefetch declared.
struct Accepted {
    routed: RouteData,
    declarations: Declarations<'static>,
}

/// A one-trip CALL, once its action's route has run.
enum Trip {
    Declined,
    Rerouted(Accepted),
    Handled(Handled, Handle<'static>),
}

impl Process {
    /// The table checked and the SDK's panic hook installed: what a
    /// process does before READY. An error says why it cannot start.
    pub fn new(table: &'static Table) -> Result<Process, String> {
        table_check(table)?;
        Ok(Process {
            table,
            boundary: Boundary::requests(table.assertions, table.dependencies),
            out: Vec::with_capacity(FRAME_MAX),
            parameters: Vec::new(),
            failed: None,
        })
    }

    /// The answer to the CALL `frame`, every CALL answered: a failure
    /// when it could not be (of request id 0 when the frame has none to
    /// give).
    pub fn answer(&mut self, frame: &[u8]) -> &[u8] {
        self.reset();
        let failed = match crate::call::call_read(frame) {
            Err(unreadable) => Some((unreadable.request_id.unwrap_or(0), unreadable.refusal)),
            Ok((request_id, call)) => match self.call(request_id, &call) {
                Ok(()) => None,
                Err(refusal) => Some((request_id, refusal)),
            },
        };
        if let Some((request_id, refusal)) = failed {
            answer::failure(&mut self.out, request_id, &refusal);
            self.failed = Some(refusal);
        }
        assert!(!self.out.is_empty() && self.out.len() <= FRAME_MAX);
        &self.out
    }

    /// Why the last CALL failed, for the process's log.
    pub fn failed(&self) -> Option<&Refusal> {
        self.failed.as_ref()
    }

    fn reset(&mut self) {
        self.out.clear();
        self.parameters.clear();
        self.failed = None;
        Boundary::reset();
    }

    fn call(&mut self, request_id: u64, call: &Call<'_>) -> Result<(), Refusal> {
        match call {
            Call::RoutePrefetch(call) => self.route_prefetch(request_id, call, None),
            Call::HandleRender(call) => self.handle_render(request_id, call),
            Call::SubmittedPrefetch(call) => self.submitted_prefetch(request_id, call),
        }
    }

    fn operation(&self, value: u16, what: &str) -> Result<&'static Operation, Refusal> {
        let table: &'static Table = self.table;
        let found = table.operations.iter().find(|o| o.value == value);
        found.ok_or_else(|| {
            Refusal::unreadable(format!("{what}: action {value} is none of this process's"))
        })
    }

    /// Tries the table's routes in order, but `skip`'s, which declined
    /// already (a one-trip CALL's): the first whose `route` accepts
    /// answers with its route result, `rerouted` when `skip` is some.
    fn route_prefetch(
        &mut self,
        request_id: u64,
        call: &RoutePrefetch<'_>,
        skip: Option<u16>,
    ) -> Result<(), Refusal> {
        let table: &'static Table = self.table;
        for entry in table.routes {
            let operation = table.operations.iter().find(|o| o.name == entry.action);
            let operation = operation.expect("checked at start");
            if skip == Some(operation.value) {
                continue;
            }
            let accepted =
                with_phases(operation, |phases| self.accepts(phases, &entry.route, call))?;
            if let Some(accepted) = accepted {
                return self.route_result(request_id, operation, &accepted, skip.is_some());
            }
        }
        answer::route_declined(&mut self.out, request_id);
        Ok(())
    }

    /// The route of `phases` on the request, when `route` matches it, and
    /// then, when it accepts, its prefetch's capture.
    fn accepts(
        &self,
        phases: &dyn RequestPhases,
        route: &Route,
        call: &RoutePrefetch<'_>,
    ) -> Result<Option<Accepted>, Refusal> {
        let Some(request) = route.request(call.method, call.target, call.body) else {
            return Ok(None);
        };
        let action = phases.plan().action;
        let routed = self
            .boundary
            .run(Phase::Route, action, || phases.route(&request))?;
        let Some(routed) = routed else {
            return Ok(None);
        };
        route_data_check(&routed.data, self.table.body_max)
            .map_err(|refusal| refusal.within(&prefix(Phase::Route, action)))?;
        let given = given(action, routed.id, call.context);
        let declarations = self.capture(phases, &given, &routed.data)?;
        Ok(Some(Accepted {
            routed,
            declarations,
        }))
    }

    fn route_result(
        &mut self,
        request_id: u64,
        operation: &Operation,
        accepted: &Accepted,
        rerouted: bool,
    ) -> Result<(), Refusal> {
        let routed = Routed {
            operation: operation.value,
            id: accepted.routed.id,
            data: &accepted.routed.data,
        };
        answer::route_result(
            &mut self.out,
            request_id,
            rerouted,
            &routed,
            &accepted.declarations,
            self.table.body_max,
        )
        .map_err(|refusal| refusal.within(&format!(".{}", operation.name)))
    }

    /// A prefetch run as a capture: the queries it made, each checked at
    /// its call against the plan, and the plan made whole.
    fn capture(
        &self,
        phases: &dyn RequestPhases,
        given: &Given,
        data: &str,
    ) -> Result<Declarations<'static>, Refusal> {
        let plan: Plan = phases.plan();
        let mut db = PrefetchDb::new(plan.keys);
        self.boundary.run(Phase::Prefetch, plan.action, || {
            phases.prefetch(given, data, &mut db)
        })?;
        db.finish()
            .map_err(|refusal| refusal.within(&prefix(Phase::Prefetch, plan.action)))
    }

    fn submitted_prefetch(
        &mut self,
        request_id: u64,
        call: &SubmittedPrefetch<'_>,
    ) -> Result<(), Refusal> {
        let operation = self.operation(call.operation, "submitted_prefetch")?;
        if !operation.named {
            return Err(Refusal::unreadable(format!(
                "submitted_prefetch: no worker names {}",
                operation.name
            )));
        }
        let given = given(operation.name, call.id, call.context);
        let declarations =
            with_phases(operation, |phases| self.capture(phases, &given, call.body))?;
        answer::declarations(&mut self.out, request_id, &declarations)
            .map_err(|refusal| refusal.within(&format!(".{}", operation.name)))
    }

    fn handle_render(&mut self, request_id: u64, call: &HandleRender<'_>) -> Result<(), Refusal> {
        let operation = self.operation(call.operation, "handle_render")?;
        let browser = call.context.visitor.is_some();
        if let Some(why) = visitor_refusal(operation, browser, call.route.is_some()) {
            return Err(Refusal::unreadable(format!("{}{why}", operation.name)));
        }
        let given = given(operation.name, call.id, call.context);
        let submitted = !browser && operation.kind != Kind::Cron;
        let Some(section) = &call.route else {
            let (handled, handle) = with_phases(operation, |phases| {
                let sets = &call.row_sets;
                self.handle(phases, &given, call.body, sets, browser, submitted)
            })?;
            return self.handle_result(request_id, operation, &handled, &handle);
        };
        let request = RoutePrefetch {
            context: call.context,
            method: section.method,
            target: section.target,
            body: call.body,
        };
        let trip = with_phases(operation, |phases| {
            self.one_trip(phases, &request, section.parameters, &call.row_sets)
        })?;
        match trip {
            Trip::Declined => self.route_prefetch(request_id, &request, Some(operation.value)),
            Trip::Rerouted(accepted) => self.route_result(request_id, operation, &accepted, true),
            Trip::Handled(handled, handle) => {
                self.handle_result(request_id, operation, &handled, &handle)
            }
        }
    }

    /// One trip: the action's own routes, its capture, and, when the
    /// parameters it calls for are the server's, byte for byte, its
    /// handle and render on the rows the server read with them.
    /// Otherwise the server's rows are not this request's: the route
    /// result goes back, and the server reads them again (two trips).
    fn one_trip(
        &mut self,
        phases: &dyn RequestPhases,
        request: &RoutePrefetch<'_>,
        server: &[u8],
        sets: &[RowSet<'_>],
    ) -> Result<Trip, Refusal> {
        let action = phases.plan().action;
        let routes = self.table.routes.iter().filter(|r| r.action == action);
        let mut found = None;
        for route in routes {
            found = self.accepts(phases, &route.route, request)?;
            if found.is_some() {
                break;
            }
        }
        let Some(accepted) = found else {
            return Ok(Trip::Declined);
        };
        parameters_write(&accepted.declarations, &mut self.parameters);
        if self.parameters != server {
            return Ok(Trip::Rerouted(accepted));
        }
        let given = given(action, accepted.routed.id, request.context);
        let data = &accepted.routed.data;
        let (handled, handle) = self.handle(phases, &given, data, sets, true, false)?;
        Ok(Trip::Handled(handled, handle))
    }

    /// The handle, and the render when `render`: what it returned, and
    /// its answer but the render's items.
    fn handle(
        &self,
        phases: &dyn RequestPhases,
        given: &Given,
        data: &str,
        sets: &[RowSet<'_>],
        render: bool,
        submitted: bool,
    ) -> Result<(Handled, Handle<'static>), Refusal> {
        let mut db = WriteDb::new(submitted);
        let handled = self.boundary.run(Phase::Handle, given.action, || {
            phases.handle(given, data, sets, &mut db, render)
        })?;
        let handle = handle_answer(&handled, db);
        Ok((handled, handle))
    }

    fn handle_result(
        &mut self,
        request_id: u64,
        operation: &Operation,
        handled: &Handled,
        handle: &Handle<'_>,
    ) -> Result<(), Refusal> {
        let within = |refusal: Refusal| refusal.within(&format!(".{}", operation.name));
        let items = match &handled.page {
            None => Vec::new(),
            Some(page) => page_items(page).map_err(within)?,
        };
        answer::handle(&mut self.out, request_id, handle, &items).map_err(within)
    }
}

fn page_items(page: &Page) -> Result<Vec<(ItemKind, &str)>, Refusal> {
    let items = page.items()?;
    Ok(items
        .iter()
        .map(|item| (item.kind(), item.text()))
        .collect())
}

fn given(action: &'static str, id: Option<Id>, context: Context) -> Given {
    Given {
        action,
        id,
        context,
    }
}

/// Why a `handle_render` of `operation` cannot be run, after its name,
/// or none: a cron's run and an action a worker submitted come with no
/// visitor and no route section, a request with a visitor (an action a
/// worker names that has a route is either).
fn visitor_refusal(operation: &Operation, browser: bool, route: bool) -> Option<&'static str> {
    match operation.kind {
        Kind::Cron if route => Some(" is a cron, and the server sent it a request"),
        Kind::Cron if browser => Some(": a cron's run names a visitor"),
        Kind::Cron => None,
        Kind::Submitted if browser => {
            Some(": a worker submits it and it has no route, and a request names a visitor")
        }
        _ if browser => None,
        _ if !operation.named => Some(": a request has no visitor"),
        _ if route => Some(": a worker submits it, and the server sent it a request"),
        _ => None,
    }
}

/// The parameters of `declarations`, as the server writes its own in a
/// one-trip CALL: `[query_count]`, then per query `[parameter_count]`
/// and each value.
fn parameters_write(declarations: &Declarations<'_>, out: &mut Vec<u8>) {
    let queries = declarations.queries();
    out.clear();
    out.push(u8::try_from(queries.len()).expect("at most queries_max"));
    for query in queries {
        out.push(u8::try_from(query.parameters.len()).expect("at most parameters_max"));
        for parameter in &query.parameters {
            parameter.encode(out);
        }
    }
}
