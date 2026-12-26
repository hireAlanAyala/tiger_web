//! JSON, read and written as the server reads it in each place it goes.
//!
//! The server reads JSON in three ways, and each place of the SDK's is
//! one of them (`Place`):
//!
//! - a render's `js` and `signals` items: `item_check` in
//!   `sidecar_answer.zig`, then `json_validate.zig`. Strict UTF-8; no
//!   byte below 0x20, no DEL and no `<` anywhere in the item, so no TAB,
//!   line feed or carriage return between its tokens either; nested at
//!   most `JSON_DEPTH_MAX` deep; an escaped high surrogate followed at
//!   once by an escaped low one, a low one never alone; and the item's
//!   shape (`Shape`).
//! - a dispatch's body and a worker's named data: `json_check.zig`.
//!   RFC 8259 with white space around the value, nested at most
//!   `DATA_DEPTH_MAX` deep, a lone surrogate's escape taken (it is
//!   syntax, and `JSON.stringify` writes one).
//! - a request's body, which the server does not read as JSON: the
//!   route reads it (`req.json()`), as `JSON.parse` reads it in
//!   TypeScript (a lone surrogate's escape taken), nested at most
//!   `JSON_DEPTH_MAX` deep in every SDK.
//!
//! Everywhere: the input is UTF-8 or it is refused; a byte order mark
//! is not white space, so a document that starts with one is refused
//! (a request's body keeps a leading BOM, in every SDK, and such a body
//! is then no JSON, as `JSON.parse` finds it); numbers are
//! RFC 8259's grammar (no leading zero, no bare point, no `NaN`).
//! `packages/vectors/json_vectors.json` holds the server's verdict on
//! each of its documents in each place, and the SDK's tests hold this
//! reader to every one (`tests/json_vectors.rs`).
//!
//! A document read is kept flat (`Document`): its values in the order
//! they are written, each container knowing where it ends. Nothing here
//! recurses, so a document nested 4,096 deep is read, compared, written
//! and dropped in a loop. Members keep their order, and a repeated name
//! is kept: `get` gives the last, as `JSON.parse` and the browser's
//! engine take the last.
//!
//! Numbers are kept as their text, so nothing is lost in a read:
//! integer syntax reads exactly as an `i64` or a `u64`, and any number
//! as the `f64` it rounds to (`Number`). A string that holds a lone
//! surrogate (taken where the server takes it) is no text: `str` gives
//! nothing for it, and it is written back as it was.
//!
//! The writer (`Writer`) writes what the server reads in the place it
//! is made for: no white space, strings escaped as every SDK escapes
//! them in an item (`JSON.stringify`'s escapes, then `<`, U+2028,
//! U+2029 and DEL as `\uXXXX`, the vectors' canonical group), the
//! place's depth, no NaN and no infinity.

use crate::protocol_generated::{FRAME_MAX, JSON_DEPTH_MAX};

mod read;
mod write;

pub use read::read;
pub use write::Writer;

/// The deepest a dispatch's body or a worker's named data may nest:
/// `json_check.zig`'s `depth_max`, which no input of `WORKER_ARGS_MAX`
/// or `WORKER_RESULT_MAX` bytes can reach. Not one of the generated
/// constants (it is that file's, not the protocol's): the vectors hold
/// it (`arrays nested 4096 deep` taken, 4097 refused).
pub const DATA_DEPTH_MAX: usize = 4096;

/// The most bytes read as one document: no JSON a CALL carries, nor a
/// request's body, is longer than a frame.
pub const INPUT_MAX: usize = FRAME_MAX;

const _: () = {
    assert!(JSON_DEPTH_MAX <= DATA_DEPTH_MAX);
    assert!(JSON_DEPTH_MAX >= 2); // A `js` item's values are 2 deep.
    assert!(DATA_DEPTH_MAX.is_multiple_of(64)); // The writer's stack of bits.
    assert!(INPUT_MAX <= u32::MAX as usize); // Offsets in a `Document`.
};

/// Where a document is read or written, which says the rules it is read
/// by: the server's, for that place.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Place {
    /// A render's `js` or `signals` item, of its shape.
    Item(Shape),
    /// A request's body, read by a route.
    Body,
    /// A dispatch's body, a worker's named data, a route's data.
    Data,
}

impl Place {
    /// The deepest a document may nest here, the outermost container
    /// counted: `{}` is 1 deep and `{"a":[1]}` is 2.
    pub const fn depth_max(self) -> usize {
        match self {
            Place::Item(_) | Place::Body => JSON_DEPTH_MAX,
            Place::Data => DATA_DEPTH_MAX,
        }
    }

    /// Whether a surrogate's escape must be half of a pair here.
    const fn surrogates_paired(self) -> bool {
        matches!(self, Place::Item(_))
    }
}

/// What an item must be beyond JSON: `json_validate.zig`'s `Shape`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Shape {
    /// Any value.
    Any,
    /// An object of names to `true`, `false`, a number or a string. A
    /// name may repeat.
    Signals,
    /// An object of exactly two members, `"code"` a string and
    /// `"values"` an object, each once, in either order. A name is
    /// compared as written: `"code"` spelled with an escape is another.
    Js,
}

/// What a value is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Null,
    Bool,
    Number,
    String,
    Array,
    Object,
}

/// Why a document was refused.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refused {
    /// Longer than `INPUT_MAX`.
    Size,
    /// Not UTF-8.
    Utf8,
    /// A byte an item may not hold: below 0x20, DEL or `<`.
    Byte,
    /// Not JSON.
    Syntax,
    /// A surrogate's escape that is not half of a pair, in an item.
    Surrogate,
    /// Nested deeper than the place's `depth_max`.
    Depth,
    /// JSON, not of the item's shape.
    Shape,
}

/// A document refused: why, and the offset of the byte where it was
/// known (the input's length when it ended too soon).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ReadError {
    pub refused: Refused,
    pub offset: usize,
}

impl std::fmt::Display for ReadError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let why = match self.refused {
            Refused::Size => "longer than a frame",
            Refused::Utf8 => "not UTF-8",
            Refused::Byte => "a byte an item may not hold",
            Refused::Syntax => "not JSON",
            Refused::Surrogate => "a surrogate's escape that is not half of a pair",
            Refused::Depth => "nested too deep",
            Refused::Shape => "not of the item's shape",
        };
        write!(formatter, "JSON refused at byte {}: {why}", self.offset)
    }
}

/// A value the writer could not write in its place.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WriteError {
    /// A container past the place's `depth_max`.
    Depth,
    /// NaN or an infinity, which JSON has no number for.
    Float,
    /// A string with a lone surrogate (read from a `Data` or `Body`
    /// document), in an item.
    Surrogate,
}

impl std::fmt::Display for WriteError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(match self {
            WriteError::Depth => "JSON not written: nested too deep for its place",
            WriteError::Float => "JSON not written: NaN or an infinity",
            WriteError::Surrogate => "JSON not written: a lone surrogate in an item",
        })
    }
}

/// Where a string's or a number's text is in a document's pools.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Span {
    start: u32,
    len: u32,
}

impl Span {
    fn range(self) -> std::ops::Range<usize> {
        self.start as usize..(self.start + self.len) as usize
    }
}

/// One value of a document, in the order written. A container is
/// followed by its values (an object's as a name, then its value), and
/// `end` is the index past the last of them.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Node {
    Null,
    True,
    False,
    /// Its text, as written, in `text`.
    Number(Span),
    /// A string, decoded, in `text`.
    Text(Span),
    /// A string that holds a lone surrogate, as UTF-16 code units, in
    /// `units`.
    Units(Span),
    Array {
        end: u32,
        count: u32,
    },
    Object {
        end: u32,
        count: u32,
    },
}

/// A document read: its values flat, in the order written.
#[derive(Clone, Debug)]
pub struct Document {
    nodes: Vec<Node>,
    /// Decoded strings and numbers' text.
    text: String,
    /// The strings that hold a lone surrogate.
    units: Vec<u16>,
}

impl Document {
    /// The document's one value.
    pub fn root(&self) -> Value<'_> {
        assert!(!self.nodes.is_empty());
        Value {
            document: self,
            index: 0,
        }
    }
}

impl PartialEq for Document {
    fn eq(&self, other: &Document) -> bool {
        self.root() == other.root()
    }
}

/// A value of a document.
#[derive(Clone, Copy, Debug)]
pub struct Value<'a> {
    document: &'a Document,
    index: usize,
}

impl<'a> Value<'a> {
    fn node(self) -> Node {
        self.document.nodes[self.index]
    }

    /// The index past this value and all it holds.
    fn end(self) -> usize {
        match self.node() {
            Node::Array { end, .. } | Node::Object { end, .. } => end as usize,
            _ => self.index + 1,
        }
    }

    pub fn kind(self) -> Kind {
        match self.node() {
            Node::Null => Kind::Null,
            Node::True | Node::False => Kind::Bool,
            Node::Number(_) => Kind::Number,
            Node::Text(_) | Node::Units(_) => Kind::String,
            Node::Array { .. } => Kind::Array,
            Node::Object { .. } => Kind::Object,
        }
    }

    pub fn is_null(self) -> bool {
        self.node() == Node::Null
    }

    pub fn bool(self) -> Option<bool> {
        match self.node() {
            Node::True => Some(true),
            Node::False => Some(false),
            _ => None,
        }
    }

    pub fn number(self) -> Option<Number<'a>> {
        match self.node() {
            Node::Number(span) => Some(Number {
                text: &self.document.text[span.range()],
            }),
            _ => None,
        }
    }

    /// A number of integer syntax that an `i64` holds (`Number::i64`).
    pub fn i64(self) -> Option<i64> {
        self.number()?.i64()
    }

    /// A number of integer syntax that a `u64` holds (`Number::u64`).
    pub fn u64(self) -> Option<u64> {
        self.number()?.u64()
    }

    /// Any number, as the `f64` it rounds to (`Number::f64`).
    pub fn f64(self) -> Option<f64> {
        Some(self.number()?.f64())
    }

    /// A string's text; nothing for a string that holds a lone
    /// surrogate, which is no text.
    pub fn str(self) -> Option<&'a str> {
        match self.node() {
            Node::Text(span) => Some(&self.document.text[span.range()]),
            _ => None,
        }
    }

    /// How many values an array holds, or members an object.
    pub fn count(self) -> Option<usize> {
        match self.node() {
            Node::Array { count, .. } | Node::Object { count, .. } => Some(count as usize),
            _ => None,
        }
    }

    /// An array's values, in order.
    pub fn items(self) -> Option<Items<'a>> {
        match self.node() {
            Node::Array { end, count } => Some(Items {
                document: self.document,
                index: self.index + 1,
                end: end as usize,
                left: count as usize,
            }),
            _ => None,
        }
    }

    /// An object's members, in order: each name (a string) and value.
    pub fn members(self) -> Option<Members<'a>> {
        match self.node() {
            Node::Object { end, count } => Some(Members {
                items: Items {
                    document: self.document,
                    index: self.index + 1,
                    end: end as usize,
                    left: 2 * count as usize,
                },
            }),
            _ => None,
        }
    }

    /// The value of an object's member `name`; of the last, when the
    /// name repeats.
    pub fn get(self, name: &str) -> Option<Value<'a>> {
        let mut found = None;
        for (key, value) in self.members()? {
            if key.str() == Some(name) {
                found = Some(value);
            }
        }
        found
    }

    /// The text of an object's member `name` (`get`, then `str`).
    pub fn text(self, name: &str) -> Option<&'a str> {
        self.get(name)?.str()
    }
}

/// Values equal as JSON: the same kinds in the same order, strings by
/// their decoded text (or code units), numbers by their text as
/// written, members in their order. One loop over both, no recursion.
impl PartialEq for Value<'_> {
    fn eq(&self, other: &Value<'_>) -> bool {
        let length = self.end() - self.index;
        if other.end() - other.index != length {
            return false;
        }
        (0..length).all(|offset| {
            let left = Value {
                document: self.document,
                index: self.index + offset,
            };
            let right = Value {
                document: other.document,
                index: other.index + offset,
            };
            node_equal(left, right)
        })
    }
}

/// Two nodes equal, what they hold apart: a container by its count,
/// since the nodes after it are compared too.
fn node_equal(left: Value<'_>, right: Value<'_>) -> bool {
    let (left_document, right_document) = (left.document, right.document);
    match (left.node(), right.node()) {
        (Node::Null, Node::Null) | (Node::True, Node::True) | (Node::False, Node::False) => true,
        (Node::Number(a), Node::Number(b)) | (Node::Text(a), Node::Text(b)) => {
            left_document.text[a.range()] == right_document.text[b.range()]
        }
        (Node::Units(a), Node::Units(b)) => {
            left_document.units[a.range()] == right_document.units[b.range()]
        }
        (Node::Array { count: a, .. }, Node::Array { count: b, .. })
        | (Node::Object { count: a, .. }, Node::Object { count: b, .. }) => a == b,
        _ => false,
    }
}

/// An array's values (`Value::items`).
#[derive(Clone, Debug)]
pub struct Items<'a> {
    document: &'a Document,
    index: usize,
    end: usize,
    left: usize,
}

impl<'a> Iterator for Items<'a> {
    type Item = Value<'a>;

    fn next(&mut self) -> Option<Value<'a>> {
        if self.left == 0 {
            assert!(self.index == self.end);
            return None;
        }
        assert!(self.index < self.end);
        let value = Value {
            document: self.document,
            index: self.index,
        };
        self.index = value.end();
        self.left -= 1;
        Some(value)
    }

    fn size_hint(&self) -> (usize, Option<usize>) {
        (self.left, Some(self.left))
    }
}

impl ExactSizeIterator for Items<'_> {}

/// An object's members (`Value::members`).
#[derive(Clone, Debug)]
pub struct Members<'a> {
    items: Items<'a>,
}

impl<'a> Iterator for Members<'a> {
    type Item = (Value<'a>, Value<'a>);

    fn next(&mut self) -> Option<(Value<'a>, Value<'a>)> {
        let name = self.items.next()?;
        assert!(name.kind() == Kind::String);
        let value = self.items.next().expect("a member's value");
        Some((name, value))
    }

    fn size_hint(&self) -> (usize, Option<usize>) {
        let left = self.items.left / 2;
        (left, Some(left))
    }
}

impl ExactSizeIterator for Members<'_> {}

/// A number, as written: RFC 8259's grammar, checked when it was read.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Number<'a> {
    text: &'a str,
}

impl<'a> Number<'a> {
    pub fn text(self) -> &'a str {
        self.text
    }

    /// Written with no point and no exponent: `1`, `-3`, `0`, `-0`.
    pub fn is_integer(self) -> bool {
        !self.text.contains(['.', 'e', 'E'])
    }

    /// Exactly, when of integer syntax and in an `i64`'s range. `-0` is
    /// not an `i64`: an integer is written `1`, never `1.0`, `1e2` or
    /// `-0`.
    pub fn i64(self) -> Option<i64> {
        if !self.is_integer() || self.text == "-0" {
            return None;
        }
        self.text.parse().ok()
    }

    /// Exactly, when of integer syntax, not negative, and in a `u64`'s
    /// range.
    pub fn u64(self) -> Option<u64> {
        if !self.is_integer() || self.text.starts_with('-') {
            return None;
        }
        self.text.parse().ok()
    }

    /// The `f64` nearest the number, ties to even, as the server's
    /// `std.fmt.parseFloat` and `JSON.parse` round it: `1e400` is an
    /// infinity, `-0` is negative zero. Of any syntax.
    pub fn f64(self) -> f64 {
        self.text
            .parse()
            .expect("RFC 8259's grammar parses as an f64")
    }
}

#[cfg(test)]
mod tests {
    use super::{Kind, Place, Refused, Shape, read};

    #[test]
    fn values_by_kind() {
        let document = read(br#"{"a":[1,-2,3.5e1,"x",true,null],"b":{}}"#, Place::Data).unwrap();
        let root = document.root();
        assert!(root.kind() == Kind::Object && root.count() == Some(2));
        let items: Vec<_> = root.get("a").unwrap().items().unwrap().collect();
        assert!(items.len() == 6);
        assert!(items[0].i64() == Some(1) && items[1].i64() == Some(-2));
        assert!(items[2].i64().is_none() && items[2].f64() == Some(35.0));
        assert!(root.text("a").is_none() && items[3].str() == Some("x"));
        assert!(items[4].bool() == Some(true) && items[5].is_null());
        assert!(root.get("b").unwrap().members().unwrap().len() == 0);
        assert!(root.get("c").is_none() && items[0].get("a").is_none());
    }

    #[test]
    fn numbers_exactly() {
        let document = read(
            b"[9223372036854775807,-9223372036854775808,18446744073709551615,\
              18446744073709551616,-0,0,1e400,1.0,9007199254740993]",
            Place::Data,
        )
        .unwrap();
        let items: Vec<_> = document.root().items().unwrap().collect();
        assert!(items[0].i64() == Some(i64::MAX) && items[1].i64() == Some(i64::MIN));
        assert!(items[2].i64().is_none() && items[2].u64() == Some(u64::MAX));
        assert!(items[3].u64().is_none() && items[3].number().unwrap().is_integer());
        assert!(items[4].i64().is_none() && items[4].u64().is_none());
        assert!(items[4].f64().unwrap().is_sign_negative());
        assert!(items[5].i64() == Some(0) && items[5].u64() == Some(0));
        assert!(items[6].f64() == Some(f64::INFINITY));
        assert!(items[7].i64().is_none() && !items[7].number().unwrap().is_integer());
        // Past 2^53, exact as an integer, rounded as a float.
        assert!(items[8].i64() == Some(9_007_199_254_740_993));
        assert!(items[8].f64() == Some(9_007_199_254_740_992.0));
    }

    #[test]
    fn a_repeated_name_gives_the_last() {
        let document = read(br#"{"a":1,"b":2,"a":3}"#, Place::Body).unwrap();
        assert!(document.root().get("a").unwrap().i64() == Some(3));
        assert!(document.root().members().unwrap().len() == 3);
    }

    #[test]
    fn a_lone_surrogate_is_no_text() {
        let document = read(br#"{"a":"x\ud83dy","\ude00":1}"#, Place::Data).unwrap();
        let root = document.root();
        assert!(root.get("a").unwrap().kind() == Kind::String);
        assert!(root.text("a").is_none());
        assert!(
            root.members()
                .unwrap()
                .all(|(name, _)| name.str() != Some("\u{fffd}"))
        );
        let refused = read(br#"{"a":"x\ud83dy"}"#, Place::Item(Shape::Any)).unwrap_err();
        assert!(refused.refused == Refused::Surrogate && refused.offset == 7);
    }

    #[test]
    fn equal_as_json() {
        let a = read(br#" {"a" : ["\u0041", 1.50, {}]} "#, Place::Data).unwrap();
        let b = read(br#"{"a":["A",1.50,{}]}"#, Place::Data).unwrap();
        let c = read(br#"{"a":["A",1.5,{}]}"#, Place::Data).unwrap();
        let d = read(br#"{"a":["A",1.50,[]]}"#, Place::Data).unwrap();
        assert!(a == b && b != c && b != d);
    }
}
