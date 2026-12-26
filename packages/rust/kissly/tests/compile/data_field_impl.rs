// expect: 7: error[E0277]: the trait bound `Mine: kissly::data::sealed::Sealed` is not satisfied
// Only the SDK implements a data field's trait.
use kissly::__kissly_glue::{Field, JsonValue, Out, ReadError};

pub struct Mine;

impl Field for Mine {
    fn read(_: JsonValue<'_>) -> Result<Mine, ReadError> {
        Ok(Mine)
    }
    fn write(&self, _: &mut Out) {}
}
