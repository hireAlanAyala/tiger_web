//! A statement's parameters, as the wire carries them: a type tag, then
//! its bytes (`protocol.zig`, `write_value`): an integer as 8 bytes
//! little-endian, a float as its 8 bytes little-endian, text and a blob
//! as a u16 big-endian length and the bytes, NULL as the tag alone
//! (`packages/vectors/param_vectors.json`).
//!
//! A developer gives them with `params![a, b]`, each through `ToValue`:
//! borrowed, so a field behind `ctx` is not moved. A list is one
//! parameter, its JSON text (`list`), read with `json_each(?1)`.

use std::borrow::Cow;

use crate::failure::Refusal;
use crate::id::Id;
use crate::json::{Place, Writer};
use crate::protocol_generated::{CELL_VALUE_MAX, SQL_MAX, TypeTag};

/// The most parameters one statement takes: its count is one byte on
/// the wire (`parameters_max` in `protocol.zig`, `maxInt(u8)`).
pub const PARAMETERS_MAX: usize = u8::MAX as usize;

const _: () = {
    // A text or blob's length is a u16, and the limit is all it says.
    assert!(CELL_VALUE_MAX == u16::MAX as usize);
    assert!(SQL_MAX <= u16::MAX as usize);
};

/// One parameter.
#[derive(Clone, Debug, PartialEq)]
pub enum Value<'a> {
    Null,
    Integer(i64),
    Float(f64),
    Text(Cow<'a, str>),
    Blob(Cow<'a, [u8]>),
}

impl Value<'_> {
    /// The same value, owning its bytes: what a recorded statement keeps
    /// past the call that gave it.
    pub fn into_owned(self) -> Value<'static> {
        match self {
            Value::Null => Value::Null,
            Value::Integer(value) => Value::Integer(value),
            Value::Float(value) => Value::Float(value),
            Value::Text(text) => Value::Text(Cow::Owned(text.into_owned())),
            Value::Blob(blob) => Value::Blob(Cow::Owned(blob.into_owned())),
        }
    }

    /// Its bytes on the wire, its tag counted.
    pub fn encoded_len(&self) -> usize {
        match self {
            Value::Null => 1,
            Value::Integer(_) | Value::Float(_) => 1 + 8,
            Value::Text(text) => 1 + 2 + text.len(),
            Value::Blob(blob) => 1 + 2 + blob.len(),
        }
    }

    /// Appends its tag and bytes to `out`. The value was checked where
    /// its statement was made (`statement_check`).
    pub fn encode(&self, out: &mut Vec<u8>) {
        match self {
            Value::Null => out.push(TypeTag::Null as u8),
            Value::Integer(value) => {
                out.push(TypeTag::Integer as u8);
                out.extend_from_slice(&value.to_le_bytes());
            }
            Value::Float(value) => {
                assert!(!value.is_nan());
                out.push(TypeTag::Float as u8);
                out.extend_from_slice(&value.to_bits().to_le_bytes());
            }
            Value::Text(text) => bytes_encode(out, TypeTag::Text, text.as_bytes()),
            Value::Blob(blob) => bytes_encode(out, TypeTag::Blob, blob),
        }
    }
}

fn bytes_encode(out: &mut Vec<u8>, tag: TypeTag, bytes: &[u8]) {
    let len = u16::try_from(bytes.len()).expect("checked where the statement was made");
    out.push(tag as u8);
    out.extend_from_slice(&len.to_be_bytes());
    out.extend_from_slice(bytes);
}

/// What a statement's parameter can be given from. Only the SDK
/// implements it, on the types that become a parameter exactly: no
/// conversion that can lose (`bool`, `u64`, `usize`) is written for the
/// developer.
///
/// ```
/// let title = String::from("a");
/// let parameters = kissly::params![1i64, title, Some(2u8), None::<&str>];
/// assert!(parameters.len() == 4);
/// ```
///
/// ```compile_fail
/// let parameters = kissly::params![true]; // `i64::from(true)` is the developer's.
/// ```
///
/// ```compile_fail
/// let parameters = kissly::params![1u64]; // Past `i64::MAX` it would wrap.
/// ```
#[diagnostic::on_unimplemented(
    message = "a statement's parameter cannot be `{Self}`",
    note = "a parameter is an i64 (or i32, i16, i8, u32, u16, u8), an f64, a str, a String, \
            bytes ([u8], Vec<u8>), an Id, or an Option of one"
)]
pub trait ToValue: sealed::Sealed {
    fn to_value(&self) -> Value<'_>;
}

mod sealed {
    pub trait Sealed {}
}

macro_rules! integer_to_value {
    ($($Integer:ty),*) => {$(
        impl sealed::Sealed for $Integer {}

        impl ToValue for $Integer {
            fn to_value(&self) -> Value<'_> {
                Value::Integer(i64::from(*self))
            }
        }
    )*};
}

integer_to_value!(i64, i32, i16, i8, u32, u16, u8);

impl sealed::Sealed for f64 {}

impl ToValue for f64 {
    fn to_value(&self) -> Value<'_> {
        Value::Float(*self)
    }
}

impl sealed::Sealed for str {}

impl ToValue for str {
    fn to_value(&self) -> Value<'_> {
        Value::Text(Cow::Borrowed(self))
    }
}

impl sealed::Sealed for String {}

impl ToValue for String {
    fn to_value(&self) -> Value<'_> {
        Value::Text(Cow::Borrowed(self))
    }
}

impl sealed::Sealed for [u8] {}

impl ToValue for [u8] {
    fn to_value(&self) -> Value<'_> {
        Value::Blob(Cow::Borrowed(self))
    }
}

impl sealed::Sealed for Vec<u8> {}

impl ToValue for Vec<u8> {
    fn to_value(&self) -> Value<'_> {
        Value::Blob(Cow::Borrowed(self))
    }
}

impl sealed::Sealed for Id {}

/// An id is text in SQL: 32 lowercase hex digits.
impl ToValue for Id {
    fn to_value(&self) -> Value<'_> {
        Value::Text(Cow::Owned(self.to_string()))
    }
}

impl<T: ToValue> sealed::Sealed for Option<T> {}

impl<T: ToValue> ToValue for Option<T> {
    fn to_value(&self) -> Value<'_> {
        match self {
            Some(value) => value.to_value(),
            None => Value::Null,
        }
    }
}

impl<T: ToValue + ?Sized> sealed::Sealed for &T {}

impl<T: ToValue + ?Sized> ToValue for &T {
    fn to_value(&self) -> Value<'_> {
        (**self).to_value()
    }
}

impl sealed::Sealed for Value<'_> {}

/// A value is its own parameter: a `list`'s.
impl ToValue for Value<'_> {
    fn to_value(&self) -> Value<'_> {
        match self {
            Value::Text(text) => Value::Text(Cow::Borrowed(text)),
            Value::Blob(blob) => Value::Blob(Cow::Borrowed(blob)),
            Value::Null => Value::Null,
            Value::Integer(value) => Value::Integer(*value),
            Value::Float(value) => Value::Float(*value),
        }
    }
}

/// A statement's parameters: `params![a, b]` is `&[a.to_value(),
/// b.to_value()]`, each borrowed.
#[macro_export]
macro_rules! params {
    ($($value:expr),* $(,)?) => {
        &[$($crate::value::ToValue::to_value(&$value)),*] as &[$crate::value::Value<'_>]
    };
}

/// A list as one parameter: the JSON array of its values, as text, for
/// `json_each(?1)` (`param_vectors.json`, `lists`). An integer is a JSON
/// integer, a float the shortest text that reads back as it and never
/// of integer syntax, text a string, NULL `null`. A blob has no JSON,
/// nor do NaN and the infinities: refused.
pub fn list<T: ToValue>(values: &[T]) -> Result<Value<'static>, Refusal> {
    let mut writer = Writer::new(Place::Data);
    writer.begin_array().expect("an array is one deep");
    for (index, value) in values.iter().enumerate() {
        match value.to_value() {
            Value::Null => writer.null(),
            Value::Integer(integer) => writer.i64(integer),
            Value::Float(float) => writer.f64(float).map_err(|_| {
                Refusal::threw(format!(
                    "list: element {index} is {float}, which JSON has not"
                ))
            })?,
            Value::Text(text) => writer.string(&text),
            Value::Blob(_) => {
                return Err(Refusal::threw(format!(
                    "list: element {index} is a blob, which JSON has not"
                )));
            }
        }
    }
    writer.end_array();
    Ok(Value::Text(Cow::Owned(writer.finish())))
}

/// Why SQL and its parameters cannot be sent as a statement, or none:
/// SQL of 1 to `SQL_MAX` bytes, at most `PARAMETERS_MAX` parameters, text
/// and blobs of at most `CELL_VALUE_MAX` bytes (each a `limit`), and no
/// NaN, which SQLite stores as NULL (refused as the handler's mistake).
pub fn statement_check(sql: &str, parameters: &[Value<'_>]) -> Result<(), Refusal> {
    if sql.is_empty() || sql.len() > SQL_MAX {
        return Err(Refusal::limit(format!(
            "the SQL is {} bytes; it is 1 to {SQL_MAX} (sql_max)",
            sql.len()
        )));
    }
    if parameters.len() > PARAMETERS_MAX {
        return Err(Refusal::limit(format!(
            "{} parameters; the most is {PARAMETERS_MAX} (parameters_max)",
            parameters.len()
        )));
    }
    for (index, parameter) in parameters.iter().enumerate() {
        let size = match parameter {
            Value::Text(text) => text.len(),
            Value::Blob(blob) => blob.len(),
            Value::Float(float) if float.is_nan() => {
                return Err(Refusal::threw(format!(
                    "?{} is NaN, which SQLite would store as NULL; give None if empty is meant",
                    index + 1
                )));
            }
            Value::Null | Value::Integer(_) | Value::Float(_) => 0,
        };
        if size > CELL_VALUE_MAX {
            return Err(Refusal::limit(format!(
                "?{} is {size} bytes; the most is {CELL_VALUE_MAX} (cell_value_max)",
                index + 1
            )));
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::{PARAMETERS_MAX, ToValue, Value, list, statement_check};
    use crate::Id;
    use crate::protocol_generated::{CELL_VALUE_MAX, FailureClass, SQL_MAX};

    fn encoded(value: &Value<'_>) -> Vec<u8> {
        let mut out = Vec::new();
        value.encode(&mut out);
        assert!(out.len() == value.encoded_len());
        out
    }

    #[test]
    fn every_type() {
        assert!(encoded(&7u8.to_value()) == [1, 7, 0, 0, 0, 0, 0, 0, 0]);
        assert!(encoded(&(-1i32).to_value()) == [1, 255, 255, 255, 255, 255, 255, 255, 255]);
        assert!(encoded(&"ab".to_value()) == [3, 0, 2, b'a', b'b']);
        assert!(encoded(&vec![9u8].to_value()) == [4, 0, 1, 9]);
        assert!(encoded(&None::<i64>.to_value()) == [5]);
        let id = Id::new(0xab).unwrap();
        let text = encoded(&id.to_value());
        assert!(text[..3] == [3, 0, 32]);
        assert!(text[3..] == *b"000000000000000000000000000000ab");
        // As a call is given them: the values live to the statement's end.
        let third =
            |parameters: &[Value<'_>]| (parameters.len(), parameters[2].clone().into_owned());
        let (count, value) = third(crate::params![1i64, "x", Some(2.5f64), &id]);
        assert!(count == 4);
        assert!(value == Value::Float(2.5));
        assert!(crate::params![].is_empty());
    }

    #[test]
    fn lists() {
        let ids = [Id::new(1).unwrap(), Id::new(2).unwrap()];
        let Value::Text(text) = list(&ids).unwrap() else {
            panic!("a list is text")
        };
        assert!(
            text == "[\"00000000000000000000000000000001\",\"00000000000000000000000000000002\"]"
        );
        assert!(list::<i64>(&[]).unwrap() == Value::Text("[]".into()));
        let floats = list(&[1.0f64, -0.0, 1e300]).unwrap();
        assert!(floats == Value::Text("[1.0,-0.0,1e300]".into()));
        assert!(list(&[f64::NAN]).unwrap_err().class == FailureClass::Threw);
        assert!(list(&[vec![1u8]]).unwrap_err().class == FailureClass::Threw);
    }

    #[test]
    fn statements_at_and_past_their_limits() {
        let sql = "x".repeat(SQL_MAX);
        assert!(statement_check(&sql, &[]).is_ok());
        let over = statement_check(&format!("{sql}x"), &[]).unwrap_err();
        assert!(over.class == FailureClass::Limit);
        assert!(over.text.contains("sql_max"));
        assert!(statement_check("", &[]).unwrap_err().class == FailureClass::Limit);

        let many = vec![Value::Null; PARAMETERS_MAX];
        assert!(statement_check("SELECT 1", &many).is_ok());
        let more = vec![Value::Null; PARAMETERS_MAX + 1];
        let refusal = statement_check("SELECT 1", &more).unwrap_err();
        assert!(refusal.class == FailureClass::Limit);
        assert!(refusal.text.contains("parameters_max"));

        let text = "t".repeat(CELL_VALUE_MAX);
        assert!(statement_check("SELECT ?1", crate::params![text]).is_ok());
        let longer = format!("{text}t");
        let refusal = statement_check("SELECT ?1", crate::params![longer]).unwrap_err();
        assert!(refusal.class == FailureClass::Limit);
        assert!(refusal.text.contains("cell_value_max"));
        let blob = vec![0u8; CELL_VALUE_MAX + 1];
        let refusal = statement_check("SELECT ?1", crate::params![blob]).unwrap_err();
        assert!(refusal.class == FailureClass::Limit);

        let refusal = statement_check("SELECT ?1, ?2", crate::params![1, f64::NAN]).unwrap_err();
        assert!(refusal.class == FailureClass::Threw);
        assert!(refusal.text.starts_with("?2 is NaN"));
        let infinite = statement_check("SELECT ?1", crate::params![f64::INFINITY]);
        assert!(infinite.is_ok()); // SQLite stores it, and gives it back.
    }
}
