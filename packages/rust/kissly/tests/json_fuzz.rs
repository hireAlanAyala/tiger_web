//! The SDK's JSON reader and writer against each other, a model, and a
//! second reader, from a seeded PRNG: a failure names its seed, and
//! `KISSLY_JSON_FUZZ_SEED=<seed>` runs that seed alone
//! (`KISSLY_JSON_FUZZ_RUNS` sets how many seeds run from it otherwise).
//!
//! - Trees: a value of a model's (every kind, strings of the characters
//!   each reader treats apart, floats of any bits, depths across 16),
//!   written for each place, read there, and compared with the model;
//!   where it cannot be written (too deep) or read (not of an item's
//!   shape), the model says so too.
//! - Bytes: documents written and taken from the vectors, changed a few
//!   bytes at a time, read in every place: a place's verdict is a
//!   reference reader's (RFC 8259 by recursive descent, written here
//!   apart from the SDK's), an item takes nothing that data refuses,
//!   and whatever is taken writes and reads back as itself.
//!
//! The server's own verdicts are the vectors' (`tests/json_vectors.rs`,
//! 512 of them made by the server's PRNG); this holds the SDK's reader
//! to them at the edges they do not reach.

mod json;

use kissly::json::{Place, Shape, Value, WriteError, Writer, read};

/// SplitMix64: small, and enough to pick bytes from.
struct Prng(u64);

impl Prng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    }

    fn below(&mut self, n: usize) -> usize {
        assert!(n > 0);
        usize::try_from(self.next() % n as u64).expect("below n")
    }

    fn chance(&mut self, one_in: usize) -> bool {
        self.below(one_in) == 0
    }

    fn pick<'a, T>(&mut self, items: &'a [T]) -> &'a T {
        &items[self.below(items.len())]
    }
}

fn seeds() -> Vec<u64> {
    let variable = |name: &str| {
        std::env::var(name)
            .ok()
            .map(|text| text.parse().expect(name))
    };
    if let Some(seed) = variable("KISSLY_JSON_FUZZ_SEED") {
        return vec![seed];
    }
    let runs = variable("KISSLY_JSON_FUZZ_RUNS").unwrap_or(1_000);
    (0..runs).map(|run| 0x6b69_7373_6c79 + run).collect()
}

#[derive(Clone, Debug)]
enum Model {
    Null,
    Bool(bool),
    Int(i64),
    UInt(u64),
    Float(f64),
    Text(String),
    Array(Vec<Model>),
    Object(Vec<(String, Model)>),
}

/// Characters each reader or the writer treats apart.
const CHARACTERS: [char; 22] = [
    'a',
    'Z',
    '0',
    ' ',
    '"',
    '\\',
    '/',
    '<',
    '>',
    '\u{0}',
    '\u{8}',
    '\t',
    '\n',
    '\u{1f}',
    '\u{7f}',
    '\u{80}',
    '\u{e9}',
    '\u{2028}',
    '\u{2029}',
    '\u{feff}',
    '\u{1f600}',
    '\u{10ffff}',
];

fn text(prng: &mut Prng) -> String {
    let length = prng.below(6);
    (0..length).map(|_| *prng.pick(&CHARACTERS)).collect()
}

fn float(prng: &mut Prng) -> f64 {
    let interesting = [
        0.0,
        -0.0,
        1.0,
        0.1,
        1e16,
        1e-7,
        f64::MAX,
        f64::MIN_POSITIVE,
        5e-324,
        9_007_199_254_740_993.0,
    ];
    if prng.chance(2) {
        return *prng.pick(&interesting);
    }
    loop {
        let value = f64::from_bits(prng.next());
        if value.is_finite() {
            return value;
        }
    }
}

fn scalar(prng: &mut Prng) -> Model {
    match prng.below(7) {
        0 => Model::Null,
        1 => Model::Bool(prng.chance(2)),
        2 => Model::Int(*prng.pick(&[0, 1, -1, i64::MIN, i64::MAX, 9_007_199_254_740_993])),
        3 => Model::Int(prng.next() as i64),
        4 => Model::UInt(prng.next() | (1 << 63)),
        5 => Model::Float(float(prng)),
        _ => Model::Text(text(prng)),
    }
}

/// A value at most `depth` deep; `budget` bounds its size.
fn model(prng: &mut Prng, depth: usize, budget: &mut usize) -> Model {
    if depth == 0 || *budget == 0 || prng.chance(3) {
        return scalar(prng);
    }
    *budget -= 1;
    let count = prng.below(4);
    if prng.chance(2) {
        Model::Array((0..count).map(|_| model(prng, depth - 1, budget)).collect())
    } else {
        let names = ["code", "values", "a", "", "\u{e9}<"];
        let member = |prng: &mut Prng, budget: &mut usize| {
            (
                prng.pick(&names).to_string(),
                model(prng, depth - 1, budget),
            )
        };
        Model::Object((0..count).map(|_| member(prng, budget)).collect())
    }
}

/// A `js` item, or one changed a little from it.
fn js_model(prng: &mut Prng) -> Model {
    let mut budget = 8;
    let values = match model(prng, 15, &mut budget) {
        object @ Model::Object(_) => object,
        other => Model::Object(vec![("v".to_string(), other)]),
    };
    let mut members = vec![
        ("code".to_string(), Model::Text(text(prng))),
        ("values".to_string(), values),
    ];
    match prng.below(6) {
        0 => members.reverse(),
        1 => members.push(("code".to_string(), Model::Text(String::new()))),
        2 => members[0].1 = scalar(prng),
        3 => members.truncate(1),
        _ => {}
    }
    Model::Object(members)
}

fn depth(model: &Model) -> usize {
    match model {
        Model::Array(items) => 1 + items.iter().map(depth).max().unwrap_or(0),
        Model::Object(members) => {
            1 + members
                .iter()
                .map(|(_, value)| depth(value))
                .max()
                .unwrap_or(0)
        }
        _ => 0,
    }
}

fn write(writer: &mut Writer, model: &Model) -> Result<(), WriteError> {
    match model {
        Model::Null => writer.null(),
        Model::Bool(value) => writer.bool(*value),
        Model::Int(value) => writer.i64(*value),
        Model::UInt(value) => writer.u64(*value),
        Model::Float(value) => writer.f64(*value)?,
        Model::Text(value) => writer.string(value),
        Model::Array(items) => {
            writer.begin_array()?;
            for item in items {
                write(writer, item)?;
            }
            writer.end_array();
        }
        Model::Object(members) => {
            writer.begin_object()?;
            for (name, value) in members {
                writer.name(name);
                write(writer, value)?;
            }
            writer.end_object();
        }
    }
    Ok(())
}

/// Whether `value`, read, is `model`.
fn same(value: Value<'_>, model: &Model) -> bool {
    match model {
        Model::Null => value.is_null(),
        Model::Bool(expected) => value.bool() == Some(*expected),
        Model::Int(expected) => {
            value.i64() == Some(*expected)
                && (*expected < 0 || value.u64() == u64::try_from(*expected).ok())
        }
        Model::UInt(expected) => value.u64() == Some(*expected) && value.i64().is_none(),
        Model::Float(expected) => value.number().is_some_and(|number| {
            !number.is_integer() && number.f64().to_bits() == expected.to_bits()
        }),
        Model::Text(expected) => value.str() == Some(expected.as_str()),
        Model::Array(items) => value.items().is_some_and(|read| {
            read.len() == items.len() && read.zip(items).all(|(v, m)| same(v, m))
        }),
        Model::Object(members) => value.members().is_some_and(|read| {
            read.len() == members.len()
                && read.zip(members).all(|((name, v), (expected, m))| {
                    name.str() == Some(expected.as_str()) && same(v, m)
                })
        }),
    }
}

/// Whether the model is of an item's shape (`json_validate.zig`'s).
fn shaped(model: &Model, shape: Shape) -> bool {
    let Model::Object(members) = model else {
        return shape == Shape::Any;
    };
    let scalar = |value: &Model| {
        matches!(
            value,
            Model::Bool(_) | Model::Int(_) | Model::UInt(_) | Model::Float(_) | Model::Text(_)
        )
    };
    match shape {
        Shape::Any => true,
        Shape::Signals => members.iter().all(|(_, value)| scalar(value)),
        Shape::Js => {
            let named =
                |name: &str| members.iter().filter(|(member, _)| member == name).count() == 1;
            members.len() == 2
                && named("code")
                && named("values")
                && members.iter().all(|(name, value)| match name.as_str() {
                    "code" => matches!(value, Model::Text(_)),
                    _ => matches!(value, Model::Object(_)),
                })
        }
    }
}

const PLACES: [Place; 5] = [
    Place::Item(Shape::Any),
    Place::Item(Shape::Signals),
    Place::Item(Shape::Js),
    Place::Body,
    Place::Data,
];

fn tree_check(seed: u64, model: &Model) -> Vec<String> {
    let mut written_all = Vec::new();
    for place in PLACES {
        let mut writer = Writer::new(place);
        let result = write(&mut writer, model);
        if depth(model) > place.depth_max() {
            assert!(
                result == Err(WriteError::Depth),
                "{seed}: {place:?}: {model:?}"
            );
            continue;
        }
        result.expect("written within its depth");
        let written = writer.finish();
        let read = read(written.as_bytes(), place);
        let Place::Item(shape) = place else {
            let document =
                read.unwrap_or_else(|error| panic!("{seed}: {place:?}: {error}: {written}"));
            assert!(same(document.root(), model), "{seed}: {place:?}: {written}");
            written_all.push(written);
            continue;
        };
        match read {
            Ok(document) => {
                assert!(shaped(model, shape), "{seed}: {place:?} took {written}");
                assert!(same(document.root(), model), "{seed}: {place:?}: {written}");
            }
            Err(error) => assert!(
                !shaped(model, shape),
                "{seed}: {place:?}: {error}: {written}"
            ),
        }
        written_all.push(written);
    }
    // One writer for every place: the same bytes.
    assert!(
        written_all.windows(2).all(|pair| pair[0] == pair[1]),
        "{seed}"
    );
    written_all
}

#[test]
fn trees_written_and_read() {
    let mut items = 0;
    for seed in seeds() {
        let mut prng = Prng(seed);
        let model = if prng.chance(4) {
            js_model(&mut prng)
        } else {
            let mut budget = 24;
            {
                let depth = 1 + prng.below(19);
                model(&mut prng, depth, &mut budget)
            }
        };
        if !tree_check(seed, &model).is_empty() && depth(&model) <= 16 {
            items += 1;
        }
    }
    assert!(items > 0);
}

/// Pieces to change a document with: of JSON, and what some reader
/// refuses.
const PIECES: [&[u8]; 28] = [
    b"{",
    b"}",
    b"[",
    b"]",
    b"\"",
    b",",
    b":",
    b" ",
    b"\t",
    b"\n",
    b"\\",
    b"\\u",
    b"\\ud83d",
    b"\\ude00",
    b"\\u0041",
    b"<",
    b"\x7f",
    b"\x01",
    b"0",
    b"-",
    b".",
    b"e",
    b"-0",
    b"null",
    b"\xe2\x80\xa8",
    b"\xef\xbb\xbf",
    b"\xc3",
    b"\xff",
];

fn mutate(prng: &mut Prng, bytes: &mut Vec<u8>) {
    for _ in 0..1 + prng.below(3) {
        let at = prng.below(bytes.len() + 1);
        match prng.below(3) {
            0 => {
                let piece = prng.pick(&PIECES);
                bytes.splice(at..at, piece.iter().copied());
            }
            1 if at < bytes.len() => {
                bytes.remove(at);
            }
            _ if at < bytes.len() => bytes[at] = prng.pick(&PIECES)[0],
            _ => {}
        }
    }
}

#[test]
fn bytes_read_in_every_place() {
    let vectors = json::vector("json_vectors.json");
    let mut corpus: Vec<Vec<u8>> = vectors
        .get("documents")
        .items()
        .into_iter()
        .filter(|document| document.has("hex"))
        .map(|document| document.get("hex").hex())
        .collect();
    let mut taken = 0;
    for seed in seeds() {
        let mut prng = Prng(seed);
        let mut budget = 12;
        corpus.extend(
            tree_check(seed, &{
                let depth = 1 + prng.below(17);
                model(&mut prng, depth, &mut budget)
            })
            .pop()
            .map(String::into_bytes),
        );
        let mut bytes = prng.pick(&corpus).clone();
        mutate(&mut prng, &mut bytes);
        taken += usize::from(bytes_check(seed, &bytes));
    }
    assert!(taken > 0);
}

/// Each place's verdict on `bytes`: whether data took it.
fn bytes_check(seed: u64, bytes: &[u8]) -> bool {
    let data = read(bytes, Place::Data);
    for place in PLACES {
        let read = read(bytes, place);
        let reference = reference::valid(bytes, place);
        if let Place::Item(Shape::Signals | Shape::Js) = place {
            // The shapes are the trees' to check; JSON, they are not.
            assert!(read.is_err() || reference, "{seed}: {place:?}: {bytes:?}");
        } else {
            assert!(
                read.is_ok() == reference,
                "{seed}: {place:?}: {read:?}: {bytes:?}"
            );
        }
        assert!(
            read.is_err() || data.is_ok(),
            "{seed}: {place:?} takes what data refuses"
        );
        let Ok(document) = read else {
            continue;
        };
        let mut writer = Writer::new(place);
        writer.value(document.root()).expect("taken, so written");
        let written = writer.finish();
        let again = kissly::json::read(written.as_bytes(), place)
            .unwrap_or_else(|error| panic!("{seed}: {place:?}: {error}: {written}"));
        assert!(again == document, "{seed}: {place:?}: {written}");
    }
    data.is_ok()
}

/// RFC 8259 by recursive descent, written apart from the SDK's reader
/// and as plainly as it can be: the place's depth, an item's bytes and
/// its paired surrogates. Not its shapes.
mod reference {
    use kissly::json::Place;

    pub fn valid(bytes: &[u8], place: Place) -> bool {
        if std::str::from_utf8(bytes).is_err() {
            return false;
        }
        let item = matches!(place, Place::Item(_));
        if item
            && bytes
                .iter()
                .any(|&byte| byte < 0x20 || byte == 0x7f || byte == b'<')
        {
            return false;
        }
        let mut at = 0;
        let mut reader = Reader {
            bytes,
            at: &mut at,
            depth_max: place.depth_max(),
            paired: item,
        };
        reader.space();
        let valid = reader.value(0).is_some();
        reader.space();
        valid && *reader.at == bytes.len()
    }

    struct Reader<'a> {
        bytes: &'a [u8],
        at: &'a mut usize,
        depth_max: usize,
        paired: bool,
    }

    impl Reader<'_> {
        fn peek(&self) -> Option<u8> {
            self.bytes.get(*self.at).copied()
        }

        fn eat(&mut self, byte: u8) -> Option<()> {
            (self.peek() == Some(byte)).then(|| *self.at += 1)
        }

        fn space(&mut self) {
            while matches!(self.peek(), Some(b' ' | b'\t' | b'\n' | b'\r')) {
                *self.at += 1;
            }
        }

        fn value(&mut self, depth: usize) -> Option<()> {
            match self.peek()? {
                b'{' | b'[' if depth == self.depth_max => None,
                b'{' => self.container(depth, b'}', true),
                b'[' => self.container(depth, b']', false),
                b'"' => self.string(),
                b't' => self.word(b"true"),
                b'f' => self.word(b"false"),
                b'n' => self.word(b"null"),
                _ => self.number(),
            }
        }

        fn container(&mut self, depth: usize, close: u8, object: bool) -> Option<()> {
            *self.at += 1;
            self.space();
            if self.eat(close).is_some() {
                return Some(());
            }
            loop {
                if object {
                    self.string()?;
                    self.space();
                    self.eat(b':')?;
                    self.space();
                }
                self.value(depth + 1)?;
                self.space();
                if self.eat(close).is_some() {
                    return Some(());
                }
                self.eat(b',')?;
                self.space();
            }
        }

        fn word(&mut self, word: &[u8]) -> Option<()> {
            self.bytes[*self.at..]
                .starts_with(word)
                .then(|| *self.at += word.len())
        }

        fn digits(&mut self) -> Option<()> {
            let start = *self.at;
            while self.peek().is_some_and(|byte| byte.is_ascii_digit()) {
                *self.at += 1;
            }
            (*self.at > start).then_some(())
        }

        fn number(&mut self) -> Option<()> {
            let _ = self.eat(b'-');
            if self.eat(b'0').is_none() {
                self.peek().filter(|byte| (b'1'..=b'9').contains(byte))?;
                self.digits()?;
            }
            if self.eat(b'.').is_some() {
                self.digits()?;
            }
            if self.eat(b'e').or_else(|| self.eat(b'E')).is_some() {
                let _ = self.eat(b'+').or_else(|| self.eat(b'-'));
                self.digits()?;
            }
            Some(())
        }

        fn string(&mut self) -> Option<()> {
            self.eat(b'"')?;
            let mut units = Vec::new();
            loop {
                match self.peek()? {
                    b'"' => break,
                    0..=0x1f => return None,
                    b'\\' => {
                        *self.at += 1;
                        let escape = self.peek()?;
                        *self.at += 1;
                        if escape == b'u' {
                            let digits =
                                std::str::from_utf8(self.bytes.get(*self.at..*self.at + 4)?)
                                    .ok()?;
                            if !digits.bytes().all(|byte| byte.is_ascii_hexdigit()) {
                                return None;
                            }
                            units.push(u16::from_str_radix(digits, 16).ok()?);
                            *self.at += 4;
                        } else if b"\"\\/bfnrt".contains(&escape) {
                            units.push(0x41);
                        } else {
                            return None;
                        }
                    }
                    _ => {
                        units.push(0x41);
                        *self.at += 1;
                    }
                }
            }
            *self.at += 1;
            // Every surrogate half of a pair, where the place asks it.
            let paired = char::decode_utf16(units).all(|unit| unit.is_ok());
            (paired || !self.paired).then_some(())
        }
    }
}
