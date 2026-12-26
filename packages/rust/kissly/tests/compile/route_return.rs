// expect: 18: error[E0277]: a route returns Option<AddTodo> or Option<Routed<AddTodo>>, not
// A route returns its action's data, or a Routed of it: rustc says which.
use kissly::__kissly_glue::{self as glue, Call, Glue};
use kissly::prelude::*;

pub struct AddTodo {}

pub fn route(_: &Request) -> Option<String> {
    None
}
pub fn prefetch(_: &PrefetchCtx<AddTodo>, _: &mut PrefetchDb) {}
pub fn handle(_: &HandleCtx<AddTodo, ()>, _: &mut WriteDb) {}
pub fn render(_: &RenderCtx<AddTodo, (), ()>) -> Html {
    html!["<p>x</p>"]
}

pub fn run(call: &mut Call, glue: &Glue<AddTodo, (), ()>) {
    glue::request(call, glue, route, prefetch, handle, render)
}
