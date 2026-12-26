// expect: 6: error[E0507]: cannot move out of `ctx.random`
// Nor moved out of the context, to be drawn from in another phase.
use kissly::prelude::*;

pub fn handle(ctx: &HandleCtx<NoData, ()>, _: &mut WriteDb) -> Draws {
    ctx.random
}
