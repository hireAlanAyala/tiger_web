// expect: 10: error: unused return value of `kissly::PrefetchDb::query` that must be used
// A query is a field of the struct a prefetch returns; one made and
// dropped is an error under the build's forced unused_must_use.
#![forbid(unused_must_use)]
use kissly::prelude::*;

pub struct Prefetched {}

pub fn prefetch(_: &PrefetchCtx<NoData>, db: &mut PrefetchDb) -> Prefetched {
    db.query::<i64>("SELECT 1", params![]);
    Prefetched {}
}
