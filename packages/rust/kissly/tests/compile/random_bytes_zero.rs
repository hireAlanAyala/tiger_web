// expect: 7: error[E0080]: evaluation panicked: random.bytes: N is 1 to 256 (random_bytes_max)
// A draw of no bytes does not build: the constant's assertion fails when
// the phase's code is generated.
use kissly::prelude::*;

pub fn handle(ctx: &HandleCtx<NoData, ()>, _: &mut WriteDb) {
    let _zero: [u8; 0] = ctx.random.bytes("x");
}
