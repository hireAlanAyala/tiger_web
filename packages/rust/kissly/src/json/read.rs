//! The reader: one pass, no recursion, its states those of
//! `json_check.zig`'s `valid`, its strings and numbers those of
//! `json_validate.zig` (which `json_check.zig`'s agree with but on a
//! lone surrogate's escape), its shapes those of `json_validate.zig`'s
//! `Scan`. The open containers are a stack of at most the place's
//! `depth_max`; each pass but two consumes a byte, so the work is
//! bounded by the input's length.

use super::{Document, INPUT_MAX, Kind, Node, Place, ReadError, Refused, Shape, Span};

/// The document `bytes` hold, read by the server's rules for `place`;
/// or why it is refused.
pub fn read(bytes: &[u8], place: Place) -> Result<Document, ReadError> {
    if bytes.len() > INPUT_MAX {
        return Err(ReadError {
            refused: Refused::Size,
            offset: INPUT_MAX,
        });
    }
    let source = std::str::from_utf8(bytes).map_err(|error| ReadError {
        refused: Refused::Utf8,
        offset: error.valid_up_to(),
    })?;
    // `item_check`: an item's bytes, every one, before it is read.
    if matches!(place, Place::Item(_))
        && let Some(offset) = bytes.iter().position(|&byte| byte_refused_in_item(byte))
    {
        return Err(ReadError {
            refused: Refused::Byte,
            offset,
        });
    }
    let mut reader = Reader {
        source,
        bytes,
        at: 0,
        place,
        open: Vec::new(),
        member: Member::Other,
        code_seen: false,
        values_seen: false,
        document: Document {
            nodes: Vec::new(),
            text: String::new(),
            units: Vec::new(),
        },
    };
    reader.run()?;
    assert!(reader.open.is_empty());
    assert!(reader.at == bytes.len());
    assert!(!reader.document.nodes.is_empty());
    Ok(reader.document)
}

/// What `item_check` refuses in a `js` or `signals` item: a control
/// byte, DEL, `<`.
const fn byte_refused_in_item(byte: u8) -> bool {
    byte < 0x20 || byte == 0x7f || byte == b'<'
}

/// What the reader expects next.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Expect {
    /// A value: the document's, an array's, or a member's after its
    /// colon.
    Value,
    /// After `[`: a value, or `]`.
    ValueOrArrayEnd,
    /// After `{`: a name, or `}`.
    NameOrObjectEnd,
    /// After a `,` in an object.
    Name,
    /// A value has ended.
    AfterValue,
}

/// A member of a `js` item's object, by its name.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Member {
    Code,
    Values,
    Other,
}

struct Reader<'a> {
    source: &'a str,
    bytes: &'a [u8],
    at: usize,
    place: Place,
    /// The open containers, by the index of their node.
    open: Vec<u32>,
    /// For a `js` item: the member of the outermost object whose value
    /// is next, and the two seen.
    member: Member,
    code_seen: bool,
    values_seen: bool,
    document: Document,
}

impl Reader<'_> {
    fn run(&mut self) -> Result<(), ReadError> {
        let mut expect = Expect::Value;
        self.space();
        // Every pass consumes a byte, but the one that passes from
        // `NameOrObjectEnd` to `Name` and the last.
        for _ in 0..2 * self.bytes.len() + 2 {
            assert!(self.at <= self.bytes.len());
            expect = match expect {
                Expect::Value => self.value()?,
                Expect::ValueOrArrayEnd if self.peek() == Some(b']') => self.close()?,
                Expect::ValueOrArrayEnd => self.value()?,
                Expect::NameOrObjectEnd if self.peek() == Some(b'}') => self.close()?,
                Expect::NameOrObjectEnd => Expect::Name,
                Expect::Name => self.name()?,
                Expect::AfterValue if self.open.is_empty() => {
                    return if self.at == self.bytes.len() {
                        Ok(())
                    } else {
                        Err(self.refuse(Refused::Syntax))
                    };
                }
                Expect::AfterValue => self.comma_or_close()?,
            };
            self.space();
        }
        unreachable!("a pass of the reader that consumed nothing");
    }

    fn refuse(&self, refused: Refused) -> ReadError {
        ReadError {
            refused,
            offset: self.at,
        }
    }

    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.at).copied()
    }

    fn space(&mut self) {
        while matches!(self.peek(), Some(b' ' | b'\t' | b'\n' | b'\r')) {
            self.at += 1;
        }
    }

    fn push(&mut self, node: Node) {
        assert!(self.document.nodes.len() < INPUT_MAX);
        self.document.nodes.push(node);
    }

    /// The value at `at`: a scalar read whole, or a container opened.
    fn value(&mut self) -> Result<Expect, ReadError> {
        let kind = match self.peek() {
            Some(b'{') => Kind::Object,
            Some(b'[') => Kind::Array,
            Some(b'"') => Kind::String,
            Some(b'-' | b'0'..=b'9') => Kind::Number,
            Some(b't' | b'f') => Kind::Bool,
            Some(b'n') => Kind::Null,
            _ => return Err(self.refuse(Refused::Syntax)),
        };
        if !self.shape_allows(kind) {
            return Err(self.refuse(Refused::Shape));
        }
        if let Some(&parent) = self.open.last() {
            match &mut self.document.nodes[parent as usize] {
                Node::Array { count, .. } | Node::Object { count, .. } => *count += 1,
                _ => unreachable!("an open container's node"),
            }
        }
        match kind {
            Kind::Object | Kind::Array => return self.open(kind),
            Kind::String => {
                let node = self.string()?;
                self.push(node);
            }
            Kind::Number => self.number()?,
            Kind::Bool | Kind::Null => self.literal()?,
        }
        Ok(Expect::AfterValue)
    }

    fn open(&mut self, kind: Kind) -> Result<Expect, ReadError> {
        if self.open.len() == self.place.depth_max() {
            return Err(self.refuse(Refused::Depth));
        }
        let index = u32::try_from(self.document.nodes.len()).expect("nodes within INPUT_MAX");
        self.open.push(index);
        self.at += 1;
        if kind == Kind::Object {
            self.push(Node::Object { end: 0, count: 0 });
            Ok(Expect::NameOrObjectEnd)
        } else {
            self.push(Node::Array { end: 0, count: 0 });
            Ok(Expect::ValueOrArrayEnd)
        }
    }

    /// The `}` or `]` at `at`, which closes the innermost container:
    /// the caller has checked that it is of its kind. A `js` item's
    /// object closes with both its members.
    fn close(&mut self) -> Result<Expect, ReadError> {
        let index = *self.open.last().expect("a container open");
        let end = u32::try_from(self.document.nodes.len()).expect("nodes within INPUT_MAX");
        let object = match &mut self.document.nodes[index as usize] {
            Node::Array { end: at, .. } => {
                *at = end;
                false
            }
            Node::Object { end: at, .. } => {
                *at = end;
                true
            }
            _ => unreachable!("an open container's node"),
        };
        assert!(self.peek() == Some(if object { b'}' } else { b']' }));
        let js_object = object && self.open.len() == 1 && self.place == Place::Item(Shape::Js);
        if js_object && !(self.code_seen && self.values_seen) {
            return Err(self.refuse(Refused::Shape));
        }
        self.open.pop();
        self.at += 1;
        Ok(Expect::AfterValue)
    }

    fn top_is_object(&self) -> bool {
        let index = *self.open.last().expect("a container open");
        matches!(self.document.nodes[index as usize], Node::Object { .. })
    }

    fn comma_or_close(&mut self) -> Result<Expect, ReadError> {
        let object = self.top_is_object();
        match self.peek() {
            Some(b',') => {
                self.at += 1;
                Ok(if object { Expect::Name } else { Expect::Value })
            }
            Some(b'}') if object => self.close(),
            Some(b']') if !object => self.close(),
            _ => Err(self.refuse(Refused::Syntax)),
        }
    }

    /// A member's name and its colon: `at` is where its quote should be.
    fn name(&mut self) -> Result<Expect, ReadError> {
        assert!(self.top_is_object());
        if self.peek() != Some(b'"') {
            return Err(self.refuse(Refused::Syntax));
        }
        let start = self.at;
        let node = self.string()?;
        if self.open.len() == 1 && self.place == Place::Item(Shape::Js) {
            // Compared as written: a name with an escape is none of the two.
            self.member = match &self.bytes[start + 1..self.at - 1] {
                b"code" if !self.code_seen => Member::Code,
                b"values" if !self.values_seen => Member::Values,
                _ => {
                    return Err(ReadError {
                        refused: Refused::Shape,
                        offset: start,
                    });
                }
            };
            self.code_seen |= self.member == Member::Code;
            self.values_seen |= self.member == Member::Values;
        }
        self.push(node);
        self.space();
        if self.peek() != Some(b':') {
            return Err(self.refuse(Refused::Syntax));
        }
        self.at += 1;
        Ok(Expect::Value)
    }

    /// Whether an item's shape allows a value of `kind` where the
    /// reader is (`json_validate.zig`, `shape_allows`).
    fn shape_allows(&self, kind: Kind) -> bool {
        let Place::Item(shape) = self.place else {
            return true;
        };
        let depth = self.open.len();
        match shape {
            Shape::Any => true,
            // The document itself: an object for both shapes.
            _ if depth == 0 => kind == Kind::Object,
            // Inside a `js` item's values: any JSON.
            Shape::Js if depth > 1 => true,
            Shape::Js => match self.member {
                Member::Code => kind == Kind::String,
                Member::Values => kind == Kind::Object,
                Member::Other => unreachable!("refused at its name"),
            },
            Shape::Signals => {
                // A signals item opens no container past its first.
                assert!(depth == 1);
                matches!(kind, Kind::String | Kind::Number | Kind::Bool)
            }
        }
    }

    fn literal(&mut self) -> Result<(), ReadError> {
        let (word, node): (&[u8], Node) = match self.peek() {
            Some(b't') => (b"true", Node::True),
            Some(b'f') => (b"false", Node::False),
            Some(b'n') => (b"null", Node::Null),
            _ => unreachable!("a literal's first byte"),
        };
        if !self.bytes[self.at..].starts_with(word) {
            return Err(self.refuse(Refused::Syntax));
        }
        self.at += word.len();
        self.push(node);
        Ok(())
    }

    /// `-? (0 | [1-9][0-9]*) (. [0-9]+)? ([eE] [+-]? [0-9]+)?`, kept as
    /// written.
    fn number(&mut self) -> Result<(), ReadError> {
        let start = self.at;
        if self.peek() == Some(b'-') {
            self.at += 1;
        }
        match self.peek() {
            Some(b'0') => self.at += 1,
            Some(b'1'..=b'9') => assert!(self.digits()),
            _ => return Err(self.refuse(Refused::Syntax)),
        }
        if self.peek() == Some(b'.') {
            self.at += 1;
            if !self.digits() {
                return Err(self.refuse(Refused::Syntax));
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            self.at += 1;
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.at += 1;
            }
            if !self.digits() {
                return Err(self.refuse(Refused::Syntax));
            }
        }
        let span = self.text_push(start);
        self.push(Node::Number(span));
        Ok(())
    }

    /// Past the digits at `at`: whether there was one.
    fn digits(&mut self) -> bool {
        let start = self.at;
        while matches!(self.peek(), Some(b'0'..=b'9')) {
            self.at += 1;
        }
        self.at > start
    }

    /// The source from `start` to `at`, onto the text.
    fn text_push(&mut self, start: usize) -> Span {
        let text_start = self.document.text.len();
        self.document.text.push_str(&self.source[start..self.at]);
        span(text_start, self.document.text.len())
    }

    /// The string whose quote is at `at`, decoded: its node.
    fn string(&mut self) -> Result<Node, ReadError> {
        assert!(self.peek() == Some(b'"'));
        self.at += 1;
        let text_start = self.document.text.len();
        // Where its code units start, once it holds a lone surrogate.
        let mut units_start: Option<usize> = None;
        loop {
            let run_start = self.at;
            while matches!(self.peek(), Some(byte) if byte >= 0x20 && byte != b'"' && byte != b'\\')
            {
                self.at += 1;
            }
            // Cut at ASCII bytes, so on a character's bounds.
            let run = &self.source[run_start..self.at];
            match units_start {
                Some(_) => self.document.units.extend(run.encode_utf16()),
                None => self.document.text.push_str(run),
            }
            match self.peek() {
                Some(b'"') => break,
                Some(b'\\') => self.escape(text_start, &mut units_start)?,
                // A control byte, or the end.
                _ => return Err(self.refuse(Refused::Syntax)),
            }
        }
        self.at += 1;
        Ok(match units_start {
            Some(start) => Node::Units(span(start, self.document.units.len())),
            None => Node::Text(span(text_start, self.document.text.len())),
        })
    }

    /// The escape whose backslash is at `at`, onto the string that
    /// started at `text_start`.
    fn escape(
        &mut self,
        text_start: usize,
        units_start: &mut Option<usize>,
    ) -> Result<(), ReadError> {
        let decoded = match self.bytes.get(self.at + 1) {
            Some(b'"') => '"',
            Some(b'\\') => '\\',
            Some(b'/') => '/',
            Some(b'b') => '\u{8}',
            Some(b'f') => '\u{c}',
            Some(b'n') => '\n',
            Some(b'r') => '\r',
            Some(b't') => '\t',
            Some(b'u') => return self.escape_unit(text_start, units_start),
            _ => return Err(self.refuse(Refused::Syntax)),
        };
        self.at += 2;
        self.char_push(decoded, units_start.is_some());
        Ok(())
    }

    fn char_push(&mut self, decoded: char, in_units: bool) {
        if in_units {
            let mut buffer = [0u16; 2];
            self.document
                .units
                .extend_from_slice(decoded.encode_utf16(&mut buffer));
        } else {
            self.document.text.push(decoded);
        }
    }

    /// A `\uXXXX` at `at`; a high surrogate's takes the low one's after
    /// it. A surrogate's that is not half of a pair is refused in an
    /// item, and elsewhere turns the string into code units.
    fn escape_unit(
        &mut self,
        text_start: usize,
        units_start: &mut Option<usize>,
    ) -> Result<(), ReadError> {
        let escape_at = self.at;
        let unit = self.hex4(self.at + 2)?;
        self.at += 6;
        if !(0xd800..0xe000).contains(&unit) {
            let decoded = char::from_u32(u32::from(unit)).expect("not a surrogate");
            self.char_push(decoded, units_start.is_some());
            return Ok(());
        }
        if unit < 0xdc00 && self.bytes[self.at..].starts_with(b"\\u") {
            let low = self.hex4(self.at + 2)?;
            if (0xdc00..0xe000).contains(&low) {
                self.at += 6;
                let code = 0x10000 + ((u32::from(unit) - 0xd800) << 10) + (u32::from(low) - 0xdc00);
                let decoded = char::from_u32(code).expect("a surrogate pair's");
                self.char_push(decoded, units_start.is_some());
                return Ok(());
            }
        }
        if self.place.surrogates_paired() {
            return Err(ReadError {
                refused: Refused::Surrogate,
                offset: escape_at,
            });
        }
        if units_start.is_none() {
            // What was decoded so far moves to the code units.
            let start = self.document.units.len();
            let decoded: Vec<u16> = self.document.text[text_start..].encode_utf16().collect();
            self.document.units.extend(decoded);
            self.document.text.truncate(text_start);
            *units_start = Some(start);
        }
        self.document.units.push(unit);
        Ok(())
    }

    fn hex4(&self, start: usize) -> Result<u16, ReadError> {
        let digits = self.bytes.get(start..start + 4).ok_or(ReadError {
            refused: Refused::Syntax,
            offset: self.bytes.len(),
        })?;
        let mut unit: u16 = 0;
        for (index, &digit) in digits.iter().enumerate() {
            let value = (digit as char).to_digit(16).ok_or(ReadError {
                refused: Refused::Syntax,
                offset: start + index,
            })?;
            unit = (unit << 4) | u16::try_from(value).expect("a hex digit");
        }
        Ok(unit)
    }
}

fn span(start: usize, end: usize) -> Span {
    assert!(start <= end);
    Span {
        start: u32::try_from(start).expect("within INPUT_MAX"),
        len: u32::try_from(end - start).expect("within INPUT_MAX"),
    }
}

#[cfg(test)]
mod tests {
    use super::super::{Place, Refused, Shape};
    use super::read;

    fn refused(bytes: &[u8], place: Place) -> (Refused, usize) {
        let error = read(bytes, place).unwrap_err();
        (error.refused, error.offset)
    }

    #[test]
    fn refusals_say_where() {
        assert!(refused(b"", Place::Data) == (Refused::Syntax, 0));
        assert!(refused(b"[1,]", Place::Data) == (Refused::Syntax, 3));
        assert!(refused(b"{\"a\":1 x", Place::Data) == (Refused::Syntax, 7));
        assert!(refused(b"\"\xff\"", Place::Data) == (Refused::Utf8, 1));
        assert!(refused(b"\xef\xbb\xbf{}", Place::Body) == (Refused::Syntax, 0));
        assert!(refused(b"{\"a\":\"<\"}", Place::Item(Shape::Any)) == (Refused::Byte, 6));
        assert!(refused(b"{\"a\":\n1}", Place::Item(Shape::Signals)) == (Refused::Byte, 5));
        assert!(refused(b"{\"a\":null}", Place::Item(Shape::Signals)) == (Refused::Shape, 5));
        assert!(refused(b"[]", Place::Item(Shape::Js)) == (Refused::Shape, 0));
        assert!(refused(b"\"\\u12g4\"", Place::Data) == (Refused::Syntax, 5));
        assert!(refused(b"\"\\u12", Place::Data) == (Refused::Syntax, 5));
        let big = vec![b' '; super::INPUT_MAX + 1];
        assert!(refused(&big, Place::Data).0 == Refused::Size);
    }

    #[test]
    fn a_space_is_white_space_in_an_item() {
        assert!(read(b" {\"a\" : 1 } ", Place::Item(Shape::Signals)).is_ok());
    }

    #[test]
    fn depth_by_place() {
        for place in [Place::Item(Shape::Any), Place::Body, Place::Data] {
            let depth = place.depth_max();
            let most = format!("{}{}", "[".repeat(depth), "]".repeat(depth));
            let past = format!("[{most}]");
            assert!(read(most.as_bytes(), place).is_ok());
            assert!(refused(past.as_bytes(), place) == (Refused::Depth, depth));
        }
    }

    #[test]
    fn surrogates() {
        let pair = read(br#""\ud83d\ude00""#, Place::Item(Shape::Any)).unwrap();
        assert!(pair.root().str() == Some("\u{1f600}"));
        // A high one alone, then a pair: the code units JSON.parse reads.
        let document = read(br#""a\ud83d\ud83d\ude00\u00e9""#, Place::Body).unwrap();
        assert!(document.root().str().is_none());
        assert!(document.units == [0x61, 0xd83d, 0xd83d, 0xde00, 0xe9]);
        assert!(document.text.is_empty());
        for lone in [
            &br#""\ude00""#[..],
            br#""\ud83d""#,
            br#""\ud83dx""#,
            br#""\ud83d\u0041""#,
        ] {
            assert!(refused(lone, Place::Item(Shape::Any)) == (Refused::Surrogate, 1));
            assert!(read(lone, Place::Data).unwrap().root().str().is_none());
        }
    }
}
