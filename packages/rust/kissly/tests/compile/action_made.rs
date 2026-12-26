// expect: 9: error[E0425]: cannot find function `action_name` in module `kissly::worker`
// expect: 13: error[E0425]: cannot find function `worker` in module `kissly::worker`
// expect: 16: error[E0603]: struct `WorkerGlue` is private
// The build's makers are the glue's, which a project's source does not
// name: kissly::worker has none of them.
use kissly::prelude::*;

pub fn made() -> Action<NoData> {
    kissly::worker::action_name("paid", |_, _| {})
}

pub fn run(call: &mut kissly::__kissly_glue::Call) {
    kissly::worker::worker::<NoData>(call, todo_glue(), |_, _| Named::none());
}

pub fn todo_glue() -> &'static kissly::worker::WorkerGlue<NoData> {
    unreachable!()
}
