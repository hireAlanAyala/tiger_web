// expect: 10: error[E0451]: fields `data` and `id` of struct `kissly::Routed` are private
// expect: 14: error[E0451]: field `action` of struct `kissly::Named` is private
// expect: 14: error: type `worker::NamedAction` is private
// expect: 17: error[E0451]: fields `name` and `write` of struct `kissly::Action` are private
// expect: 20: error[E0451]: fields `status`, `keep` and `revoke` of struct `kissly::Submitted` are
// What a phase returns is made through the SDK's functions, not by hand.
use kissly::prelude::*;

pub fn route(_: &Request) -> Option<Routed<NoData>> {
    Some(Routed { data: NoData, id: None })
}

pub fn refund(_: &WorkerCtx<NoData>, _: &mut WorkerDb) -> Named {
    Named { action: None }
}

pub const PAID: Action<NoData> = Action { name: "paid", write: |_, _| {} };

pub fn cron(_: &HandleCtx<NoData, ()>, _: &mut WriteDb) -> Submitted<()> {
    Submitted { status: (), keep: true, revoke: None }
}
