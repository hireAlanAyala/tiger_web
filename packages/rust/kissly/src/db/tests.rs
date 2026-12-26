use super::{PrefetchDb, WriteDb, refused};
use crate::answer::{Rows, Session};
use crate::boundary::refused_at;
use crate::data::{Out, field_write};
use crate::glue::Key;
use crate::glue::worker_name;
use crate::id::Id;
use crate::outcome::{Outcome, Submitted, SubmittedReturn};
use crate::protocol_generated::{
    CELL_VALUE_MAX, DISPATCHES_PER_HANDLE_MAX, FailureClass, QUERIES_MAX, QueryMode, SQL_MAX,
    WRITES_MAX,
};
use crate::value::Value;

const BY_TITLE: &str = "SELECT id FROM todos WHERE title = ?1";

/// The plan of one query at `line`.
fn key(name: &'static str, mode: QueryMode, sql: &'static str, parameters: u8, line: u32) -> Key {
    Key {
        name,
        mode,
        sql,
        parameters,
        line,
    }
}

fn plan(keys: Vec<Key>) -> &'static [Key] {
    Vec::leak(keys)
}

// Each query on a line of its own, the line beside it.

fn by_title(db: &mut PrefetchDb, title: &str) -> Option<i64> {
    db.query(BY_TITLE, crate::params![title])
}
const BY_TITLE_LINE: u32 = line!() - 2;

fn every_todo(db: &mut PrefetchDb) -> Vec<i64> {
    db.query_all("SELECT id FROM todos", crate::params![])
}
const EVERY_TODO_LINE: u32 = line!() - 2;

fn one(db: &mut PrefetchDb, sql: &'static str, parameter: &str) -> Option<i64> {
    db.query(sql, crate::params![parameter])
}
const ONE_LINE: u32 = line!() - 2;

fn plain(db: &mut PrefetchDb) -> Option<i64> {
    db.query("SELECT 1", crate::params![])
}
const PLAIN_LINE: u32 = line!() - 2;

/// The query of case `at`, each on the line `CASE_LINE + at`.
fn case(db: &mut PrefetchDb, at: u32, title: &str) {
    match at {
        0 => _ = db.query::<i64>(BY_TITLE, crate::params![title]),
        1 => _ = db.query_all::<i64>(BY_TITLE, crate::params![title]),
        2 => _ = db.query::<i64>(BY_TITLE, crate::params![title, title]),
        3 => _ = db.query::<i64>("SELECT 2", crate::params![title]),
        _ => _ = db.query::<i64>(BY_TITLE, crate::params![f64::NAN]),
    }
}
const CASE_LINE: u32 = line!() - 7;

#[test]
fn a_prefetch_records_each_query_and_reads_nothing() {
    let keys = plan(vec![
        key("one", QueryMode::Query, BY_TITLE, 1, BY_TITLE_LINE),
        key(
            "all",
            QueryMode::QueryAll,
            "SELECT id FROM todos",
            0,
            EVERY_TODO_LINE,
        ),
    ]);
    let mut db = PrefetchDb::new(keys);
    let one = by_title(&mut db, "a");
    let all = every_todo(&mut db);
    assert!(one.is_none() && all.is_empty());
    let declarations = db.finish().unwrap();
    let made = declarations.queries();
    assert!(made.len() == 2 && made[0].key == "one" && made[1].key == "all");
    assert!(made[0].mode == QueryMode::Query && made[0].sql == BY_TITLE);
    assert!(made[0].parameters == [Value::Text("a".into())]);
    assert!(made[1].mode == QueryMode::QueryAll && made[1].parameters.is_empty());
}

#[test]
fn a_prefetch_refuses_its_limits_at_the_call() {
    let keys = plan(vec![
        key("q", QueryMode::Query, "SELECT 1", 0, PLAIN_LINE);
        QUERIES_MAX
    ]);
    let mut db = PrefetchDb::new(keys);
    for _ in 0..QUERIES_MAX {
        plain(&mut db);
    }
    let (refusal, line) = refused_at(|| _ = plain(&mut db));
    assert!(refusal.class == FailureClass::Limit && refusal.text.contains("queries_max"));
    assert!(line == PLAIN_LINE && db.declarations().queries().len() == QUERIES_MAX);
    let keys = plan(vec![key("q", QueryMode::Query, "", 1, ONE_LINE)]);
    let refusal = refused(|| _ = one(&mut PrefetchDb::new(keys), "", "a"));
    assert!(refusal.class == FailureClass::Limit && refusal.text.contains("sql_max"));
    let keys = plan(vec![key("q", QueryMode::Query, BY_TITLE, 1, CASE_LINE + 4)]);
    let refusal = refused(|| case(&mut PrefetchDb::new(keys), 4, "a"));
    assert!(refusal.class == FailureClass::Threw && refusal.text.contains("NaN"));
}

#[test]
fn a_prefetch_refuses_the_declarations_past_their_bytes_at_the_call() {
    // A query's SQL of 4,096 bytes and its one text of 65,535: one fits
    // in 131,072 bytes, a second does not.
    let sql: &'static str = String::leak(format!("SELECT ?1{}", " ".repeat(SQL_MAX - 9)));
    let text = "t".repeat(CELL_VALUE_MAX);
    let keys = plan(vec![key("q", QueryMode::Query, sql, 1, ONE_LINE); 2]);
    let mut db = PrefetchDb::new(keys);
    one(&mut db, sql, &text);
    let (refusal, line) = refused_at(|| _ = one(&mut db, sql, &text));
    assert!(line == ONE_LINE, "{line}");
    assert!(refusal.class == FailureClass::Limit, "{refusal}");
    assert!(refusal.text.contains("declarations_max"), "{refusal}");
    assert!(db.declarations().queries().len() == 1);
}

#[test]
fn a_query_the_plan_does_not_have_there_fails_at_its_line() {
    let refused_in = |keys: &'static [Key], at: u32| {
        let (refusal, line) = refused_at(|| case(&mut PrefetchDb::new(keys), at, "a"));
        assert!(refusal.class == FailureClass::Threw, "{refusal}");
        assert!(line == CASE_LINE + at, "{line}");
        refusal.text
    };
    let at = |case: u32| {
        plan(vec![key(
            "buyer",
            QueryMode::Query,
            BY_TITLE,
            1,
            CASE_LINE + case,
        )])
    };
    // Two fields of one SQL exchanged: the first query on the second's line.
    let why = refused_in(at(1), 0);
    let expected = format!(
        "query 1 (buyer) is not the one the build read: on line {}, and the build read it on \
         line {}. Build the project again",
        CASE_LINE,
        CASE_LINE + 1
    );
    assert!(why == expected, "{why}");
    let why = refused_in(at(1), 1);
    assert!(
        why.contains("a db.query_all, and the build read the other mode"),
        "{why}"
    );
    let why = refused_in(at(2), 2);
    assert!(why.contains("2 parameters, and the build read 1"), "{why}");
    let why = refused_in(at(3), 3);
    assert!(
        why.contains("its SQL is not the SQL the build read"),
        "{why}"
    );
    // A query past the plan, and a plan not made whole.
    let why = refused_in(&[], 0);
    assert!(
        why.contains("the build read 0 queries in this prefetch"),
        "{why}"
    );
    let refusal = PrefetchDb::new(at(0)).finish().unwrap_err();
    assert!(refusal.class == FailureClass::Threw);
    assert!(
        refusal
            .text
            .starts_with("the prefetch made 0 of the 1 queries the build read; the next is buyer")
    );
}

struct Refund {
    amount: i64,
}

fn refund_write(d: &Refund, out: &mut Out) {
    field_write(out, "amount", &d.amount);
}

fn float_write(d: &f64, out: &mut Out) {
    field_write(out, "f", d);
}

#[test]
fn a_handle_records_writes_and_dispatches() {
    let mut db = WriteDb::new(false);
    db.execute("INSERT INTO todos (id) VALUES (?1)", crate::params![1]);
    db.execute("UPDATE todos SET done = 1 WHERE id = ?1", crate::params![1])
        .expect_rows(1);
    db.execute("DELETE FROM todos", crate::params![])
        .expect_any_rows();
    let refund = worker_name("refund_payment", refund_write);
    let id = Id::new(7).unwrap();
    db.dispatch(refund, id, &Refund { amount: 5 });
    let (writes, dispatches) = db.into_parts();
    let rows: Vec<Rows> = writes.list().iter().map(|write| write.rows).collect();
    assert!(rows == [Rows::Unstated, Rows::Exactly(1), Rows::Any]);
    assert!(writes.list()[0].parameters == [Value::Integer(1)]);
    let dispatch = &dispatches.list()[0];
    assert!(dispatch.worker == "refund_payment" && dispatch.id == id);
    assert!(dispatch.data == "{\"amount\":5}");
}

#[test]
fn a_handle_refuses_its_limits_at_the_call() {
    let mut db = WriteDb::new(false);
    for _ in 0..WRITES_MAX {
        db.execute("DELETE FROM a", crate::params![]);
    }
    let refusal = refused(|| {
        db.execute("DELETE FROM a", crate::params![]);
    });
    assert!(refusal.class == FailureClass::Limit && refusal.text.contains("writes_max"));

    let refund = worker_name("refund_payment", refund_write);
    let id = Id::new(1).unwrap();
    let mut db = WriteDb::new(false);
    for _ in 0..DISPATCHES_PER_HANDLE_MAX {
        db.dispatch(refund, id, &Refund { amount: 1 });
    }
    let refusal = refused(|| db.dispatch(refund, id, &Refund { amount: 1 }));
    assert!(refusal.text.contains("dispatches_per_handle_max"));
    let mut submitted = WriteDb::new(true);
    submitted.dispatch(refund, id, &Refund { amount: 1 });
    let refusal = refused(|| submitted.dispatch(refund, id, &Refund { amount: 1 }));
    assert!(refusal.text.contains("submitted_dispatches_max"));
    let mut db = WriteDb::new(false);
    let refusal = refused(|| db.dispatch(worker_name("f", float_write), id, &f64::NAN));
    assert!(refusal.class == FailureClass::Threw && refusal.text.contains("NaN"));
}

#[test]
fn an_outcome_changes_the_session_once() {
    let user = Id::new(3).unwrap();
    let other = Id::new(4).unwrap();
    assert!(Outcome::new(1).session == Session::None && !Outcome::new(1).keep);
    assert!(Outcome::new(1).keep().keep);
    assert!(Outcome::new(1).sign_in(user).session == Session::SignIn(user));
    assert!(Outcome::new(1).sign_out().session == Session::SignOut);
    assert!(Outcome::new(1).revoke(user).session == Session::Revoke(user));
    let again = Outcome::new(1).revoke(user).sign_in(user).session;
    assert!(again == Session::RevokeSignIn(user));
    assert!(Outcome::new(1).sign_in(user).revoke(user).session == again);
    for twice in [
        Box::new(|| _ = Outcome::new(1).sign_in(user).sign_in(user)) as Box<dyn FnOnce()>,
        Box::new(|| _ = Outcome::new(1).revoke(user).sign_in(other)),
        Box::new(|| _ = Outcome::new(1).sign_out().revoke(user)),
        Box::new(|| _ = Outcome::new(1).sign_in(user).sign_out()),
    ] {
        let refusal = refused(twice);
        assert!(refusal.class == FailureClass::Threw && refusal.text.contains("once"));
    }
}

#[test]
fn a_submitted_outcome_keeps_and_revokes_once() {
    let user = Id::new(3).unwrap();
    let plain = SubmittedReturn::<i32>::outcome(Submitted::new(1));
    assert!(plain.session == Session::None && !plain.keep);
    let kept = SubmittedReturn::<i32>::outcome(Submitted::new(1).keep().revoke(user));
    assert!(kept.keep && kept.session == Session::Revoke(user));
    let bare = SubmittedReturn::<i32>::outcome(1);
    assert!(bare.status == 1 && bare.session == Session::None);
    let refusal = refused(|| _ = Submitted::new(1).revoke(user).revoke(user));
    assert!(refusal.class == FailureClass::Threw && refusal.text.contains("once"));
}
