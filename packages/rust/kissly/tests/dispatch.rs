//! The request process's loop (`__kissly_glue::Process`), as the
//! generated binary drives it: CALLs the server builds, from
//! `packages/vectors/frames.json` and built here (`wire`), answered
//! through the test project's table (`project`), and read back by the
//! server's rules. A failed CALL of each class, each followed by a CALL
//! that must answer as in a fresh process; the capture's check, the
//! one-trip check, the keep rules; replay's loop, in this process and
//! in a child; and the ends of a process that cannot vouch for itself,
//! each in a child of its own (`child`).

mod json;
mod project;
mod wire;

use std::cell::RefCell;
use std::io::{Cursor, Write as _};
use std::os::unix::process::ExitStatusExt;
use std::process::{Command, ExitStatus, Stdio};
use std::rc::Rc;

use json::vector;
use kissly::__kissly_glue::{Process, Table, replay};
use kissly::answer::Ready;
use kissly::call::{Call, Context, HandleRender, RoutePrefetch, RouteSection, SubmittedPrefetch};
use kissly::protocol_generated::{
    FAILURE_TEXT_MAX, FRAME_MAX, FailureClass, ProcessRole, ResultFlag,
};
use kissly::rows::Cell;
use kissly::{Id, Method};
use project::case;

/// The frame of `frames.json` named `name`.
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

/// The vector's request: its context, target and body.
fn request() -> (Context, &'static str, String) {
    let frame = vector_frame("route_prefetch: a request of two trips, its first");
    let (_, call) = kissly::call::call_read(&frame).unwrap();
    let Call::RoutePrefetch(call) = call else {
        panic!("a route_prefetch")
    };
    assert!(call.target == TARGET);
    (call.context, TARGET, call.body.to_owned())
}

const TARGET: &str = "/orders?coupon=SAVE%205";
const PRODUCT: &str = "8f2c1b0a99e14d3f8a7b6c5d4e3f2a1b";

fn body(quantity: i64) -> String {
    format!("{{\"items\":[{{\"product_id\":\"{PRODUCT}\",\"quantity\":{quantity}}}]}}")
}

fn route_prefetch(request_id: u64, target: &str, body: &str) -> Vec<u8> {
    let (context, _, _) = request();
    let call = RoutePrefetch {
        context,
        method: Method::Post,
        target,
        body,
    };
    wire::call_encode(request_id, &Call::RoutePrefetch(call))
}

/// A row set of `columns` and `rows`, in the server's bytes.
fn row_set(columns: &[&str], rows: &[&[Cell<'_>]]) -> Vec<u8> {
    let mut out = u16::try_from(columns.len()).unwrap().to_be_bytes().to_vec();
    for column in columns {
        out.extend_from_slice(&u16::try_from(column.len()).unwrap().to_be_bytes());
        out.extend_from_slice(column.as_bytes());
    }
    out.extend_from_slice(&u32::try_from(rows.len()).unwrap().to_be_bytes());
    for row in rows {
        for cell in *row {
            wire::cell_encode(&mut out, *cell);
        }
    }
    out
}

/// A handle_render built with no row sets, given `sets`: they are the
/// frame's last part, after their count.
fn with_rows(mut frame: Vec<u8>, sets: &[&[u8]]) -> Vec<u8> {
    assert!(frame.pop() == Some(0));
    frame.push(u8::try_from(sets.len()).unwrap());
    for set in sets {
        frame.extend_from_slice(set);
    }
    frame
}

/// `place_order`'s rows: the order (none) and the product.
fn place_rows() -> (Vec<u8>, Vec<u8>) {
    let order = row_set(&["id", "status"], &[]);
    let product: &[Cell<'_>] = &[
        Cell::Text(PRODUCT.as_bytes()),
        Cell::Text("Mug ☕".as_bytes()),
        Cell::Integer(1250),
    ];
    let products = row_set(&["id", "name", "price_cents"], &[product]);
    (order, products)
}

/// A request's second trip, or a cron's run (no visitor), of `operation`.
fn handle_render(
    request_id: u64,
    operation: u16,
    browser: bool,
    body: &str,
    sets: &[&[u8]],
) -> Vec<u8> {
    let (mut context, _, _) = request();
    if !browser {
        context.visitor = None;
        context.user = None;
        context.dispatch = None;
    }
    let call = HandleRender {
        context,
        operation,
        id: Id::new(project::ORDER_ID),
        route: None,
        body,
        row_sets: Vec::new(),
    };
    with_rows(
        wire::call_encode(request_id, &Call::HandleRender(call)),
        sets,
    )
}

/// A one-trip CALL of `operation` for the vector's request, with the
/// server's parameters `parameters` and its rows.
fn one_trip(operation: u16, body: &str, parameters: &[u8], sets: &[&[u8]]) -> Vec<u8> {
    let (context, target, _) = request();
    let call = HandleRender {
        context,
        operation,
        id: None,
        route: Some(RouteSection {
            method: Method::Post,
            target,
            parameters,
        }),
        body,
        row_sets: Vec::new(),
    };
    with_rows(wire::call_encode(1, &Call::HandleRender(call)), sets)
}

/// The parameters `place_order`'s prefetch gives `product`, as the
/// server writes its own: two queries of one parameter each.
fn place_parameters(product: &str) -> Vec<u8> {
    let mut out = vec![2, 1];
    let text = |out: &mut Vec<u8>, text: &str| {
        out.push(3);
        out.extend_from_slice(&u16::try_from(text.len()).unwrap().to_be_bytes());
        out.extend_from_slice(text.as_bytes());
    };
    text(&mut out, product);
    out.push(1);
    text(&mut out, &format!("[\"{product}\"]"));
    out
}

fn process(table: &'static Table) -> Process {
    Process::new(table).unwrap()
}

fn answer(table: &'static Table, frame: &[u8]) -> Vec<u8> {
    process(table).answer(frame).to_vec()
}

/// A failure's class and text.
fn failure(answer: &[u8]) -> (FailureClass, String) {
    let (_, flag, data) = wire::result_read(answer).expect("a RESULT");
    assert!(flag == ResultFlag::Failure, "not a failure: {flag:?}");
    let (class, text) = wire::failure_read(data).unwrap();
    (class, String::from_utf8(text.to_vec()).unwrap())
}

fn handled(answer: &[u8]) -> wire::HandleRead {
    let (_, flag, data) = wire::result_read(answer).expect("a RESULT");
    assert!(
        flag == ResultFlag::Success,
        "{flag:?}: {:?}",
        failure(answer)
    );
    wire::handle_read(data).expect("a handle's answer the server reads")
}

#[test]
fn the_vectors_request_answered_as_the_vectors() {
    let call = vector_frame("route_prefetch: a request of two trips, its first");
    let routed = vector_frame("route_prefetch's answer: the route result and declarations");
    assert!(answer(&project::TABLE, &call) == routed);
    // Named for `quote`, whose route declines: rerouted to place_order's.
    let (_, _, body) = request();
    let quoted = one_trip(project::QUOTE_VALUE, &body, &[0], &[]);
    let rerouted =
        vector_frame("handle_render's answer, rerouted: another action's route accepted");
    assert!(answer(&project::TABLE, &quoted) == rerouted);
    let declined = vector_frame("route_declined: no route accepted the request");
    assert!(answer(&project::TABLE, &route_prefetch(1, "/nowhere", "")) == declined);
    // A route of the pattern that declines its body: the next is tried.
    assert!(answer(&project::TABLE, &route_prefetch(1, "/orders", "{}")) == declined);
}

#[test]
fn two_trips_and_one_answer_alike() {
    let mut process = process(&project::TABLE);
    let first = process.answer(&route_prefetch(9, TARGET, &body(case::OK)));
    let (_, flag, data) = wire::result_read(first).unwrap();
    assert!(flag == ResultFlag::Success);
    let routed = wire::route_result_read(data).unwrap();
    assert!(routed.operation == project::PLACE_ORDER_VALUE && routed.id == project::ORDER_ID);
    let data = String::from_utf8(routed.data).unwrap();
    let (order, products) = place_rows();
    let sets: &[&[u8]] = &[&order, &products];
    let second = process
        .answer(&handle_render(
            1,
            project::PLACE_ORDER_VALUE,
            true,
            &data,
            sets,
        ))
        .to_vec();
    let read = handled(&second);
    assert!(read.status == b"ok" && read.session == 1 && read.writes.len() == 1);
    assert!(read.items.len() == 1);
    let markup = String::from_utf8(read.items[0].1.clone()).unwrap();
    assert!(
        markup.starts_with("<p>Mug ☕ for ") && markup.ends_with("</p>"),
        "{markup}"
    );
    // One trip, the server's parameters the prefetch's: the same answer.
    let parameters = place_parameters(PRODUCT);
    let trip = one_trip(
        project::PLACE_ORDER_VALUE,
        &body(case::OK),
        &parameters,
        sets,
    );
    assert!(process.answer(&trip) == second);
    // Its parameters another's: the route result goes back, rerouted.
    let other = place_parameters("00000000000000000000000000000001");
    let trip = one_trip(project::PLACE_ORDER_VALUE, &body(case::OK), &other, sets);
    let (_, flag, data) = wire::result_read(process.answer(&trip)).unwrap();
    assert!(flag == ResultFlag::Rerouted);
    let rerouted = wire::route_result_read(data).unwrap();
    assert!(rerouted.operation == project::PLACE_ORDER_VALUE && rerouted.data == data_bytes());
    assert!(rerouted.declarations.queries.len() == 2);
    // The same queries and one more with no parameter: another count of
    // queries, not the prefetch's.
    let mut counted = parameters.clone();
    counted[0] += 1;
    counted.push(0);
    let trip = one_trip(project::PLACE_ORDER_VALUE, &body(case::OK), &counted, sets);
    let (_, flag, _) = wire::result_read(process.answer(&trip)).unwrap();
    assert!(flag == ResultFlag::Rerouted);
    // A route that declines on one trip: the other routes of the table.
    let trip = one_trip(project::PLACE_ORDER_VALUE, "{}", &parameters, sets);
    assert!(process.answer(&trip) == vector_frame("route_declined: no route accepted the request"));
}

fn data_bytes() -> Vec<u8> {
    body(case::OK).into_bytes()
}

/// A failing CALL and its class, and how its text begins.
fn failing() -> Vec<(Vec<u8>, FailureClass, &'static str)> {
    let (order, products) = place_rows();
    let sets: &[&[u8]] = &[&order, &products];
    let place =
        |quantity| handle_render(5, project::PLACE_ORDER_VALUE, true, &body(quantity), sets);
    let mut zero_seed = route_prefetch(5, TARGET, &body(case::OK));
    // The seed, after the header (1 + 8 + 2 + 14) and 40 bytes of context.
    zero_seed[25 + 40..25 + 72].fill(0);
    vec![
        (
            place(case::THREW),
            FailureClass::Threw,
            "[handle] .place_order: index out of bounds",
        ),
        (
            place(case::ASSERTION),
            FailureClass::Assertion,
            "[handle] .place_order: assertion failed (",
        ),
        (
            place(case::LIMIT),
            FailureClass::Limit,
            "[handle] .place_order: a handle makes at most 21",
        ),
        (
            zero_seed,
            FailureClass::CallUnreadable,
            "a CALL's context: a seed of zeros",
        ),
        (
            place(case::UNKEPT),
            FailureClass::Threw,
            "[handle] .place_order: status \"taken\" after",
        ),
        (
            place(case::CAUGHT),
            FailureClass::Assertion,
            "[handle] .place_order: assertion failed (",
        ),
        (
            place(case::FORGED),
            FailureClass::Threw,
            "[handle] .place_order: a panic whose payload",
        ),
        (
            place(case::DROP_PANICS),
            FailureClass::Threw,
            "[handle] .place_order: dropped (",
        ),
        (
            place(case::RENDER_THREW),
            FailureClass::Threw,
            "[render] .place_order: rendered (",
        ),
        (
            place(case::CAUGHT_THEN_THREW),
            FailureClass::Assertion,
            "[handle] .place_order: assertion failed (",
        ),
        (
            place(case::LONG),
            FailureClass::Threw,
            "[handle] .place_order: éé",
        ),
        (
            place(case::RESUMED),
            FailureClass::Threw,
            "[handle] .place_order: an unwind with no panic",
        ),
        (
            route_prefetch(5, "/moved", &body(case::OK)),
            FailureClass::Threw,
            "[prefetch] .moved: query 1 (order) is not the one the build read: on line",
        ),
        (
            b"\x10\x00".to_vec(),
            FailureClass::CallUnreadable,
            "a frame's request id",
        ),
    ]
}

/// A CALL that answers: `place_order`'s second trip, as in the vectors.
fn good() -> Vec<u8> {
    let (order, products) = place_rows();
    handle_render(
        7,
        project::PLACE_ORDER_VALUE,
        true,
        &body(case::OK),
        &[&order, &products],
    )
}

/// An action a worker names, its capture asked for.
fn submitted(operation: u16, body: &str) -> Vec<u8> {
    let (mut context, _, _) = request();
    context.visitor = None;
    context.user = None;
    context.dispatch = None;
    let call = SubmittedPrefetch {
        context,
        operation,
        id: Id::new(3),
        body,
    };
    wire::call_encode(1, &Call::SubmittedPrefetch(call))
}

/// A CALL of each kind that answers: the second trip, one trip with the
/// server's parameters the prefetch's, a route_prefetch and a
/// submitted_prefetch.
fn goods() -> Vec<Vec<u8>> {
    let (order, products) = place_rows();
    let sets: &[&[u8]] = &[&order, &products];
    let parameters = place_parameters(PRODUCT);
    vec![
        good(),
        one_trip(
            project::PLACE_ORDER_VALUE,
            &body(case::OK),
            &parameters,
            sets,
        ),
        route_prefetch(7, TARGET, &body(case::OK)),
        submitted(project::REFUNDED_VALUE, "{\"amount\":1}"),
    ]
}

#[test]
fn a_failed_call_of_each_class_then_one_answered_as_the_first() {
    let fresh: Vec<Vec<u8>> = goods()
        .iter()
        .map(|call| answer(&project::TABLE, call))
        .collect();
    assert!(handled(&fresh[0]).status == b"ok" && handled(&fresh[1]).status == b"ok");
    let mut process = process(&project::TABLE);
    for (call, class, begins) in failing() {
        let (found, text) = failure(process.answer(&call));
        assert!(
            found == class && text.starts_with(begins),
            "{found:?} {text}"
        );
        assert!(
            process
                .failed()
                .is_some_and(|refusal| refusal.class == class)
        );
        for (good, fresh) in goods().iter().zip(&fresh) {
            assert!(process.answer(good) == *fresh, "after {text}");
            assert!(process.failed().is_none());
        }
    }
    // An assertion's place is its file and line, and its message, none.
    let (_, text) = failure(&answer(&project::TABLE, &failing()[1].0));
    let place = format!("({}:{})", project::FILE, project::ASSERT_LINE + 1);
    assert!(
        text == format!("[handle] .place_order: assertion failed {place}"),
        "{text}"
    );
    let (_, text) = failure(&answer(&project::TABLE, &failing()[2].0));
    assert!(
        text.contains("(writes_max)") && text.contains(project::FILE),
        "{text}"
    );
    // A panic on a line another file has an `assert!` on is threw.
    let (_, text) = failure(&answer(&project::TABLE, &failing()[0].0));
    let place = format!("({}:{}:", project::FILE, project::THREW_LINE);
    assert!(text.contains(&place), "{text}");
}

/// A message longer than a failure's text: cut on a character, so that
/// the place still fits, and read no further than that.
#[test]
fn a_long_message_is_cut_before_its_place() {
    let (order, products) = place_rows();
    let sets: &[&[u8]] = &[&order, &products];
    let long = handle_render(1, project::PLACE_ORDER_VALUE, true, &body(case::LONG), sets);
    let mut process = process(&project::TABLE);
    let (class, text) = failure(process.answer(&long));
    let (message, place) = text.rsplit_once(" (").unwrap();
    let message = message.strip_prefix("[handle] .place_order: ").unwrap();
    assert!(class == FailureClass::Threw && message.chars().all(|c| c == 'é'));
    assert!(
        place.starts_with(project::FILE) && place.ends_with(')'),
        "{place}"
    );
    // The last character that fits: one more é would not.
    assert!(text.len() <= FAILURE_TEXT_MAX && text.len() + 2 > FAILURE_TEXT_MAX);
    assert!(process.failed().is_some_and(|refusal| refusal.text == text));
}

#[test]
fn a_child_after_each_failure_answers_as_a_fresh_one() {
    let fresh = child(&["requests"], &goods());
    assert!(fresh.status.success() && fresh.answers.len() == goods().len());
    let mut frames = Vec::new();
    for (call, _, _) in failing() {
        frames.push(call);
        frames.extend(goods());
    }
    let run = child(&["requests"], &frames);
    assert!(run.status.success(), "{:?}", run.status);
    assert!(run.answers.len() == frames.len());
    let each = 1 + goods().len();
    for (index, answer) in run.answers.iter().enumerate() {
        if index % each == 0 {
            failure(answer);
        } else {
            assert!(*answer == fresh.answers[index % each - 1], "answer {index}");
        }
    }
}

#[test]
fn the_keep_rules() {
    let (order, products) = place_rows();
    let sets: &[&[u8]] = &[&order, &products];
    let kept = handle_render(1, project::PLACE_ORDER_VALUE, true, &body(case::KEPT), sets);
    let read = handled(&answer(&project::TABLE, &kept));
    assert!(read.status == b"taken" && read.keep && read.writes.len() == 1);
    let unkept = handle_render(
        1,
        project::PLACE_ORDER_VALUE,
        true,
        &body(case::UNKEPT),
        sets,
    );
    let (class, text) = failure(&answer(&project::TABLE, &unkept));
    assert!(
        class == FailureClass::Threw && text.contains("return it kept"),
        "{text}"
    );
}

#[test]
fn crons_and_actions_a_worker_names() {
    let cron = handle_render(1, project::SWEEP_VALUE, false, "{}", &[]);
    let read = handled(&answer(&project::TABLE, &cron));
    assert!(read.status == b"ok" && read.items.is_empty() && read.writes.len() == 1);
    // A cron's run with a visitor, a request with none: not CALLs to run.
    let browsed = handle_render(1, project::SWEEP_VALUE, true, "{}", &[]);
    let (class, text) = failure(&answer(&project::TABLE, &browsed));
    assert!(class == FailureClass::CallUnreadable && text == "sweep: a cron's run names a visitor");
    let (order, products) = place_rows();
    let sets: &[&[u8]] = &[&order, &products];
    let unseen = handle_render(1, project::PLACE_ORDER_VALUE, false, &body(case::OK), sets);
    let (_, text) = failure(&answer(&project::TABLE, &unseen));
    assert!(text == "place_order: a request has no visitor", "{text}");

    let first = answer(
        &project::TABLE,
        &submitted(project::REFUNDED_VALUE, "{\"amount\":1}"),
    );
    let (_, flag, data) = wire::result_read(&first).unwrap();
    assert!(flag == ResultFlag::Success && data == [0, 0]);
    let named = answer(
        &project::TABLE,
        &submitted(project::PLACE_ORDER_VALUE, &body(3)),
    );
    let (_, text) = failure(&named);
    assert!(
        text == "submitted_prefetch: no worker names place_order",
        "{text}"
    );
    let unknown = answer(&project::TABLE, &submitted(999, "{}"));
    assert!(failure(&unknown).1 == "submitted_prefetch: action 999 is none of this process's");

    let one = handle_render(1, project::REFUNDED_VALUE, false, "{\"amount\":1}", &[]);
    let read = handled(&answer(&project::TABLE, &one));
    assert!(read.dispatches.len() == 1 && read.items.is_empty());
    // An action a worker submitted dispatches one worker, as the run it
    // takes the place of.
    let two = handle_render(1, project::REFUNDED_VALUE, false, "{\"amount\":2}", &[]);
    let (class, text) = failure(&answer(&project::TABLE, &two));
    assert!(
        class == FailureClass::Limit && text.contains("submitted_dispatches_max"),
        "{text}"
    );
}

#[test]
fn route_data_past_body_max_is_refused_at_the_route() {
    let lines: Vec<String> = (0..100)
        .map(|_| format!("{{\"product_id\":\"{PRODUCT}\",\"quantity\":3}}"))
        .collect();
    let body = format!("{{\"items\":[{}]}}", lines.join(","));
    let (class, text) = failure(&answer(&project::TABLE, &route_prefetch(1, TARGET, &body)));
    assert!(class == FailureClass::Limit, "{text}");
    assert!(
        text.starts_with("[route] .place_order: route returned data of")
            && text.contains("(body_max)")
    );
}

#[test]
fn a_table_is_checked_before_ready() {
    use kissly::__kissly_glue::{Kind, Operation};
    static TWICE: Table = Table {
        operations: &[project::TABLE.operations[0], project::TABLE.operations[0]],
        ..CHECKED
    };
    const CHECKED: Table = Table {
        operations: &[],
        routes: &[],
        body_max: 4_096,
        assertions: &[],
        dependencies: false,
    };
    assert!(
        Process::new(&TWICE)
            .unwrap_err()
            .contains("its number 276 is root or taken")
    );
    static NAMED: Table = Table {
        operations: &[Operation {
            name: "quote",
            ..project::TABLE.operations[0]
        }],
        ..CHECKED
    };
    assert!(Process::new(&NAMED).unwrap_err() == "quote: its function hands over .place_order");
    static KIND: Table = Table {
        operations: &[Operation {
            kind: Kind::Cron,
            ..project::TABLE.operations[0]
        }],
        ..CHECKED
    };
    assert!(
        Process::new(&KIND)
            .unwrap_err()
            .contains("its phases are not a Cron's")
    );
}

fn ready() -> Ready {
    Ready {
        registry_checksum: 0xa1b2_c3d4,
        process: 1,
        handlers_fingerprint: 7,
        build_digest: 8,
        role: ProcessRole::Requests,
    }
}

fn framed(frames: &[Vec<u8>]) -> Vec<u8> {
    let mut out = Vec::new();
    for frame in frames {
        out.extend_from_slice(&u32::try_from(frame.len()).unwrap().to_le_bytes());
        out.extend_from_slice(frame);
    }
    out
}

fn unframed(mut bytes: &[u8]) -> Vec<Vec<u8>> {
    let mut frames = Vec::new();
    while !bytes.is_empty() {
        let length = u32::from_le_bytes(bytes[..4].try_into().unwrap()) as usize;
        frames.push(bytes[4..4 + length].to_vec());
        bytes = &bytes[4 + length..];
    }
    frames
}

#[test]
fn replay_answers_each_recorded_call_after_its_ready() {
    let mut process = process(&project::TABLE);
    let calls = [good(), failing()[0].0.clone(), good()];
    let mut output = Vec::new();
    replay(
        &mut process,
        &ready(),
        &mut Cursor::new(framed(&calls)),
        &mut output,
    )
    .unwrap();
    let frames = unframed(&output);
    let mut expected = Vec::new();
    kissly::answer::ready(&mut expected, &ready());
    assert!(frames.len() == 4 && frames[0] == expected);
    assert!(frames[1] == answer(&project::TABLE, &good()) && frames[3] == frames[1]);
    failure(&frames[2]);
    // Input that ends inside a frame, or names one past FRAME_MAX.
    let mut cut = framed(&calls[..1]);
    cut.pop();
    let error = replay(
        &mut process,
        &ready(),
        &mut Cursor::new(cut),
        &mut Vec::new(),
    );
    assert!(
        error
            .unwrap_err()
            .to_string()
            .contains("ended inside a frame")
    );
    let long = u32::try_from(FRAME_MAX + 1).unwrap().to_le_bytes();
    let error = replay(
        &mut process,
        &ready(),
        &mut Cursor::new(long),
        &mut Vec::new(),
    );
    assert!(error.unwrap_err().to_string().contains("(frame_max)"));
    let mut output = Vec::new();
    replay(
        &mut process,
        &ready(),
        &mut Cursor::new(vec![1, 0]),
        &mut output,
    )
    .unwrap_err();
}

/// The server's side of replay: it sends a CALL only once it has the
/// answer to the one before (the READY first), as `replay_command.zig`
/// does. Asked for a CALL before then, it would wait forever: here, an
/// error.
struct Lockstep {
    calls: Vec<Vec<u8>>,
    next: usize,
    offset: usize,
    received: Rc<RefCell<Vec<u8>>>,
}

impl std::io::Read for Lockstep {
    fn read(&mut self, into: &mut [u8]) -> std::io::Result<usize> {
        if self.offset == 0 {
            let answers = unframed(&self.received.borrow()).len();
            if answers != self.next + 1 {
                return Err(std::io::Error::other(format!(
                    "CALL {} asked for with {answers} answers received: a deadlock",
                    self.next
                )));
            }
        }
        let Some(call) = self.calls.get(self.next) else {
            return Ok(0);
        };
        let count = into.len().min(call.len() - self.offset);
        into[..count].copy_from_slice(&call[self.offset..self.offset + count]);
        self.offset += count;
        if self.offset == call.len() {
            self.next += 1;
            self.offset = 0;
        }
        Ok(count)
    }
}

/// What the server received.
struct Received(Rc<RefCell<Vec<u8>>>);

impl std::io::Write for Received {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        self.0.borrow_mut().extend_from_slice(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// Each answer flushed before the next CALL is read: through a buffered
/// output (standard output, a `BufWriter`), the server has it.
#[test]
fn replay_flushes_each_answer_before_the_next_call() {
    let calls = [good(), failing()[0].0.clone(), good()];
    let received = Rc::new(RefCell::new(Vec::new()));
    let mut input = Lockstep {
        calls: calls
            .iter()
            .map(|call| framed(std::slice::from_ref(call)))
            .collect(),
        next: 0,
        offset: 0,
        received: Rc::clone(&received),
    };
    let mut output = std::io::BufWriter::new(Received(Rc::clone(&received)));
    let mut process = process(&project::TABLE);
    replay(&mut process, &ready(), &mut input, &mut output).unwrap();
    drop(output);
    let frames = unframed(&received.borrow());
    assert!(frames.len() == 1 + calls.len());
    assert!(frames[1] == answer(&project::TABLE, &good()));
}

/// A process that cannot vouch for itself ends, by abort: the server
/// sees the process end, and fails the CALLs it held.
#[test]
fn a_process_that_cannot_vouch_for_itself_aborts() {
    let (order, products) = place_rows();
    let sets: &[&[u8]] = &[&order, &products];
    let place =
        |quantity| handle_render(1, project::PLACE_ORDER_VALUE, true, &body(quantity), sets);
    let aborted = |status: ExitStatus| status.signal() == Some(6);
    // A payload whose drop panics, and a drop that panics while the
    // phase unwinds (Rust's own rule).
    let run = child(&["requests"], &[place(case::PAYLOAD_DROP_PANICS)]);
    assert!(
        aborted(run.status) && run.answers.is_empty(),
        "{:?}",
        run.status
    );
    let run = child(&["requests"], &[good(), place(case::UNWIND_DROP_PANICS)]);
    assert!(
        aborted(run.status) && run.answers.len() == 1,
        "{:?}",
        run.status
    );
    // A hook replaced in a phase that then panics: the panic had no record.
    let run = child(&["requests"], &[good(), place(case::HOOK_REPLACED)]);
    assert!(
        aborted(run.status) && run.answers.len() == 1,
        "{:?}",
        run.status
    );
    // Replaced, and the phase returns: found in a project with
    // dependencies, by the probe after each phase.
    let run = child(&["dependent"], &[place(case::HOOK_REPLACED_QUIETLY)]);
    assert!(
        aborted(run.status) && run.answers.is_empty(),
        "{:?}",
        run.status
    );
    // Without dependencies there is no probe after a phase (the
    // project's crate cannot set a hook), and the hook is put back before
    // every phase: the next phase's panic is recorded, as in a fresh
    // process.
    let threw = answer(&project::TABLE, &place(case::THREW));
    let quiet = place(case::HOOK_REPLACED_QUIETLY);
    let run = child(&["requests"], &[quiet.clone(), good()]);
    assert!(run.status.success() && run.answers.len() == 2);
    let run = child(&["requests"], &[quiet, place(case::THREW)]);
    assert!(run.status.success(), "{:?}", run.status);
    assert!(run.answers.len() == 2 && run.answers[1] == threw);
    // A hook a dependency set outside any phase: put back before each,
    // with dependencies or without.
    for table in ["dependent", "requests"] {
        let run = child(&[table, "replaced"], &[place(case::THREW), good()]);
        assert!(run.status.success(), "{table}: {:?}", run.status);
        assert!(run.answers[0] == threw && run.answers[1] == answer(&project::TABLE, &good()));
    }
    // Replaced after the SDK installed its hook, before a process starts:
    // the start's probe ends it before its READY.
    let run = child(&["requests", "restarted"], &[good()]);
    assert!(aborted(run.status) && !run.readied, "{:?}", run.status);
}

struct Run {
    status: ExitStatus,
    /// The child wrote its READY.
    readied: bool,
    answers: Vec<Vec<u8>>,
}

/// This test binary again, as `child_process` with `mode`: replay's
/// loop over `calls`, its answers (after the READY) read back.
fn child(mode: &[&str], calls: &[Vec<u8>]) -> Run {
    use std::sync::atomic::{AtomicU32, Ordering};
    static COUNT: AtomicU32 = AtomicU32::new(0);
    let count = COUNT.fetch_add(1, Ordering::Relaxed);
    let out = std::env::temp_dir().join(format!("kissly-child-{}-{count}", std::process::id()));
    let mut child = Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "child_process",
            "--nocapture",
            "--test-threads=1",
        ])
        .env("KISSLY_CHILD", mode.join(","))
        .env("KISSLY_CHILD_OUT", &out)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(&framed(calls))
        .unwrap();
    let status = child.wait().unwrap();
    let bytes = std::fs::read(&out).unwrap_or_default();
    _ = std::fs::remove_file(&out);
    let mut answers = unframed(&bytes);
    let readied = !answers.is_empty();
    if readied {
        answers.remove(0);
    }
    Run {
        status,
        readied,
        answers,
    }
}

/// The child's side of `child`: nothing unless it is one.
#[test]
fn child_process() {
    let Ok(mode) = std::env::var("KISSLY_CHILD") else {
        return;
    };
    let table = match mode.split(',').next() {
        Some("dependent") => &project::DEPENDENT,
        _ => &project::TABLE,
    };
    let mut process = process(table);
    if mode.contains("replaced") {
        std::panic::set_hook(Box::new(|_| {}));
    }
    if mode.contains("restarted") {
        std::panic::set_hook(Box::new(|_| {}));
        process = Process::new(table).unwrap();
    }
    let out = std::env::var("KISSLY_CHILD_OUT").unwrap();
    let mut output = std::fs::File::create(out).unwrap();
    // Each answer written as it is made: an abort keeps those before it.
    let mut stdin = std::io::stdin().lock();
    replay(
        &mut process,
        &ready(),
        &mut stdin,
        &mut Unbuffered(&mut output),
    )
    .unwrap();
    std::process::exit(0);
}

/// Every write straight to the file, flushed.
struct Unbuffered<'f>(&'f mut std::fs::File);

impl std::io::Write for Unbuffered<'_> {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        self.0.write(bytes)
    }

    fn flush(&mut self) -> std::io::Result<()> {
        self.0.flush()
    }
}
