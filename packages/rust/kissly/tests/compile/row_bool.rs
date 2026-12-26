// expect: 10: error[E0277]: a row's field cannot be `bool`
// A row's field is one of the SDK's cell types.
use kissly::__kissly_glue::{self as glue, Cells, ReadError};

pub struct Row {
    pub done: bool,
}

pub fn row(c: &mut Cells) -> Result<Row, ReadError> {
    Ok(Row { done: glue::cell(c, "done")? })
}
