// expect: 13: error[E0308]: mismatched types: expected `Option<Row>`, found `Vec<_>`
// query_all gives a Vec: it is no Option field.
use kissly::prelude::*;

pub struct Row {
    pub id: Id,
}
pub struct Prefetched {
    pub rows: Option<Row>,
}

pub fn prefetch(_: &PrefetchCtx<NoData>, db: &mut PrefetchDb) -> Prefetched {
    Prefetched { rows: db.query_all("SELECT id FROM todos", params![]) }
}
