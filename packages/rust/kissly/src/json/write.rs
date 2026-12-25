//! The writer: JSON the server's reader for its place takes, one value
//! at a time, with no white space. A misuse of it (a member's value
//! without its name, a close of the wrong kind, a second document) is
//! the SDK's own bug and panics; what depends on the values written (a
//! depth, a float, a lone surrogate) is an error, and leaves the writer
//! as it was.

use std::fmt::Write as _;

use super::{DATA_DEPTH_MAX, Node, Number, Place, Value, WriteError};

/// Writes one document for `place`.
#[derive(Clone, Debug)]
pub struct Writer {
    out: String,
    place: Place,
    /// A bit per open container, set for an object.
    objects: [u64; DATA_DEPTH_MAX / 64],
    depth: usize,
    next: Next,
}

/// What the writer takes next.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Next {
    /// The document's value.
    Document,
    /// A container's first value, or an object's first name.
    First,
    /// After a value in a container: the next, or the close.
    After,
    /// A member's value, after its name.
    Member,
    /// The document's value is written.
    Done,
}

impl Writer {
    pub fn new(place: Place) -> Writer {
        Writer {
            out: String::new(),
            place,
            objects: [0; DATA_DEPTH_MAX / 64],
            depth: 0,
            next: Next::Document,
        }
    }

    /// The document, whole.
    #[track_caller]
    pub fn finish(self) -> String {
        assert!(
            self.next == Next::Done,
            "JSON writer: the document is not whole"
        );
        assert!(self.depth == 0);
        self.out
    }

    fn top_is_object(&self) -> bool {
        assert!(self.depth > 0);
        let level = self.depth - 1;
        self.objects[level / 64] & (1 << (level % 64)) != 0
    }

    /// Where a value begins: its comma, when one goes before it.
    #[track_caller]
    fn value_begin(&mut self) {
        match self.next {
            Next::Document | Next::Member => {}
            Next::First | Next::After => {
                assert!(
                    !self.top_is_object(),
                    "JSON writer: a member's value before its name"
                );
                if self.next == Next::After {
                    self.out.push(',');
                }
            }
            Next::Done => panic!("JSON writer: a value after the document's"),
        }
    }

    fn value_end(&mut self) {
        self.next = if self.depth == 0 {
            Next::Done
        } else {
            Next::After
        };
    }

    #[track_caller]
    pub fn null(&mut self) {
        self.value_begin();
        self.out.push_str("null");
        self.value_end();
    }

    #[track_caller]
    pub fn bool(&mut self, value: bool) {
        self.value_begin();
        self.out.push_str(if value { "true" } else { "false" });
        self.value_end();
    }

    #[track_caller]
    pub fn i64(&mut self, value: i64) {
        self.value_begin();
        write!(self.out, "{value}").expect("a String takes it");
        self.value_end();
    }

    #[track_caller]
    pub fn u64(&mut self, value: u64) {
        self.value_begin();
        write!(self.out, "{value}").expect("a String takes it");
        self.value_end();
    }

    /// The shortest text that reads back as `value`, never of integer
    /// syntax (`1.0`, `1e16`, `-0.0`), so that it reads as a float in
    /// every SDK. NaN and the infinities have no JSON.
    #[track_caller]
    pub fn f64(&mut self, value: f64) -> Result<(), WriteError> {
        if !value.is_finite() {
            return Err(WriteError::Float);
        }
        self.value_begin();
        let start = self.out.len();
        write!(self.out, "{value:?}").expect("a String takes it");
        let written = &self.out[start..];
        assert!(
            written.contains(['.', 'e']),
            "an f64 written as an integer: {written}"
        );
        assert!(written.parse::<f64>().map(f64::to_bits) == Ok(value.to_bits()));
        self.value_end();
        Ok(())
    }

    /// A number read from a document, as it was written.
    #[track_caller]
    pub fn number(&mut self, value: Number<'_>) {
        self.value_begin();
        self.out.push_str(value.text());
        self.value_end();
    }

    #[track_caller]
    pub fn string(&mut self, value: &str) {
        self.value_begin();
        string_write(&mut self.out, value);
        self.value_end();
    }

    /// An object's member's name: its value comes next.
    #[track_caller]
    pub fn name(&mut self, name: &str) {
        self.name_begin();
        string_write(&mut self.out, name);
        self.name_end();
    }

    #[track_caller]
    fn name_begin(&mut self) {
        assert!(
            matches!(self.next, Next::First | Next::After) && self.top_is_object(),
            "JSON writer: a name outside an object, or two in a row"
        );
        if self.next == Next::After {
            self.out.push(',');
        }
    }

    fn name_end(&mut self) {
        self.out.push(':');
        self.next = Next::Member;
    }

    #[track_caller]
    pub fn begin_object(&mut self) -> Result<(), WriteError> {
        self.begin(true)
    }

    #[track_caller]
    pub fn begin_array(&mut self) -> Result<(), WriteError> {
        self.begin(false)
    }

    #[track_caller]
    fn begin(&mut self, object: bool) -> Result<(), WriteError> {
        if self.depth == self.place.depth_max() {
            return Err(WriteError::Depth);
        }
        self.value_begin();
        let (word, bit) = (self.depth / 64, 1 << (self.depth % 64));
        if object {
            self.objects[word] |= bit;
        } else {
            self.objects[word] &= !bit;
        }
        self.depth += 1;
        self.out.push(if object { '{' } else { '[' });
        self.next = Next::First;
        Ok(())
    }

    #[track_caller]
    pub fn end_object(&mut self) {
        self.end(true);
    }

    #[track_caller]
    pub fn end_array(&mut self) {
        self.end(false);
    }

    #[track_caller]
    fn end(&mut self, object: bool) {
        assert!(
            self.depth > 0 && self.top_is_object() == object,
            "JSON writer: a close of no container, or of another kind"
        );
        assert!(
            matches!(self.next, Next::First | Next::After),
            "JSON writer: a close after a member's name"
        );
        self.depth -= 1;
        self.out.push(if object { '}' } else { ']' });
        self.value_end();
    }

    /// A value read from a document, whole: everything it holds, in
    /// order, numbers as they were written. Checked first, so that an
    /// error writes nothing: too deep for the place where it goes, or,
    /// in an item, a string that holds a lone surrogate.
    #[track_caller]
    pub fn value(&mut self, value: Value<'_>) -> Result<(), WriteError> {
        assert!(
            self.next != Next::Done,
            "JSON writer: a value after the document's"
        );
        assert!(
            !(matches!(self.next, Next::First | Next::After) && self.top_is_object()),
            "JSON writer: a member's value before its name"
        );
        let (depth, units) = depth_and_units(value);
        if self.depth + depth > self.place.depth_max() {
            return Err(WriteError::Depth);
        }
        if units && self.place.surrogates_paired() {
            return Err(WriteError::Surrogate);
        }
        let document = value.document;
        let end = value.end();
        // The open containers' ends, innermost last.
        let mut ends: Vec<usize> = Vec::with_capacity(depth);
        for index in value.index..end {
            self.closes(&mut ends, index);
            let at = Value { document, index };
            let name = matches!(self.next, Next::First | Next::After) && self.top_is_object();
            match at.node() {
                Node::Null => self.null(),
                Node::True => self.bool(true),
                Node::False => self.bool(false),
                Node::Number(_) => self.number(at.number().expect("a number")),
                Node::Text(_) if name => self.name(at.str().expect("text")),
                Node::Text(_) => self.string(at.str().expect("text")),
                Node::Units(span) if name => {
                    self.name_begin();
                    units_write(&mut self.out, &document.units[span.range()]);
                    self.name_end();
                }
                Node::Units(span) => {
                    self.value_begin();
                    units_write(&mut self.out, &document.units[span.range()]);
                    self.value_end();
                }
                Node::Array { end, .. } | Node::Object { end, .. } => {
                    let object = matches!(at.node(), Node::Object { .. });
                    self.begin(object).expect("its depth was checked");
                    ends.push(end as usize);
                }
            }
        }
        self.closes(&mut ends, end);
        assert!(ends.is_empty());
        Ok(())
    }

    /// The containers that end before node `index`, closed.
    fn closes(&mut self, ends: &mut Vec<usize>, index: usize) {
        while let Some(&end) = ends.last() {
            assert!(end >= index);
            if end > index {
                return;
            }
            ends.pop();
            let object = self.top_is_object();
            self.end(object);
        }
    }
}

/// How deep `value` nests (a scalar 0, `[]` 1), and whether a string
/// in it holds a lone surrogate.
fn depth_and_units(value: Value<'_>) -> (usize, bool) {
    let mut ends: Vec<usize> = Vec::new();
    let (mut depth, mut units) = (0, false);
    for index in value.index..value.end() {
        while ends.last().is_some_and(|&end| end <= index) {
            ends.pop();
        }
        match value.document.nodes[index] {
            Node::Array { end, .. } | Node::Object { end, .. } => {
                ends.push(end as usize);
                depth = depth.max(ends.len());
            }
            Node::Units(_) => units = true,
            _ => {}
        }
    }
    (depth, units)
}

/// A string as every SDK writes it in an item (the vectors' canonical
/// group, `json_canonical_write` in `wire_vectors.zig`): `"` and `\`
/// escaped, the control bytes `\b \f \n \r \t` by name and the rest as
/// `\u00XX`, then `<`, DEL, U+2028 and U+2029 as `\uXXXX`, lowercase.
/// Everything else as it is. Taken in every place.
fn string_write(out: &mut String, value: &str) {
    out.push('"');
    for character in value.chars() {
        char_write(out, character);
    }
    out.push('"');
}

fn char_write(out: &mut String, character: char) {
    match character {
        '"' => out.push_str("\\\""),
        '\\' => out.push_str("\\\\"),
        '\u{8}' => out.push_str("\\b"),
        '\u{c}' => out.push_str("\\f"),
        '\n' => out.push_str("\\n"),
        '\r' => out.push_str("\\r"),
        '\t' => out.push_str("\\t"),
        '\u{0}'..='\u{1f}' | '<' | '\u{7f}' | '\u{2028}' | '\u{2029}' => {
            write!(out, "\\u{:04x}", u32::from(character)).expect("a String takes it");
        }
        _ => out.push(character),
    }
}

/// A string of code units with a lone surrogate, as it was read: each
/// pair as its character, each lone surrogate as its escape.
fn units_write(out: &mut String, units: &[u16]) {
    out.push('"');
    for decoded in char::decode_utf16(units.iter().copied()) {
        match decoded {
            Ok(character) => char_write(out, character),
            Err(lone) => {
                write!(out, "\\u{:04x}", lone.unpaired_surrogate()).expect("a String takes it");
            }
        }
    }
    out.push('"');
}

#[cfg(test)]
mod tests {
    use super::super::{Place, Shape, WriteError, read};
    use super::Writer;

    #[test]
    fn a_document_by_its_parts() {
        let mut writer = Writer::new(Place::Item(Shape::Js));
        writer.begin_object().unwrap();
        writer.name("code");
        writer.string("f(v)</script>");
        writer.name("values");
        writer.begin_object().unwrap();
        writer.name("v");
        writer.begin_array().unwrap();
        writer.i64(-1);
        writer.u64(u64::MAX);
        writer.f64(0.5).unwrap();
        writer.bool(false);
        writer.null();
        writer.end_array();
        writer.end_object();
        writer.end_object();
        let written = writer.finish();
        let expected = concat!(
            r#"{"code":"f(v)\u003c/script>","#,
            r#""values":{"v":[-1,18446744073709551615,0.5,false,null]}}"#,
        );
        assert!(written == expected);
        assert!(read(written.as_bytes(), Place::Item(Shape::Js)).is_ok());
    }

    #[test]
    fn floats_never_as_integers() {
        for (value, text) in [
            (1.0, "1.0"),
            (-0.0, "-0.0"),
            (1e16, "1e16"),
            (1e-7, "1e-7"),
            (f64::MAX, "1.7976931348623157e308"),
            (5e-324, "5e-324"),
        ] {
            let mut writer = Writer::new(Place::Data);
            writer.f64(value).unwrap();
            assert!(writer.finish() == text);
        }
        let mut writer = Writer::new(Place::Data);
        for value in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
            assert!(writer.f64(value) == Err(WriteError::Float));
        }
        writer.null();
        assert!(writer.finish() == "null");
    }

    #[test]
    fn depth_by_place() {
        let mut writer = Writer::new(Place::Body);
        for _ in 0..Place::Body.depth_max() {
            writer.begin_array().unwrap();
        }
        assert!(writer.begin_object() == Err(WriteError::Depth));
        let document = read(b"[[]]", Place::Data).unwrap();
        assert!(writer.value(document.root()) == Err(WriteError::Depth));
        for _ in 0..Place::Body.depth_max() {
            writer.end_array();
        }
        assert!(writer.finish().len() == 2 * Place::Body.depth_max());
    }

    #[test]
    fn a_lone_surrogate_back_as_it_was() {
        let document = read(br#"{"\ud83d":"a\uDE00\ud83d\ude00<"}"#, Place::Data).unwrap();
        let mut writer = Writer::new(Place::Data);
        writer.value(document.root()).unwrap();
        assert!(writer.finish() == r#"{"\ud83d":"a\ude00😀\u003c"}"#);
        let mut writer = Writer::new(Place::Item(Shape::Any));
        assert!(writer.value(document.root()) == Err(WriteError::Surrogate));
    }

    #[test]
    #[should_panic(expected = "a member's value before its name")]
    fn a_value_without_its_name() {
        let mut writer = Writer::new(Place::Data);
        writer.begin_object().unwrap();
        writer.null();
    }

    #[test]
    #[should_panic(expected = "a close of no container, or of another kind")]
    fn a_close_of_another_kind() {
        let mut writer = Writer::new(Place::Data);
        writer.begin_object().unwrap();
        writer.end_array();
    }
}
