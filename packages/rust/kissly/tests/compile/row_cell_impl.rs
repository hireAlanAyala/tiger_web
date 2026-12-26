// expect: 8: error[E0277]: the trait bound `Mine: rows::sealed::Sealed` is not satisfied
// Only the SDK implements a row's cell type.
use kissly::__kissly_glue::CellType;
use kissly::rows::Cell;

pub struct Mine;

impl CellType for Mine {
    fn from_cell(_: Cell<'_>) -> Result<Mine, String> {
        Ok(Mine)
    }
}
