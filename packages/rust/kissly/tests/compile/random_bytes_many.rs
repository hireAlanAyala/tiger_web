// expect: 6: error[E0080]: evaluation panicked: random.bytes: N is 1 to 256 (random_bytes_max)
// Nor a draw of more than 256.
use kissly::prelude::*;

pub fn render(ctx: &RenderCtx<NoData, (), ()>) -> Html {
    let many: [u8; 257] = ctx.random.bytes("x");
    html!["<p>", many.len() as i64, "</p>"]
}
