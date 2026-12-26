// expect: 10: error[E0277]: a data field cannot be an Option of an Option
// An Option of an Option is no data field: null would read two ways.
use kissly::__kissly_glue::{self as glue, Object, ReadError};

pub struct Patch {
    pub note: Option<Option<String>>,
}

pub fn read(o: &mut Object) -> Result<Patch, ReadError> {
    Ok(Patch { note: glue::field(o, "note")? })
}
