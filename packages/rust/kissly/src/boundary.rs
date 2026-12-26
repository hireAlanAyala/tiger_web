//! The failure boundary (4.9): each phase runs inside `catch_unwind`,
//! and a panic in it fails its CALL with a class, while the process goes
//! on to the next CALL (2.7, decision 60).
//!
//! The SDK's panic hook records the phase's failure when the panic
//! starts, before anything unwinds, so a phase that catches its own
//! panic still fails: after the phase the boundary looks at the record,
//! not at how the phase returned. The first failure of a phase is its
//! result. The hook classes a panic:
//!
//! - its payload the SDK's own `Refused` (a limit refused at a call):
//!   the refusal's class and text, at the developer's line;
//! - any other, on a line of the assertion table, of that file:
//!   `assertion`, its place alone (an assertion has no message);
//! - any other: `threw`, the panic's message and its place.
//!
//! The payload is downcast to the crate-private `Refused` alone: a phase
//! that panics with a public `Refusal` of its choosing is `threw`.
//!
//! The record is one fixed buffer on the thread that runs the phases:
//! the hook writes `[phase] .action: `, as much of the message as leaves
//! room for the place, and the place, with no allocation, and reads a
//! long message only as far as it fits.
//!
//! Where the SDK cannot say what happened in a phase it does not answer:
//! the process aborts, and the server fails the CALLs it held ("process
//! ended"). That is a panic that unwound with no record while the hook
//! is not the SDK's (found by a probe: a panic the hook must see), a
//! payload whose drop panics (dropped under a guard that aborts), and,
//! by Rust's own rule, a panic while unwinding. The hook is put back
//! before every phase. Where code the build's lints do not reach runs in
//! a phase (a project that lists dependencies, and always a worker's,
//! whose crate has none of pass 1's lints) it is also probed after every
//! phase, since that code may replace it; code that replaces it and puts
//! it back within a phase hides a caught panic of that phase, and
//! nothing here sees that (4.9, the known gap). A panic on a thread such
//! code spawns is that thread's, not the phase's: the record is the
//! thread's that runs the phases.

use std::any::Any;
use std::cell::{Cell, RefCell};
use std::fmt::{self, Write as _};
use std::panic::{self, AssertUnwindSafe, Location, PanicHookInfo};
use std::sync::{Once, OnceLock};

use crate::db::Refused;
use crate::failure::{Refusal, text_cut};
use crate::protocol_generated::{FAILURE_TEXT_MAX, FailureClass, WORKER_RESULT_MAX};

/// The lines of the `assert!`s in one file of the project, as rustc
/// names the file in a panic's place (`src/todos.rs`): written by the
/// build, every `assert!` outside `#[cfg(test)]`, ascending.
#[derive(Clone, Copy, Debug)]
pub struct Assertions {
    pub file: &'static str,
    pub lines: &'static [u32],
}

/// The phase a failure is of: its name begins the failure's text.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Phase {
    Route,
    Prefetch,
    Handle,
    Render,
    Worker,
}

impl Phase {
    fn name(self) -> &'static str {
        match self {
            Phase::Route => "route",
            Phase::Prefetch => "prefetch",
            Phase::Handle => "handle",
            Phase::Render => "render",
            Phase::Worker => "worker",
        }
    }
}

/// `[phase] .action`, which a failure's text begins with.
pub(crate) fn prefix(phase: Phase, action: &str) -> String {
    format!("[{}] .{action}", phase.name())
}

/// The most bytes of a failure's text the record holds: a worker's
/// RESULT carries up to `WORKER_RESULT_MAX`, a request's answer
/// `FAILURE_TEXT_MAX`, and each boundary records up to its own.
const RECORD_MAX: usize = WORKER_RESULT_MAX;
const _: () = assert!(FAILURE_TEXT_MAX <= RECORD_MAX);

/// A failure's text in a fixed buffer, cut on a character at `limit`:
/// once a write is cut, the rest of that part is dropped, never a
/// later piece of it appended after the cut.
struct Text {
    bytes: [u8; RECORD_MAX],
    length: usize,
    limit: usize,
    cut: bool,
}

impl Text {
    const fn new(limit: usize) -> Text {
        assert!(limit <= RECORD_MAX);
        Text {
            bytes: [0; RECORD_MAX],
            length: 0,
            limit,
            cut: false,
        }
    }

    fn as_str(&self) -> &str {
        std::str::from_utf8(&self.bytes[..self.length]).expect("cut on a character")
    }

    /// `part`, cut so that `after` more bytes fit after it.
    fn part(&mut self, part: &str, after: usize) {
        let limit = self.limit;
        self.limit = limit.saturating_sub(after).max(self.length);
        _ = self.write_str(part);
        self.limit = limit;
        self.cut = false;
    }
}

impl fmt::Write for Text {
    fn write_str(&mut self, text: &str) -> fmt::Result {
        if self.cut {
            return Ok(());
        }
        assert!(self.length <= self.limit);
        let piece = text_cut(text, self.limit - self.length);
        self.bytes[self.length..self.length + piece.len()].copy_from_slice(piece.as_bytes());
        self.length += piece.len();
        self.cut = piece.len() < text.len();
        Ok(())
    }
}

/// The bytes a `Display` writes, counted.
struct Count(usize);

impl fmt::Write for Count {
    fn write_str(&mut self, text: &str) -> fmt::Result {
        self.0 += text.len();
        Ok(())
    }
}

/// A panic's place, after its text: ` (file:line)`, or with its column
/// for a `threw` (an assertion and a limit are named by their line).
struct Place<'l> {
    at: &'l Location<'l>,
    column: bool,
}

impl fmt::Display for Place<'_> {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, " ({}:{}", self.at.file(), self.at.line())?;
        if self.column {
            write!(formatter, ":{}", self.at.column())?;
        }
        formatter.write_str(")")
    }
}

/// A phase's first failure, as the hook recorded it.
struct Record {
    class: FailureClass,
    text: Text,
}

/// The boundary's state on the thread that runs the phases.
struct State {
    /// A phase runs: a panic on this thread is its failure.
    armed: Cell<bool>,
    phase: Cell<Phase>,
    action: Cell<&'static str>,
    assertions: Cell<&'static [Assertions]>,
    /// The most bytes of the running boundary's failure text.
    text_max: Cell<usize>,
    /// The phase's first failure, recorded by the hook.
    record: RefCell<Option<Record>>,
    /// The hook saw the probe.
    probed: Cell<bool>,
}

thread_local! {
    static STATE: State = const {
        State {
            armed: Cell::new(false),
            phase: Cell::new(Phase::Route),
            action: Cell::new(""),
            assertions: Cell::new(&[]),
            text_max: Cell::new(FAILURE_TEXT_MAX),
            record: RefCell::new(None),
            probed: Cell::new(false),
        }
    };
}

/// The probe's payload: a panic only the SDK's hook knows.
struct Probe;

type Hook = Box<dyn Fn(&PanicHookInfo<'_>) + Sync + Send + 'static>;

/// The hook that was installed before the SDK's: it is told of a panic
/// outside any phase (the SDK's own, a test's), which the SDK leaves as
/// it was.
static PREVIOUS: OnceLock<Hook> = OnceLock::new();
static INSTALL: Once = Once::new();

fn hook(info: &PanicHookInfo<'_>) {
    let payload = info.payload();
    // `try_with`: a panic while the thread's state is being destroyed
    // is outside any phase.
    if payload.is::<Probe>() {
        _ = STATE.try_with(|state| state.probed.set(true));
        return;
    }
    if !STATE.try_with(|state| state.armed.get()).unwrap_or(false) {
        if let Some(previous) = PREVIOUS.get() {
            previous(info);
        }
        return;
    }
    _ = STATE.try_with(|state| {
        // The first failure of a phase is its result.
        if state.record.borrow().is_some() {
            return;
        }
        let record = recorded(payload, info.location(), state);
        *state.record.borrow_mut() = Some(record);
    });
}

/// A panic's failure, by its payload and place, its text after the
/// phase and action `state` names.
fn recorded(payload: &(dyn Any + Send), at: Option<&Location<'_>>, state: &State) -> Record {
    let mut text = Text::new(state.text_max.get());
    _ = write!(
        text,
        "[{}] .{}: ",
        state.phase.get().name(),
        state.action.get()
    );
    let Some(at) = at else {
        text.part("a panic with no place", 0);
        return Record {
            class: FailureClass::Threw,
            text,
        };
    };
    let (class, message, column) = if let Some(Refused(refusal)) = payload.downcast_ref::<Refused>()
    {
        (refusal.class, refusal.text.as_str(), false)
    } else if assertion_at(state.assertions.get(), at) {
        // Its message, if one got past the build's rule, is discarded.
        (FailureClass::Assertion, "assertion failed", false)
    } else {
        let message = payload_text(payload).unwrap_or("a panic whose payload is not text");
        (FailureClass::Threw, message, true)
    };
    let place = Place { at, column };
    let mut count = Count(0);
    _ = write!(count, "{place}");
    // The message cut to leave the place room: the place is the record's.
    text.part(message, count.0);
    _ = write!(text, "{place}");
    Record { class, text }
}

fn payload_text(payload: &(dyn Any + Send)) -> Option<&str> {
    if let Some(text) = payload.downcast_ref::<&'static str>() {
        return Some(text);
    }
    payload.downcast_ref::<String>().map(String::as_str)
}

/// Whether a panic at `at` is an `assert!` of the table's.
fn assertion_at(assertions: &[Assertions], at: &Location<'_>) -> bool {
    assertions
        .iter()
        .any(|file| file.file == at.file() && file.lines.binary_search(&at.line()).is_ok())
}

/// The phase now running: the glue's handle says when its render
/// starts, so that a render's failure is named as one. (The glue's own
/// tests run phases with no boundary, which names nothing.)
pub(crate) fn phase_now(phase: Phase) {
    STATE.with(|state| state.phase.set(phase));
}

/// Whether the hook installed is the SDK's: a probe that only it sees.
fn hook_intact() -> bool {
    STATE.with(|state| state.probed.set(false));
    let probe = panic::catch_unwind(|| panic::panic_any(Probe));
    // The probe's payload is the SDK's, and its drop cannot panic.
    drop(probe);
    STATE.with(|state| state.probed.get())
}

/// The process cannot say what happened in a phase: it ends.
fn lost(why: &str) -> ! {
    // A closed standard error is no reason not to end.
    let line = format!("kissly: {why}; this process cannot vouch for itself and ends\n");
    _ = std::io::Write::write_all(&mut std::io::stderr(), line.as_bytes());
    std::process::abort()
}

/// Aborts when dropped: around the drop of a caught panic's payload,
/// which can panic again (a dependency's payload whose `Drop` panics).
struct AbortOnUnwind;

impl Drop for AbortOnUnwind {
    fn drop(&mut self) {
        lost("a panic's payload panicked when it was dropped");
    }
}

fn payload_drop(payload: Box<dyn Any + Send>) {
    let guard = AbortOnUnwind;
    drop(payload);
    std::mem::forget(guard);
}

/// The boundary a process's phases run in.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Boundary {
    assertions: &'static [Assertions],
    /// Code the build's lints do not reach runs in the phases: the hook
    /// is probed after every phase.
    probe_after: bool,
    /// The most bytes of a failure's text.
    text_max: usize,
}

impl Boundary {
    /// A request process's: probed after every phase when the project
    /// lists dependencies.
    pub(crate) fn requests(assertions: &'static [Assertions], dependencies: bool) -> Boundary {
        Boundary::new(assertions, dependencies, FAILURE_TEXT_MAX)
    }

    /// A worker process's: the workers crate has none of pass 1's lints,
    /// so a run may set the hook or catch its own panic, and the hook is
    /// probed after every run.
    pub(crate) fn worker(assertions: &'static [Assertions]) -> Boundary {
        Boundary::new(assertions, true, WORKER_RESULT_MAX)
    }

    /// Installs the SDK's hook, once a process, and checks it is there.
    fn new(assertions: &'static [Assertions], probe_after: bool, text_max: usize) -> Boundary {
        assert!(text_max <= RECORD_MAX);
        INSTALL.call_once(|| {
            let previous = panic::take_hook();
            assert!(PREVIOUS.set(previous).is_ok());
            panic::set_hook(Box::new(hook));
        });
        if !hook_intact() {
            lost("the panic hook is not the SDK's at start");
        }
        Boundary {
            assertions,
            probe_after,
            text_max,
        }
    }

    /// The state of the last CALL, gone: at the start of each CALL, so
    /// that a panic cannot skip it.
    pub(crate) fn reset() {
        STATE.with(|state| {
            assert!(!state.armed.get(), "a CALL starts outside any phase");
            *state.record.borrow_mut() = None;
            state.phase.set(Phase::Route);
            state.probed.set(false);
        });
    }

    /// Runs `body`, the phase `phase` of `action`: its failure, however
    /// it came, with `[phase] .action` before its text.
    pub(crate) fn run<T>(
        &self,
        phase: Phase,
        action: &'static str,
        body: impl FnOnce() -> Result<T, Refusal>,
    ) -> Result<T, Refusal> {
        // Before every phase: whatever replaced it since (a dependency,
        // outside any phase) is replaced. A fn item: no allocation.
        panic::set_hook(Box::new(hook));
        STATE.with(|state| {
            assert!(!state.armed.get(), "phases do not nest");
            *state.record.borrow_mut() = None;
            state.phase.set(phase);
            state.action.set(action);
            state.assertions.set(self.assertions);
            state.text_max.set(self.text_max);
            state.armed.set(true);
        });
        let result = panic::catch_unwind(AssertUnwindSafe(body));
        let (record, phase) = STATE.with(|state| {
            state.armed.set(false);
            (state.record.borrow_mut().take(), state.phase.get())
        });
        let unwound = match result {
            Ok(result) => Some(result),
            Err(payload) => {
                payload_drop(payload);
                None
            }
        };
        if (self.probe_after || (unwound.is_none() && record.is_none())) && !hook_intact() {
            lost("a phase ran under a panic hook that is not the SDK's");
        }
        let failed = match (record, unwound) {
            (Some(record), _) => {
                return Err(Refusal {
                    class: record.class,
                    text: record.text.as_str().to_owned(),
                });
            }
            (None, Some(Ok(value))) => return Ok(value),
            (None, Some(Err(refusal))) => refusal,
            // The hook is the SDK's and saw no panic: `resume_unwind`.
            (None, None) => Refusal::threw("an unwind with no panic (resume_unwind)"),
        };
        Err(failed.within(&prefix(phase, action)))
    }
}

/// A test's view of a limit refused at a call: the refusal `call`
/// panicked with, and the line it was refused at.
#[cfg(test)]
pub(crate) fn refused_at(call: impl FnOnce()) -> (Refusal, u32) {
    let boundary = Boundary::requests(&[], false);
    let mut line = 0;
    let refusal = boundary
        .run(Phase::Handle, "test", || {
            call();
            Ok(())
        })
        .expect_err("the call is refused");
    let text = refusal
        .text
        .strip_prefix("[handle] .test: ")
        .expect("the boundary's prefix");
    let (text, at) = text.rsplit_once(" (").expect("a place");
    if let Some((_, number)) = at.trim_end_matches(')').rsplit_once(':') {
        line = number.parse().expect("a line");
    }
    let refusal = Refusal {
        class: refusal.class,
        text: text.to_owned(),
    };
    (refusal, line)
}
