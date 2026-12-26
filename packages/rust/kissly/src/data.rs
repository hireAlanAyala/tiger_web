//! An action's data as JSON, read into and written from the developer's
//! own structs (4.4, "data"): an object, each field under its own name,
//! exactly once. A field missing, a member the struct has no field for,
//! a name twice, or a value of another type, and the read fails, saying
//! which field and why. An `Option` is `null`, and an absent field is
//! refused all the same. An integer field takes integer syntax only.
//!
//! The developer's structs implement nothing: the build writes a reader
//! and a writer for each (4.7) out of the functions here, which the SDK's
//! types (`Field`) and the combinators (`object`, `option`, `vec`, `map`)
//! compose. A map is a `BTreeMap<String, T>`, which reads and writes the
//! same in every run; a `HashMap` is no field (its order is the hasher's).

use std::collections::BTreeMap;
use std::fmt;

use crate::failure::Refusal;
use crate::id::Id;
use crate::json::{self, Kind, Place, Value, WriteError, Writer};
use crate::rows::id_parse;

/// Why data or rows could not be read into the developer's types: where
/// (a field's path, or a query's row and column), and why.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ReadError {
    pub at: String,
    pub why: String,
}

impl ReadError {
    pub(crate) fn new(at: impl Into<String>, why: impl Into<String>) -> ReadError {
        ReadError {
            at: at.into(),
            why: why.into(),
        }
    }

    /// The same error, inside the member `name`.
    fn inside(self, name: &str) -> ReadError {
        let at = match self.at.as_str() {
            "" => name.to_owned(),
            at if at.starts_with('[') => format!("{name}{at}"),
            at => format!("{name}.{at}"),
        };
        ReadError { at, why: self.why }
    }

    fn at_index(self, index: usize) -> ReadError {
        let at = match self.at.as_str() {
            "" => format!("[{index}]"),
            at if at.starts_with('[') => format!("[{index}]{at}"),
            at => format!("[{index}].{at}"),
        };
        ReadError { at, why: self.why }
    }
}

impl fmt::Display for ReadError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.at.is_empty() {
            return formatter.write_str(&self.why);
        }
        write!(formatter, "{}: {}", self.at, self.why)
    }
}

fn kind_name(kind: Kind) -> &'static str {
    match kind {
        Kind::Null => "null",
        Kind::Bool => "a boolean",
        Kind::Number => "a number",
        Kind::String => "a string",
        Kind::Array => "an array",
        Kind::Object => "an object",
    }
}

fn not_of(value: Value<'_>, wanted: &str) -> ReadError {
    ReadError::new(
        "",
        format!("{} where {wanted} is read", kind_name(value.kind())),
    )
}

/// An object being read into a struct: each member is taken once, by
/// name, and one not taken fails the read at its end.
#[derive(Debug)]
pub struct Object<'v> {
    value: Value<'v>,
    taken: Vec<bool>,
}

impl<'v> Object<'v> {
    fn of(value: Value<'v>) -> Result<Object<'v>, ReadError> {
        let Some(count) = value.members().map(|members| members.len()) else {
            return Err(not_of(value, "an object"));
        };
        Ok(Object {
            value,
            taken: vec![false; count],
        })
    }

    /// The member `name`'s value: there, once, and not taken before.
    fn take(&mut self, name: &str) -> Result<Value<'v>, ReadError> {
        let members = self.value.members().expect("an object");
        let mut found = None;
        for (index, (key, value)) in members.enumerate() {
            if key.str() == Some(name) {
                if found.is_some() {
                    return Err(ReadError::new(name, "named twice"));
                }
                found = Some((index, value));
            }
        }
        let Some((index, value)) = found else {
            return Err(ReadError::new(name, "missing"));
        };
        assert!(
            !self.taken[index],
            "a struct's reader takes each field once"
        );
        self.taken[index] = true;
        Ok(value)
    }

    /// Ends the read: every member was a field.
    fn finish(self) -> Result<(), ReadError> {
        let members = self.value.members().expect("an object");
        for (taken, (key, _)) in self.taken.iter().zip(members) {
            if !taken {
                let name = key.str().unwrap_or("(a name with a lone surrogate)");
                return Err(ReadError::new(name, "not a field of the struct"));
            }
        }
        Ok(())
    }
}

/// JSON being written from a struct: the first value that cannot be
/// written (NaN, an infinity, a nesting too deep) is kept, and nothing
/// after it is written.
#[derive(Debug)]
pub struct Out {
    writer: Writer,
    error: Option<WriteError>,
}

impl Out {
    fn new() -> Out {
        Out {
            writer: Writer::new(Place::Data),
            error: None,
        }
    }

    fn writing(&mut self) -> Option<&mut Writer> {
        match self.error {
            None => Some(&mut self.writer),
            Some(_) => None,
        }
    }

    fn begin_object(&mut self) {
        if let Some(writer) = self.writing() {
            self.error = writer.begin_object().err();
        }
    }

    fn end_object(&mut self) {
        if let Some(writer) = self.writing() {
            writer.end_object();
        }
    }

    fn begin_array(&mut self) {
        if let Some(writer) = self.writing() {
            self.error = writer.begin_array().err();
        }
    }

    fn end_array(&mut self) {
        if let Some(writer) = self.writing() {
            writer.end_array();
        }
    }

    fn name(&mut self, name: &str) {
        if let Some(writer) = self.writing() {
            writer.name(name);
        }
    }

    fn value(&mut self, write: impl FnOnce(&mut Writer)) {
        if let Some(writer) = self.writing() {
            write(writer);
        }
    }

    fn f64(&mut self, value: f64) {
        if let Some(writer) = self.writing() {
            self.error = writer.f64(value).err();
        }
    }
}

/// A struct's data as one JSON object, from the writer the build wrote
/// for it: the text a route's data, a dispatch's and a worker's named
/// data go as. A value JSON has not is the handler's mistake.
pub(crate) fn data_json<D>(data: &D, write: fn(&D, &mut Out)) -> Result<String, Refusal> {
    let mut out = Out::new();
    object_write(&mut out, |out| write(data, out));
    match out.error {
        None => Ok(out.writer.finish()),
        Some(error) => Err(Refusal::threw(format!("the data: {error}"))),
    }
}

/// A CALL's data read into its struct by the reader the build wrote for
/// it. Bytes that are not JSON are a CALL this SDK cannot read; JSON
/// that is not the struct is the handler's declaration and its data
/// disagreeing.
pub(crate) fn data_read<D>(
    text: &str,
    read: fn(&mut Object<'_>) -> Result<D, ReadError>,
) -> Result<D, Refusal> {
    let document = json::read(text.as_bytes(), Place::Data)
        .map_err(|error| Refusal::unreadable(format!("the action's data: {error}")))?;
    object(document.root(), read)
        .map_err(|error| Refusal::threw(format!("the action's data, {error}")))
}

mod sealed {
    pub trait Sealed {}

    /// Every field type but an `Option`: `null` is one value, so an
    /// `Option<Option<T>>` would read it two ways.
    #[diagnostic::on_unimplemented(
        message = "a data field cannot be an Option of an Option (`Option<{Self}>`)",
        note = "null is the one value an Option has besides its own; read it one way"
    )]
    pub trait NotOption {}
}

/// A type a data field may be: only the SDK's. Another struct of the
/// project is read and written by the build's own functions for it
/// (`object`, `object_write`).
#[diagnostic::on_unimplemented(
    message = "a data field cannot be `{Self}`",
    note = "a data field is an i64 (or i32, u32, u16, u8), an f64, a bool, a String, an Id, \
            another struct of the project, or an Option, a Vec or a BTreeMap<String, _> of one \
            (not a HashMap: its order is not the same in every run)"
)]
pub trait Field: sealed::Sealed + Sized {
    fn read(value: Value<'_>) -> Result<Self, ReadError>;
    fn write(&self, out: &mut Out);
}

macro_rules! integer_field {
    ($($Integer:ty),*) => {$(
        impl sealed::Sealed for $Integer {}
        impl sealed::NotOption for $Integer {}

        impl Field for $Integer {
            fn read(value: Value<'_>) -> Result<Self, ReadError> {
                let Some(number) = value.number() else {
                    return Err(not_of(value, "an integer"));
                };
                let refused = |why: &str| {
                    Err(ReadError::new("", format!("{} {why}", number.text())))
                };
                let Some(integer) = number.i64() else {
                    if number.is_integer() && number.text() != "-0" {
                        return refused("is out of i64's range");
                    }
                    return refused("is not an integer as JSON writes one (1, not 1.0, 1e0 or -0)");
                };
                <$Integer>::try_from(integer)
                    .or_else(|_| refused(concat!("is out of ", stringify!($Integer), "'s range")))
            }

            fn write(&self, out: &mut Out) {
                out.value(|writer| writer.i64(i64::from(*self)));
            }
        }
    )*};
}

integer_field!(i64, i32, u32, u16, u8);

impl sealed::Sealed for f64 {}
impl sealed::NotOption for f64 {}

/// Any number JSON writes, that an `f64` holds: `1e400` is refused.
impl Field for f64 {
    fn read(value: Value<'_>) -> Result<Self, ReadError> {
        let Some(number) = value.number() else {
            return Err(not_of(value, "a number"));
        };
        let float = number.f64();
        if !float.is_finite() {
            return Err(ReadError::new(
                "",
                format!("{} is out of f64's range", number.text()),
            ));
        }
        Ok(float)
    }

    fn write(&self, out: &mut Out) {
        out.f64(*self);
    }
}

impl sealed::Sealed for bool {}
impl sealed::NotOption for bool {}

impl Field for bool {
    fn read(value: Value<'_>) -> Result<Self, ReadError> {
        value.bool().ok_or_else(|| not_of(value, "a boolean"))
    }

    fn write(&self, out: &mut Out) {
        out.value(|writer| writer.bool(*self));
    }
}

impl sealed::Sealed for String {}
impl sealed::NotOption for String {}

impl Field for String {
    fn read(value: Value<'_>) -> Result<Self, ReadError> {
        if value.kind() != Kind::String {
            return Err(not_of(value, "a string"));
        }
        let Some(text) = value.str() else {
            return Err(ReadError::new(
                "",
                "a string with a lone surrogate, which is no text",
            ));
        };
        Ok(text.to_owned())
    }

    fn write(&self, out: &mut Out) {
        out.value(|writer| writer.string(self));
    }
}

impl sealed::Sealed for Id {}
impl sealed::NotOption for Id {}

/// An id in JSON: a string of 32 lowercase hex digits, not all zero.
impl Field for Id {
    fn read(value: Value<'_>) -> Result<Self, ReadError> {
        let Some(text) = value.str() else {
            return Err(not_of(value, "an id"));
        };
        id_parse(text.as_bytes()).ok_or_else(|| {
            let shown = &text[..text.floor_char_boundary(40)];
            ReadError::new(
                "",
                format!("{shown:?} is not an id (32 lowercase hex digits, not all zero)"),
            )
        })
    }

    fn write(&self, out: &mut Out) {
        out.value(|writer| writer.string(&self.to_string()));
    }
}

impl<T: Field + sealed::NotOption> sealed::Sealed for Option<T> {}

impl<T: Field + sealed::NotOption> Field for Option<T> {
    fn read(value: Value<'_>) -> Result<Self, ReadError> {
        option(value, T::read)
    }

    fn write(&self, out: &mut Out) {
        option_write(out, self, T::write);
    }
}

impl<T: Field> sealed::Sealed for Vec<T> {}
impl<T: Field> sealed::NotOption for Vec<T> {}

impl<T: Field> Field for Vec<T> {
    fn read(value: Value<'_>) -> Result<Self, ReadError> {
        vec(value, T::read)
    }

    fn write(&self, out: &mut Out) {
        vec_write(out, self, T::write);
    }
}

impl<T: Field> sealed::Sealed for BTreeMap<String, T> {}
impl<T: Field> sealed::NotOption for BTreeMap<String, T> {}

impl<T: Field> Field for BTreeMap<String, T> {
    fn read(value: Value<'_>) -> Result<Self, ReadError> {
        map(value, T::read)
    }

    fn write(&self, out: &mut Out) {
        map_write(out, self, T::write);
    }
}

/// The member `name` of a struct's object, as a field of the SDK's type.
pub fn field<T: Field>(object: &mut Object<'_>, name: &str) -> Result<T, ReadError> {
    field_with(object, name, T::read)
}

/// The member `name`, read by `read`: a struct of the project, or a
/// container of one.
pub fn field_with<T>(
    object: &mut Object<'_>,
    name: &str,
    read: impl FnOnce(Value<'_>) -> Result<T, ReadError>,
) -> Result<T, ReadError> {
    let value = object.take(name)?;
    read(value).map_err(|error| error.inside(name))
}

/// A struct of the project, read by the build's reader of its fields.
pub fn object<T>(
    value: Value<'_>,
    read: impl FnOnce(&mut Object<'_>) -> Result<T, ReadError>,
) -> Result<T, ReadError> {
    let mut object = Object::of(value)?;
    let read = read(&mut object)?;
    object.finish()?;
    Ok(read)
}

/// `null`, or a value `read` reads.
pub fn option<T>(
    value: Value<'_>,
    read: impl FnOnce(Value<'_>) -> Result<T, ReadError>,
) -> Result<Option<T>, ReadError> {
    if value.is_null() {
        return Ok(None);
    }
    read(value).map(Some)
}

/// An array of values `read` reads.
pub fn vec<T>(
    value: Value<'_>,
    mut read: impl FnMut(Value<'_>) -> Result<T, ReadError>,
) -> Result<Vec<T>, ReadError> {
    let Some(items) = value.items() else {
        return Err(not_of(value, "an array"));
    };
    let mut list = Vec::with_capacity(items.len());
    for (index, item) in items.enumerate() {
        list.push(read(item).map_err(|error| error.at_index(index))?);
    }
    Ok(list)
}

/// An object of names to values `read` reads, each name once.
pub fn map<T>(
    value: Value<'_>,
    mut read: impl FnMut(Value<'_>) -> Result<T, ReadError>,
) -> Result<BTreeMap<String, T>, ReadError> {
    let Some(members) = value.members() else {
        return Err(not_of(value, "an object"));
    };
    let mut map = BTreeMap::new();
    for (key, item) in members {
        let Some(name) = key.str() else {
            return Err(ReadError::new(
                "",
                "a name with a lone surrogate, which is no text",
            ));
        };
        let read = read(item).map_err(|error| error.inside(name))?;
        if map.insert(name.to_owned(), read).is_some() {
            return Err(ReadError::new(name, "named twice"));
        }
    }
    Ok(map)
}

/// A field of the SDK's type, under `name`.
pub fn field_write<T: Field>(out: &mut Out, name: &str, value: &T) {
    out.name(name);
    value.write(out);
}

/// A field under `name`, written by `write`.
pub fn field_write_with(out: &mut Out, name: &str, write: impl FnOnce(&mut Out)) {
    out.name(name);
    write(out);
}

/// A struct of the project: an object of the fields `write` writes.
pub fn object_write(out: &mut Out, write: impl FnOnce(&mut Out)) {
    out.begin_object();
    write(out);
    out.end_object();
}

pub fn option_write<T>(out: &mut Out, value: &Option<T>, write: impl FnOnce(&T, &mut Out)) {
    match value {
        Some(value) => write(value, out),
        None => out.value(Writer::null),
    }
}

pub fn vec_write<T>(out: &mut Out, values: &[T], mut write: impl FnMut(&T, &mut Out)) {
    out.begin_array();
    for value in values {
        write(value, out);
    }
    out.end_array();
}

pub fn map_write<T>(
    out: &mut Out,
    values: &BTreeMap<String, T>,
    mut write: impl FnMut(&T, &mut Out),
) {
    out.begin_object();
    for (name, value) in values {
        out.name(name);
        write(value, out);
    }
    out.end_object();
}

#[cfg(test)]
mod tests;
