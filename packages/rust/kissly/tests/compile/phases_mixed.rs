// expect: 18: error[E0308]: mismatched types: expected fn pointer, found fn item
// One action's phases share one data, one prefetch and one status type.
use kissly::__kissly_glue::{self as glue, Call, Glue};
use kissly::prelude::*;

pub struct Other;

pub fn route(_: &Request) -> Option<NoData> {
    None
}
pub fn prefetch(_: &PrefetchCtx<NoData>, _: &mut PrefetchDb) {}
pub fn handle(_: &HandleCtx<NoData, Other>, _: &mut WriteDb) {}
pub fn render(_: &RenderCtx<NoData, (), ()>) -> Html {
    html!["<p>x</p>"]
}

pub fn run(call: &mut Call, glue: &Glue<NoData, (), ()>) {
    glue::request(call, glue, route, prefetch, handle, render)
}
