use super::{Made, PrefetchDb, WriteDb, refused};
use crate::answer::{Rows, Session};
use crate::data::{Out, field_write};
use crate::glue::worker_name;
use crate::id::Id;
use crate::outcome::{Outcome, Submitted, SubmittedReturn};
use crate::protocol_generated::{
    DISPATCHES_PER_HANDLE_MAX, FailureClass, QUERIES_MAX, QueryMode, WRITES_MAX,
};
use crate::value::Value;

const BY_TITLE: &str = "SELECT id FROM todos WHERE title = ?1";

#[test]
fn a_prefetch_records_each_query_and_reads_nothing() {
    let mut db = PrefetchDb::new();
    let title = String::from("a");
    let line = line!() + 1;
    let one: Option<i64> = db.query(BY_TITLE, crate::params![title]);
    let all: Vec<i64> = db.query_all("SELECT id FROM todos", crate::params![]);
    assert!(one.is_none() && all.is_empty());
    assert!(
        db.made()
            == [
                Made {
                    mode: QueryMode::Query,
                    sql: BY_TITLE,
                    parameters: vec![Value::Text("a".into())],
                    line,
                },
                Made {
                    mode: QueryMode::QueryAll,
                    sql: "SELECT id FROM todos",
                    parameters: vec![],
                    line: line + 1,
                },
            ]
    );
}

#[test]
fn a_prefetch_refuses_its_limits_at_the_call() {
    let mut db = PrefetchDb::new();
    for _ in 0..QUERIES_MAX {
        let _: Option<i64> = db.query("SELECT 1", crate::params![]);
    }
    let refusal = refused(|| {
        let _: Option<i64> = db.query("SELECT 1", crate::params![]);
    });
    assert!(refusal.class == FailureClass::Limit && refusal.text.contains("queries_max"));
    assert!(db.made().len() == QUERIES_MAX);
    let mut db = PrefetchDb::new();
    let refusal = refused(|| {
        let _: Vec<i64> = db.query_all("", crate::params![]);
    });
    assert!(refusal.text.contains("sql_max"));
    let refusal = refused(|| {
        let _: Vec<i64> = db.query_all("SELECT ?1", crate::params![f64::NAN]);
    });
    assert!(refusal.class == FailureClass::Threw);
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
