// expect: 17: error[E0308]: mismatched types: incorrect number of function parameters
// A render has no db: one that takes one does not fit the table.
use kissly::__kissly_glue::{self as glue, Call, Glue};
use kissly::prelude::*;

pub fn route(_: &Request) -> Option<NoData> {
    None
}
pub fn prefetch(_: &PrefetchCtx<NoData>, _: &mut PrefetchDb) {}
pub fn handle(_: &HandleCtx<NoData, ()>, _: &mut WriteDb) {}
pub fn render(_: &RenderCtx<NoData, (), ()>, db: &mut WriteDb) -> Html {
    db.execute("DELETE FROM todos", params![]);
    html!["<p>x</p>"]
}

pub fn run(call: &mut Call, glue: &Glue<NoData, (), ()>) {
    glue::request(call, glue, route, prefetch, handle, render)
}
