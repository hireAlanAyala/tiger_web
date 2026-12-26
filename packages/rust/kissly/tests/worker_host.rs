//! A worker process's loop (`__kissly_glue::WorkerProcess`): runs of the
//! test project's worker, their queries answered by a server of the
//! test's own (`Turns`), against `frames.json`'s worker frames byte for
//! byte; a run that fails, then one answered as in a fresh process; the
//! limit of a run's queries; a run the server stops, and none after it;
//! a long message cut before its place; and, in children of this binary
//! (`worker_child`), a run that replaces the panic hook ending the
//! process.

mod json;
mod project;
mod wire;

use std::io::Write as _;
use std::os::unix::process::ExitStatusExt;
use std::panic::AssertUnwindSafe;
use std::process::{Command, ExitStatus, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use json::vector;
use kissly::__kissly_glue::{Ended, Stopped, Turns, WorkerProcess};
use kissly::Id;
use kissly::protocol_generated::{FailureClass, ResultFlag, WORKER_QUERIES_MAX, WORKER_RESULT_MAX};

fn vector_frame(name: &str) -> Vec<u8> {
    let frames = vector("frames.json").get("frames").items();
    let frame = frames
        .into_iter()
        .find(|frame| frame.get("name").str() == name);
    frame
        .unwrap_or_else(|| panic!("no frame {name}"))
        .get("hex")
        .hex()
}

/// What the server does with a QUERY: answers it, or stops the run.
type Answer = Box<dyn FnMut(&[u8]) -> Result<Vec<u8>, Stopped>>;

struct Server {
    answer: Answer,
    cancelled: Arc<AtomicBool>,
    asked: Vec<Vec<u8>>,
}

impl Server {
    fn new(answer: Answer) -> Server {
        Server {
            answer,
            cancelled: Arc::new(AtomicBool::new(false)),
            asked: Vec::new(),
        }
    }
}

impl Turns for Server {
    fn signal(&self) -> Box<dyn Fn() -> bool + Send + Sync> {
        let cancelled = Arc::clone(&self.cancelled);
        Box::new(move || cancelled.load(Ordering::SeqCst))
    }

    fn query(&mut self, query: &[u8], reply: &mut Vec<u8>) -> Result<(), Stopped> {
        self.asked.push(query.to_vec());
        let answer = (self.answer)(query)?;
        reply.clear();
        reply.extend_from_slice(&answer);
        Ok(())
    }
}

/// The vectors' QUERY_RESULT for the query `query`: its row set, after
/// that query's own request and query ids.
fn stock(query: &[u8]) -> Result<Vec<u8>, Stopped> {
    let vector = vector_frame("QUERY_RESULT: a worker's query answered");
    let mut answer = query[..11].to_vec();
    answer[0] = vector[0];
    answer.extend_from_slice(&vector[11..]);
    Ok(answer)
}

fn charge(request_id: u64, amount: i64) -> Vec<u8> {
    let body = format!("{{\"amount\":{amount}}}");
    let id = Id::new(project::ORDER_ID);
    wire::worker_call_encode(request_id, "charge_payment", id, &body)
}

fn run(frame: &[u8], server: &mut Server) -> (Ended, Vec<u8>) {
    let mut process = WorkerProcess::new(&project::WORKERS).unwrap();
    let ended = process.run(frame, server);
    let answer = if ended == Ended::Answered {
        process.answer().to_vec()
    } else {
        Vec::new()
    };
    (ended, answer)
}

fn failure(answer: &[u8]) -> (FailureClass, String) {
    let (_, flag, data) = wire::result_read(answer).expect("a RESULT");
    assert!(flag == ResultFlag::Failure, "not a failure: {flag:?}");
    let (class, text) = wire::failure_read(data).unwrap();
    (class, String::from_utf8(text.to_vec()).unwrap())
}

#[test]
fn the_vectors_run_answered_as_the_vectors() {
    let call = vector_frame("a worker's CALL");
    let query = vector_frame("QUERY: a worker's db.query");
    let mut server = Server::new(Box::new(stock));
    let (ended, answer) = run(&call, &mut server);
    assert!(ended == Ended::Answered);
    assert!(server.asked == [query]);
    assert!(answer == vector_frame("a worker's RESULT: it named an action"));
    let mut server = Server::new(Box::new(stock));
    let (_, none) = run(&charge(6, 1), &mut server);
    assert!(none == vector_frame("a worker's RESULT: it named no action"));
}

#[test]
fn a_run_makes_at_most_its_queries() {
    let mut server = Server::new(Box::new(stock));
    let (ended, answer) = run(&charge(1, 64), &mut server);
    assert!(ended == Ended::Answered && server.asked.len() == WORKER_QUERIES_MAX);
    let (_, flag, _) = wire::result_read(&answer).unwrap();
    assert!(flag == ResultFlag::Success);
    // Each its own id, from 0: the k-th has k - 1.
    let ids: Vec<u16> = server
        .asked
        .iter()
        .map(|query| u16::from_be_bytes([query[9], query[10]]))
        .collect();
    assert!(ids == (0..64).collect::<Vec<u16>>());
    let mut server = Server::new(Box::new(stock));
    let (_, answer) = run(&charge(1, 65), &mut server);
    let (class, text) = failure(&answer);
    assert!(class == FailureClass::Limit && server.asked.len() == WORKER_QUERIES_MAX);
    assert!(
        text.starts_with("[worker] .charge_payment: a worker makes at most 64 queries a run"),
        "{text}"
    );
    assert!(text.contains(project::FILE), "{text}");
}

#[test]
fn a_failed_run_then_one_answered_as_the_first() {
    let fresh = run(&charge(2, 1), &mut Server::new(Box::new(stock))).1;
    let mut process = WorkerProcess::new(&project::WORKERS).unwrap();
    let not_json = wire::worker_call_encode(2, "charge_payment", Id::new(1), "{");
    let elsewhere = wire::worker_call_encode(2, "elsewhere", Id::new(1), "{}");
    let cases: [(Vec<u8>, FailureClass, &str); 4] = [
        (
            charge(2, -1),
            FailureClass::Threw,
            "[worker] .charge_payment: card declined (",
        ),
        (
            charge(2, -2),
            FailureClass::Threw,
            "the run named .unknown, which is no action of the project's",
        ),
        (
            not_json,
            FailureClass::CallUnreadable,
            "[worker] .charge_payment: the action's data",
        ),
        (
            elsewhere,
            FailureClass::CallUnreadable,
            "the server ran the worker \"elsewhere\"",
        ),
    ];
    for (call, class, begins) in cases {
        let mut server = Server::new(Box::new(stock));
        assert!(process.run(&call, &mut server) == Ended::Answered);
        let (found, text) = failure(process.answer());
        assert!(
            found == class && text.starts_with(begins),
            "{found:?} {text}"
        );
        let mut server = Server::new(Box::new(stock));
        assert!(process.run(&charge(2, 1), &mut server) == Ended::Answered);
        assert!(process.answer() == fresh);
    }
}

#[test]
fn the_servers_answers_to_a_query() {
    // No row set: the server could not run it, and the worker reads why.
    let mut server = Server::new(Box::new(|query: &[u8]| {
        let mut header = query[..11].to_vec();
        header[0] = 0x13;
        Ok(header)
    }));
    let (class, text) = failure(&run(&charge(3, 1), &mut server).1);
    assert!(
        class == FailureClass::Threw && text.contains("could not run the query"),
        "{text}"
    );
    // The answer of another query: the server broke the turns.
    let mut server = Server::new(Box::new(|query: &[u8]| {
        let mut answer = stock(query)?;
        answer[10] ^= 1;
        Ok(answer)
    }));
    let (class, text) = failure(&run(&charge(3, 1), &mut server).1);
    assert!(class == FailureClass::CallUnreadable && text.contains("not of request 3 query 0"));
}

#[test]
fn a_run_the_server_stops_ends_with_nothing() {
    let mut server = Server::new(Box::new(|_: &[u8]| Err(Stopped)));
    let cancelled = Arc::clone(&server.cancelled);
    server.answer = Box::new(move |_: &[u8]| {
        cancelled.store(true, Ordering::SeqCst);
        Err(Stopped)
    });
    let (ended, answer) = run(&charge(4, 64), &mut server);
    // The first query stopped; the run returned at it, and nothing goes back.
    assert!(ended == Ended::Stopped && answer.is_empty() && server.asked.len() == 1);
    // Stopped after it ended: nothing goes back either.
    let mut server = Server::new(Box::new(stock));
    let cancelled = Arc::clone(&server.cancelled);
    server.answer = Box::new(move |query: &[u8]| {
        cancelled.store(true, Ordering::SeqCst);
        stock(query)
    });
    assert!(run(&charge(4, 1), &mut server).0 == Ended::Stopped);
}

#[test]
fn no_run_after_one_the_server_stopped() {
    let mut process = WorkerProcess::new(&project::WORKERS).unwrap();
    let mut server = Server::new(Box::new(|_: &[u8]| Err(Stopped)));
    let cancelled = Arc::clone(&server.cancelled);
    server.answer = Box::new(move |_: &[u8]| {
        cancelled.store(true, Ordering::SeqCst);
        Err(Stopped)
    });
    assert!(process.run(&charge(4, 1), &mut server) == Ended::Stopped);
    let mut server = Server::new(Box::new(stock));
    let again =
        std::panic::catch_unwind(AssertUnwindSafe(|| process.run(&charge(4, 1), &mut server)));
    assert!(again.is_err() && server.asked.is_empty());
}

#[test]
fn a_long_message_is_cut_before_its_place() {
    let (class, text) = failure(&run(&charge(5, -6), &mut Server::new(Box::new(stock))).1);
    let (message, place) = text.rsplit_once(" (").unwrap();
    let message = message.strip_prefix("[worker] .charge_payment: ").unwrap();
    assert!(class == FailureClass::Threw && message.chars().all(|c| c == 'x'));
    assert!(
        place.starts_with(project::FILE) && place.ends_with(')'),
        "{place}"
    );
    assert!(text.len() == WORKER_RESULT_MAX);
}

/// A worker's crate has no lints: a run that replaces the hook ends the
/// process when the run returns, probed after it, before it can hide a
/// panic or turn a later run's assertion into an abort.
#[test]
fn a_run_that_replaces_the_hook_ends_the_process() {
    let aborted = |status: ExitStatus| status.signal() == Some(6);
    let fresh = run(&charge(10, 1), &mut Server::new(Box::new(stock))).1;
    // A hook replaced and its own panic caught: a Success RESULT, were
    // it not probed.
    let ran = worker_child(&[1, -3]);
    assert!(aborted(ran.status), "{:?}", ran.status);
    assert!(ran.answers == [fresh.clone()]);
    // Replaced alone, then an assertion: ended at the first.
    let ran = worker_child(&[1, -4, -5]);
    assert!(aborted(ran.status) && ran.answers == [fresh.clone()]);
    // The assertion in a process whose hook is the SDK's: the run's
    // failure, and the next run as in a fresh process.
    let ran = worker_child(&[-5, 1]);
    assert!(ran.status.success(), "{:?}", ran.status);
    let (class, text) = failure(&ran.answers[0]);
    assert!(class == FailureClass::Assertion, "{text}");
    assert!(ran.answers[1] == fresh);
}

struct Ran {
    status: ExitStatus,
    answers: Vec<Vec<u8>>,
}

/// This test binary again, as `worker_child_process`: a run of each of
/// `amounts`, each answer framed `[len u32 LE][frame]` in a file as it
/// is made, so that an abort keeps those before it.
fn worker_child(amounts: &[i64]) -> Ran {
    use std::sync::atomic::AtomicU32;
    static COUNT: AtomicU32 = AtomicU32::new(0);
    let count = COUNT.fetch_add(1, Ordering::Relaxed);
    let out = std::env::temp_dir().join(format!("kissly-worker-{}-{count}", std::process::id()));
    let amounts: Vec<String> = amounts.iter().map(i64::to_string).collect();
    let status = Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "worker_child_process",
            "--nocapture",
            "--test-threads=1",
        ])
        .env("KISSLY_WORKER_CHILD", amounts.join(","))
        .env("KISSLY_CHILD_OUT", &out)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .unwrap();
    let mut bytes = &std::fs::read(&out).unwrap_or_default()[..];
    _ = std::fs::remove_file(&out);
    let mut answers = Vec::new();
    while !bytes.is_empty() {
        let length = u32::from_le_bytes(bytes[..4].try_into().unwrap()) as usize;
        answers.push(bytes[4..4 + length].to_vec());
        bytes = &bytes[4 + length..];
    }
    Ran { status, answers }
}

/// The child's side of `worker_child`: nothing unless it is one.
#[test]
fn worker_child_process() {
    let Ok(amounts) = std::env::var("KISSLY_WORKER_CHILD") else {
        return;
    };
    let mut process = WorkerProcess::new(&project::WORKERS).unwrap();
    let mut output = std::fs::File::create(std::env::var("KISSLY_CHILD_OUT").unwrap()).unwrap();
    for amount in amounts.split(',') {
        let call = charge(10, amount.parse().unwrap());
        let ended = process.run(&call, &mut Server::new(Box::new(stock)));
        assert!(ended == Ended::Answered);
        let answer = process.answer();
        let length = u32::try_from(answer.len()).unwrap().to_le_bytes();
        output.write_all(&[&length[..], answer].concat()).unwrap();
    }
    std::process::exit(0);
}
