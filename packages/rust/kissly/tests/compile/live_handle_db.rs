// expect: 19: error[E0308]: mismatched types: incorrect number of function parameters
// A live action's handle answers a GET, which only reads: it is given no
// db, and one that takes one does not fit the table.
use kissly::__kissly_glue::{self as glue, Call, Glue};
use kissly::prelude::*;

pub fn route(_: &Request) -> Option<NoData> {
    None
}
pub fn prefetch(_: &LivePrefetchCtx<NoData>, _: &mut PrefetchDb) {}
pub fn handle(_: &LiveHandleCtx<NoData, ()>, db: &mut WriteDb) {
    db.execute("DELETE FROM todos", params![]);
}
pub fn render(_: &LiveRenderCtx<NoData, (), ()>) -> Html {
    html!["<p>x</p>"]
}

pub fn run(call: &mut Call, glue: &Glue<NoData, (), ()>) {
    glue::live(call, glue, route, prefetch, handle, render)
}
