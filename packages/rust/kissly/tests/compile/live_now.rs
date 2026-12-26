// expect: 6: error[E0609]: no field `now` on type `&kissly::LiveRenderCtx<kissly::NoData, (), ()>`
// A live page is sent only when it differs: no now in its phases.
use kissly::prelude::*;

pub fn render(ctx: &LiveRenderCtx<NoData, (), ()>) -> Html {
    html!["<p>", ctx.now, "</p>"]
}
