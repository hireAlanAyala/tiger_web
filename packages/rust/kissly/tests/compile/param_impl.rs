// expect: 7: error[E0277]: the trait bound `Mine: value::sealed::Sealed` is not satisfied
// Only the SDK implements a statement's parameter type.
use kissly::value::{ToValue, Value};

pub struct Mine;

impl ToValue for Mine {
    fn to_value(&self) -> Value<'_> {
        Value::Null
    }
}
