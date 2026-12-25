//! The vector files of `packages/vectors/`, read with the SDK's own
//! reader (`kissly::json`, as a worker's data is read: `Place::Data`),
//! and asked for what a test expects: a value missing, or of another
//! kind, fails the test where it is asked for.

use std::fs;

use kissly::json::{self, Document, Kind, Place, Value};

/// A value of a vector file.
#[derive(Clone, Copy, Debug)]
pub struct Json(Value<'static>);

/// The vector file `name`, from `packages/vectors/`. Kept for the run
/// of the tests, which read each file a few times at most.
pub fn vector(name: &str) -> Json {
    let path = format!("{}/../../vectors/{name}", env!("CARGO_MANIFEST_DIR"));
    let bytes = fs::read(&path).unwrap_or_else(|error| panic!("{path}: {error}"));
    let document =
        json::read(&bytes, Place::Data).unwrap_or_else(|error| panic!("{path}: {error}"));
    let document: &'static Document = Box::leak(Box::new(document));
    Json(document.root())
}

#[allow(dead_code)] // Each test crate that holds this module uses a part.
impl Json {
    pub fn value(self) -> Value<'static> {
        self.0
    }

    /// The member `key` of an object.
    pub fn get(self, key: &str) -> Json {
        assert!(
            self.0.kind() == Kind::Object,
            "JSON: not an object, looking for {key}"
        );
        Json(
            self.0
                .get(key)
                .unwrap_or_else(|| panic!("JSON: no member {key}")),
        )
    }

    pub fn has(self, key: &str) -> bool {
        self.0.get(key).is_some()
    }

    pub fn members(self) -> Vec<(String, Json)> {
        let members = self.0.members().expect("JSON: not an object");
        members
            .map(|(name, value)| (name.str().expect("a name").to_owned(), Json(value)))
            .collect()
    }

    pub fn items(self) -> Vec<Json> {
        self.0
            .items()
            .expect("JSON: not an array")
            .map(Json)
            .collect()
    }

    pub fn str(self) -> &'static str {
        self.0
            .str()
            .unwrap_or_else(|| panic!("JSON: not a string: {:?}", self.0.kind()))
    }

    pub fn bool(self) -> bool {
        self.0.bool().expect("JSON: not true or false")
    }

    /// A whole number, written as a number or, past 2^53, as a decimal
    /// string (as `frames.json` and `transport_vectors.json` write 64
    /// bits).
    pub fn u128(self) -> u128 {
        let text = match self.0.number() {
            Some(number) => number.text(),
            None => self.str(),
        };
        text.parse()
            .unwrap_or_else(|_| panic!("JSON: not a whole number: {text}"))
    }

    pub fn u64(self) -> u64 {
        u64::try_from(self.u128()).expect("a u64")
    }

    pub fn usize(self) -> usize {
        usize::try_from(self.u128()).expect("a usize")
    }

    /// Bytes written as hex.
    pub fn hex(self) -> Vec<u8> {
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
