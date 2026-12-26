// expect: 11: error[E0277]: a data field cannot be `HashMap<std::string::String, i64>`
// A map in data is a BTreeMap: a HashMap's order is its hasher's.
use kissly::__kissly_glue::{self as glue, Object, ReadError};
use std::collections::HashMap;

pub struct Tags {
    pub tags: HashMap<String, i64>,
}

pub fn read(o: &mut Object) -> Result<Tags, ReadError> {
    Ok(Tags { tags: glue::field(o, "tags")? })
}
