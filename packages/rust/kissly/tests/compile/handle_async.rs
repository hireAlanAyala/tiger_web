// expect: 16: error[E0308]: mismatched types: one type is more general than the other
// No phase waits: an async handle does not fit the table.
use kissly::__kissly_glue::{self as glue, Call, Glue};
use kissly::prelude::*;

pub fn route(_: &Request) -> Option<NoData> {
    None
}
pub fn prefetch(_: &PrefetchCtx<NoData>, _: &mut PrefetchDb) {}
pub async fn handle(_: &HandleCtx<NoData, ()>, _: &mut WriteDb) {}
pub fn render(_: &RenderCtx<NoData, (), ()>) -> Html {
    html!["<p>x</p>"]
}

pub fn run(call: &mut Call, glue: &Glue<NoData, (), ()>) {
    glue::request(call, glue, route, prefetch, handle, render)
}
