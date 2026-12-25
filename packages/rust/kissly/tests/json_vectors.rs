//! The SDK's JSON against the server's verdicts
//! (`packages/vectors/json_vectors.json`, written by
//! `src/framework/wire_vectors.zig`): each document, and each the
//! server's PRNG made near its readers' edges, read in each place with
//! the server's verdict for that place; the depths; each string of the
//! canonical group written byte for byte; and every document taken
//! written again, read again as the same, and written the same.

mod json;

use json::{Json, vector};
use kissly::json::{DATA_DEPTH_MAX, Place, Refused, Shape, WriteError, Writer, read};
use kissly::protocol_generated::JSON_DEPTH_MAX;

/// The places a vector names, and where the SDK reads each.
const FIELDS: [(&str, Place); 5] = [
    ("items_js", Place::Item(Shape::Js)),
    ("items_signals", Place::Item(Shape::Signals)),
    ("dispatch_body", Place::Data),
    ("worker_data", Place::Data),
    ("json_check", Place::Data),
];

/// A document's bytes: its hex, or its brackets repeated.
fn bytes(document: Json) -> Vec<u8> {
    if document.has("hex") {
        return document.get("hex").hex();
    }
    let repeat = document.get("repeat");
    let times = repeat.get("times").usize();
    let mut bytes = repeat.get("open").str().repeat(times).into_bytes();
    bytes.extend(repeat.get("close").str().repeat(times).bytes());
    bytes
}

/// Every document of both groups, each with its name.
fn documents() -> Vec<(String, Json)> {
    let vectors = vector("json_vectors.json");
    let named = vectors.get("documents").items().into_iter();
    let named = named.map(|document| (document.get("name").str().to_owned(), document));
    let generated = vectors.get("generated").items().into_iter().enumerate();
    let generated = generated.map(|(index, document)| (format!("generated {index}"), document));
    named.chain(generated).collect()
}

#[test]
fn each_document_with_the_servers_verdict() {
    let documents = documents();
    let mut verdicts = 0;
    for (name, document) in &documents {
        let bytes = bytes(*document);
        for (field, place) in FIELDS {
            if !document.has(field) {
                continue;
            }
            let taken = document.get(field).bool();
            let read = read(&bytes, place);
            assert!(
                read.is_ok() == taken,
                "{name}: {field}: the server {}, the SDK {read:?}",
                if taken { "takes it" } else { "refuses it" },
            );
            verdicts += 1;
        }
    }
    // 40 documents in every field, two in `json_check`'s alone, 512 made.
    assert!(documents.len() == 40 + 2 + 512, "every document");
    assert!(verdicts == 5 * (40 + 512) + 2);
}

/// A request's body has no verdict of the server's: it is read by RFC
/// 8259, as `json_check` reads, but at most `JSON_DEPTH_MAX` deep.
#[test]
fn a_body_as_data_within_its_depth() {
    for (name, document) in documents() {
        let bytes = bytes(document);
        let data = read(&bytes, Place::Data);
        let body = read(&bytes, Place::Body);
        match (&data, &body) {
            (Ok(_), Ok(_)) => {}
            // Deeper than a body, and refused there before anything else.
            (_, Err(error)) if error.refused == Refused::Depth => {
                assert!(error.offset >= JSON_DEPTH_MAX, "{name}");
            }
            (Ok(_), Err(error)) => panic!("{name}: data, refused as a body: {error}"),
            (Err(data), Err(body)) => assert!(data == body, "{name}"),
            (Err(_), Ok(_)) => panic!("{name}: a body taken that is not data"),
        }
    }
}

/// How deep a document of the vectors' nests: its brackets counted,
/// none of which is in a string.
fn nesting(bytes: &[u8]) -> usize {
    let (mut depth, mut deepest) = (0usize, 0);
    for &byte in bytes {
        match byte {
            b'{' | b'[' => depth += 1,
            b'}' | b']' => depth -= 1,
            _ => continue,
        }
        deepest = deepest.max(depth);
    }
    deepest
}

/// The documents nested to a place's most and one past it: the most
/// taken where the server takes it, one more refused for its depth.
#[test]
fn depths_at_their_limits() {
    let mut edges = Vec::new();
    for (name, document) in documents() {
        if !name.contains("deep") {
            continue;
        }
        let bytes = bytes(document);
        let depth = nesting(&bytes);
        edges.push(depth);
        let fields = [
            ("items_js", Place::Item(Shape::Js)),
            ("json_check", Place::Data),
        ];
        for (field, place) in fields.into_iter().filter(|(field, _)| document.has(field)) {
            assert!(
                document.get(field).bool() == (depth <= place.depth_max()),
                "{name}"
            );
        }
        for place in [Place::Item(Shape::Any), Place::Body, Place::Data] {
            let read = read(&bytes, place);
            if depth <= place.depth_max() {
                assert!(read.is_ok(), "{name} in {place:?}");
            } else {
                let refused = read.unwrap_err().refused;
                assert!(refused == Refused::Depth, "{name} in {place:?}");
            }
        }
    }
    edges.sort_unstable();
    let limits = [
        JSON_DEPTH_MAX,
        JSON_DEPTH_MAX + 1,
        DATA_DEPTH_MAX,
        DATA_DEPTH_MAX + 1,
    ];
    assert!(edges == limits, "the vectors' depths {edges:?}");
}

#[test]
fn canonical_strings_byte_for_byte() {
    let canonical = vector("json_vectors.json").get("canonical").items();
    assert!(canonical.len() >= 6);
    for row in canonical {
        let (string, written) = (row.get("string").str(), row.get("written").str());
        for place in [Place::Item(Shape::Any), Place::Body, Place::Data] {
            let mut writer = Writer::new(place);
            writer.string(string);
            assert!(writer.finish() == written, "{}", row.get("name").str());
        }
        let item = format!("{{\"a\":{written}}}");
        let document = read(item.as_bytes(), Place::Item(Shape::Signals)).expect("an item");
        assert!(document.root().text("a") == Some(string));
    }
}

/// Every document a place takes is written for that place, and what is
/// written is taken there, reads as the same document, and writes the
/// same again. In a `Data` document a string may hold a lone surrogate,
/// which an item may not.
#[test]
fn round_trips() {
    let places = [
        Place::Item(Shape::Js),
        Place::Item(Shape::Signals),
        Place::Body,
        Place::Data,
    ];
    let mut trips = [0; 4];
    for (name, document) in documents() {
        let bytes = bytes(document);
        for (place, trips) in places.into_iter().zip(&mut trips) {
            let Ok(first) = read(&bytes, place) else {
                continue;
            };
            let mut writer = Writer::new(place);
            writer.value(first.root()).expect("taken, so written");
            let written = writer.finish();
            // A space only in a string: never between tokens.
            assert!(
                !written.contains(['\t', '\n', '\r']),
                "{name}: no white space"
            );
            let second = read(written.as_bytes(), place)
                .unwrap_or_else(|error| panic!("{name} in {place:?}: {error}: {written}"));
            assert!(first == second, "{name} in {place:?}: {written}");
            let mut writer = Writer::new(place);
            writer.value(second.root()).expect("written once");
            assert!(writer.finish() == written, "{name} in {place:?}");
            // What any place takes, an item takes as JSON within its depth.
            let mut item = Writer::new(Place::Item(Shape::Any));
            match item.value(first.root()) {
                Ok(()) => assert!(read(item.finish().as_bytes(), Place::Item(Shape::Any)).is_ok()),
                Err(WriteError::Depth | WriteError::Surrogate) => {}
                Err(WriteError::Float) => panic!("{name}: no float is written from a document"),
            }
            *trips += 1;
        }
    }
    // Each place's documents taken, every one of them round-tripped.
    assert!(
        trips.iter().all(|&count| count >= 5),
        "round trips {trips:?}"
    );
}
