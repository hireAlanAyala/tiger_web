//! A JSON reader for the vector tests alone: the committed files of
//! `packages/vectors/`, which the server's own code writes. Not the SDK's
//! reader, which is bounded and checks what a handler is given; this one
//! trusts its input as far as the tests do, and stops at anything it does
//! not expect. Numbers are kept as their text, so that a u64 or a u128 is
//! read exactly.

use std::fs;

#[derive(Debug, Clone, PartialEq)]
pub enum Json {
    Null,
    Bool(bool),
    Number(String),
    String(String),
    Array(Vec<Json>),
    /// Members in the file's order.
    Object(Vec<(String, Json)>),
}

/// How deep the vector files nest: far below this.
const DEPTH_MAX: usize = 32;

/// The vector file `name`, from `packages/vectors/`.
pub fn vector(name: &str) -> Json {
    let path = format!("{}/../../vectors/{name}", env!("CARGO_MANIFEST_DIR"));
    let text = fs::read_to_string(&path).unwrap_or_else(|error| panic!("{path}: {error}"));
    parse(&text)
}

pub fn parse(text: &str) -> Json {
    let mut reader = Reader {
        bytes: text.as_bytes(),
        at: 0,
    };
    let value = reader.value(0);
    reader.space();
    assert!(
        reader.at == reader.bytes.len(),
        "JSON: text after the value"
    );
    value
}

impl Json {
    /// The member `key` of an object.
    pub fn get(&self, key: &str) -> &Json {
        match self {
            Json::Object(members) => members
                .iter()
                .find(|(name, _)| name == key)
                .map(|(_, value)| value)
                .unwrap_or_else(|| panic!("JSON: no member {key}")),
            _ => panic!("JSON: not an object, looking for {key}"),
        }
    }

    pub fn has(&self, key: &str) -> bool {
        match self {
            Json::Object(members) => members.iter().any(|(name, _)| name == key),
            _ => false,
        }
    }

    pub fn members(&self) -> &[(String, Json)] {
        match self {
            Json::Object(members) => members,
            _ => panic!("JSON: not an object"),
        }
    }

    pub fn items(&self) -> &[Json] {
        match self {
            Json::Array(items) => items,
            _ => panic!("JSON: not an array"),
        }
    }

    pub fn str(&self) -> &str {
        match self {
            Json::String(text) => text,
            _ => panic!("JSON: not a string: {self:?}"),
        }
    }

    /// A whole number, written as a number or, past 2^53, as a decimal
    /// string (as `frames.json` and `transport_vectors.json` write 64
    /// bits).
    pub fn u128(&self) -> u128 {
        match self {
            Json::Number(text) | Json::String(text) => text
                .parse()
                .unwrap_or_else(|_| panic!("JSON: not a whole number: {text}")),
            _ => panic!("JSON: not a number: {self:?}"),
        }
    }

    pub fn u64(&self) -> u64 {
        u64::try_from(self.u128()).expect("a u64")
    }

    pub fn usize(&self) -> usize {
        usize::try_from(self.u128()).expect("a usize")
    }

    /// Bytes written as hex.
    pub fn hex(&self) -> Vec<u8> {
        hex(self.str())
    }
}

pub fn hex(text: &str) -> Vec<u8> {
    assert!(text.len().is_multiple_of(2), "hex of odd length");
    (0..text.len())
        .step_by(2)
        .map(|at| u8::from_str_radix(&text[at..at + 2], 16).expect("hex"))
        .collect()
}

struct Reader<'a> {
    bytes: &'a [u8],
    at: usize,
}

impl Reader<'_> {
    fn space(&mut self) {
        while self.at < self.bytes.len() && b" \t\n\r".contains(&self.bytes[self.at]) {
            self.at += 1;
        }
    }

    fn take(&mut self, expected: u8) {
        self.space();
        assert!(
            self.bytes.get(self.at) == Some(&expected),
            "JSON: expected {} at byte {}",
            expected as char,
            self.at
        );
        self.at += 1;
    }

    fn peek(&mut self) -> u8 {
        self.space();
        *self.bytes.get(self.at).expect("JSON: ends early")
    }

    fn value(&mut self, depth: usize) -> Json {
        assert!(depth < DEPTH_MAX, "JSON: too deep");
        match self.peek() {
            b'{' => self.object(depth),
            b'[' => self.array(depth),
            b'"' => Json::String(self.string()),
            b't' => self.word("true", Json::Bool(true)),
            b'f' => self.word("false", Json::Bool(false)),
            b'n' => self.word("null", Json::Null),
            _ => self.number(),
        }
    }

    fn word(&mut self, word: &str, value: Json) -> Json {
        assert!(
            self.bytes[self.at..].starts_with(word.as_bytes()),
            "JSON: bad word"
        );
        self.at += word.len();
        value
    }

    fn object(&mut self, depth: usize) -> Json {
        self.take(b'{');
        let mut members = Vec::new();
        if self.peek() == b'}' {
            self.at += 1;
            return Json::Object(members);
        }
        loop {
            self.space();
            let key = self.string();
            self.take(b':');
            members.push((key, self.value(depth + 1)));
            if self.peek() == b',' {
                self.at += 1;
            } else {
                self.take(b'}');
                return Json::Object(members);
            }
        }
    }

    fn array(&mut self, depth: usize) -> Json {
        self.take(b'[');
        let mut items = Vec::new();
        if self.peek() == b']' {
            self.at += 1;
            return Json::Array(items);
        }
        loop {
            items.push(self.value(depth + 1));
            if self.peek() == b',' {
                self.at += 1;
            } else {
                self.take(b']');
                return Json::Array(items);
            }
        }
    }

    fn number(&mut self) -> Json {
        let start = self.at;
        while self.at < self.bytes.len() && b"+-0123456789.eE".contains(&self.bytes[self.at]) {
            self.at += 1;
        }
        assert!(self.at > start, "JSON: unexpected byte at {start}");
        Json::Number(String::from_utf8(self.bytes[start..self.at].to_vec()).unwrap())
    }

    fn string(&mut self) -> String {
        self.take(b'"');
        let mut out = String::new();
        loop {
            let start = self.at;
            while !matches!(self.bytes[self.at], b'"' | b'\\') {
                assert!(
                    self.bytes[self.at] >= 0x20,
                    "JSON: control byte in a string"
                );
                self.at += 1;
            }
            out.push_str(std::str::from_utf8(&self.bytes[start..self.at]).expect("UTF-8"));
            let byte = self.bytes[self.at];
            self.at += 1;
            if byte == b'"' {
                return out;
            }
            self.escape(&mut out);
        }
    }

    fn escape(&mut self, out: &mut String) {
        let byte = self.bytes[self.at];
        self.at += 1;
        match byte {
            b'"' => out.push('"'),
            b'\\' => out.push('\\'),
            b'/' => out.push('/'),
            b'b' => out.push('\u{8}'),
            b'f' => out.push('\u{c}'),
            b'n' => out.push('\n'),
            b'r' => out.push('\r'),
            b't' => out.push('\t'),
            b'u' => {
                let first = self.unit();
                let code = if (0xd800..0xdc00).contains(&first) {
                    assert!(
                        self.bytes[self.at..].starts_with(b"\\u"),
                        "JSON: lone surrogate"
                    );
                    self.at += 2;
                    let second = self.unit();
                    assert!((0xdc00..0xe000).contains(&second), "JSON: lone surrogate");
                    0x10000 + ((first - 0xd800) << 10) + (second - 0xdc00)
                } else {
                    first
                };
                out.push(char::from_u32(code).expect("JSON: lone surrogate"));
            }
            _ => panic!("JSON: bad escape at byte {}", self.at),
        }
    }

    fn unit(&mut self) -> u32 {
        let text = std::str::from_utf8(&self.bytes[self.at..self.at + 4]).expect("hex");
        self.at += 4;
        u32::from_str_radix(text, 16).expect("JSON: bad \\u escape")
    }
}

#[test]
fn reads_what_the_vectors_hold() {
    let value = parse(r#" {"a": [1, -2, 3.5e1, "x\u00e9\ud83d\ude00\n", true, null], "b": {}} "#);
    let items = value.get("a").items();
    assert!(items[0] == Json::Number("1".into()));
    assert!(items[2] == Json::Number("3.5e1".into()));
    assert!(items[3].str() == "xé😀\n");
    assert!(items[4] == Json::Bool(true) && items[5] == Json::Null);
    assert!(value.get("b").members().is_empty());
    assert!(parse(r#""18446744073709551615""#).u64() == u64::MAX);
}
