// expect: 9: error[E0624]: associated function `new` is private
// expect: 10: error[E0277]: the trait bound `kissly::Draws: Clone` is not satisfied
// expect: 15: error[E0603]: struct `Random` is private
// A phase's draws are its own: the SDK makes them, and they are not
// cloned, so the rules of one phase hold in it.
use kissly::prelude::*;

pub fn handle(ctx: &HandleCtx<NoData, ()>, _: &mut WriteDb) {
    let mine = Draws::new([0; 32]);
    let cloned = Draws::clone(&ctx.random);
    drop((mine, cloned));
}

// The math underneath is the crate's own.
pub const SIZE: usize = std::mem::size_of::<kissly::random::Random>();
