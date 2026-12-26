// expect: 16: error[E0308]: mismatched types: expected fn pointer, found fn item
// A live action's phases take live contexts: one that reads now does not fit.
use kissly::__kissly_glue::{self as glue, Call, Glue};
use kissly::prelude::*;

pub fn route(_: &Request) -> Option<NoData> {
    None
}
pub fn prefetch(_: &LivePrefetchCtx<NoData>, _: &mut PrefetchDb) {}
pub fn handle(_: &LiveHandleCtx<NoData, ()>) {}
pub fn render(ctx: &RenderCtx<NoData, (), ()>) -> Html {
    html!["<p>", ctx.now, "</p>"]
}

pub fn run(call: &mut Call, glue: &Glue<NoData, (), ()>) {
    glue::live(call, glue, route, prefetch, handle, render)
}
