//! The SDK against the files the server's own code writes
//! (`packages/vectors/`): the generated constants against
//! `primitives.json`, `shm_layout.json` and `random_vectors.json`; the CRC
//! against every frame of the wire and every area of rule H's steps; the
//! randomness against every draw of the vectors; SHA-256 and HMAC against
//! their standards' own vectors.

mod json;

use json::{Json, hex, vector};
use kissly::crc;
use kissly::protocol_generated::{self as protocol, Field, handoff, region_header};
use kissly::random::Random;
use kissly::sha256;

/// One enum of `primitives.json`: each entry, in order, is the generated
/// enum's, by name and value, and no other value is one of it.
macro_rules! enum_check {
    ($primitives:expr, $key:literal, $Enum:ty) => {{
        let entries = $primitives.get($key).members();
        assert!(entries.len() == <$Enum>::ALL.len(), "{}: its count", $key);
        for ((name, value), variant) in entries.iter().zip(<$Enum>::ALL) {
            assert!(variant.name() == name, "{}: {name}", $key);
            assert!(
                u128::from(variant as u8) == value.u128(),
                "{}: {name}",
                $key
            );
            assert!(
                <$Enum>::from_value(variant as u8) == Some(variant),
                "{}",
                $key
            );
        }
        let values = (0..=u8::MAX).filter(|value| <$Enum>::from_value(*value).is_some());
        assert!(values.count() == entries.len(), "{}: only its values", $key);
    }};
}

#[test]
fn primitives_enums() {
    let primitives = vector("primitives.json");
    enum_check!(primitives, "type_tags", protocol::TypeTag);
    enum_check!(primitives, "call_tags", protocol::CallTag);
    enum_check!(primitives, "result_flags", protocol::ResultFlag);
    enum_check!(primitives, "failure_classes", protocol::FailureClass);
    enum_check!(primitives, "query_modes", protocol::QueryMode);
    enum_check!(primitives, "worker_ended", protocol::WorkerEnded);
    enum_check!(primitives, "process_roles", protocol::ProcessRole);
    enum_check!(primitives, "item_kinds", protocol::ItemKind);
}

#[test]
fn primitives_constants() {
    let constants: [(&str, u128); 26] = [
        ("frame_max", protocol::FRAME_MAX as u128),
        ("columns_max", protocol::COLUMNS_MAX as u128),
        ("column_name_max", protocol::COLUMN_NAME_MAX as u128),
        ("cell_value_max", protocol::CELL_VALUE_MAX as u128),
        ("sql_max", protocol::SQL_MAX as u128),
        ("writes_max", protocol::WRITES_MAX as u128),
        ("protocol_version", protocol::PROTOCOL_VERSION.into()),
        ("ready_frame_size", protocol::READY_FRAME_SIZE as u128),
        (
            "dispatches_per_handle_max",
            protocol::DISPATCHES_PER_HANDLE_MAX as u128,
        ),
        (
            "submitted_dispatches_max",
            protocol::SUBMITTED_DISPATCHES_MAX as u128,
        ),
        ("worker_name_max", protocol::WORKER_NAME_MAX as u128),
        ("worker_args_max", protocol::WORKER_ARGS_MAX as u128),
        ("worker_result_max", protocol::WORKER_RESULT_MAX as u128),
        ("worker_queries_max", protocol::WORKER_QUERIES_MAX as u128),
        ("failure_text_max", protocol::FAILURE_TEXT_MAX as u128),
        ("queries_max", protocol::QUERIES_MAX as u128),
        ("declarations_max", protocol::DECLARATIONS_MAX as u128),
        ("body_max_default", protocol::BODY_MAX_DEFAULT as u128),
        ("page_max", protocol::PAGE_MAX.into()),
        (
            "operation_context_size",
            protocol::OPERATION_CONTEXT_SIZE as u128,
        ),
        (
            "worker_processes_max",
            protocol::WORKER_PROCESSES_MAX.into(),
        ),
        (
            "worker_failure_body_max",
            protocol::WORKER_FAILURE_BODY_MAX.into(),
        ),
        ("items_max", protocol::ITEMS_MAX as u128),
        ("json_depth_max", protocol::JSON_DEPTH_MAX as u128),
        ("selector_max", protocol::SELECTOR_MAX as u128),
        ("response_large_max", protocol::RESPONSE_LARGE_MAX as u128),
    ];
    let primitives = vector("primitives.json");
    let committed = primitives.get("constants").members();
    assert!(
        committed.len() == constants.len(),
        "a constant the SDK lacks or has too many"
    );
    for ((name, value), (expected_name, expected)) in committed.iter().zip(constants) {
        assert!(name == expected_name, "{name}: in primitives.json's order");
        assert!(
            value.u128() == expected,
            "{name}: {} in the JSON",
            value.u128()
        );
    }
    let crc_spec = primitives.get("crc");
    assert!(crc_spec.get("algorithm").str() == "CRC32-ISO-HDLC");
    let polynomial = crc_spec.get("polynomial").str().trim_start_matches("0x");
    assert!(u32::from_str_radix(polynomial, 16).unwrap() == crc::POLYNOMIAL);
}

fn field_check(fields: Json, name: &str, field: Field) {
    let committed = fields.get(name);
    assert!(
        committed.get("offset").usize() == field.offset,
        "{name}: its offset"
    );
    assert!(
        committed.get("size").usize() == field.size,
        "{name}: its size"
    );
}

#[test]
fn shm_layout() {
    let layout = vector("shm_layout.json");
    let header = layout.get("region_header");
    assert!(header.get("size").usize() == region_header::SIZE);
    let fields = header.get("fields");
    field_check(fields, "slot_count", region_header::SLOT_COUNT);
    field_check(fields, "frame_max", region_header::FRAME_MAX);

    let region = layout.get("handoff_region");
    assert!(region.get("block_size").usize() == handoff::BLOCK_SIZE);
    assert!(region.get("region_header_size").usize() == handoff::REGION_HEADER_SIZE);
    assert!(region.get("request_area_offset").usize() == handoff::REQUEST_AREA_OFFSET);
    let slot_header = region.get("slot_header");
    assert!(slot_header.get("size").usize() == handoff::SLOT_HEADER_SIZE);
    let words = [
        ("assignment", handoff::ASSIGNMENT),
        ("owner", handoff::OWNER),
        ("cancel", handoff::CANCEL),
        ("reply", handoff::REPLY),
        ("done", handoff::DONE),
        ("turn", handoff::TURN),
        ("request_len", handoff::REQUEST_LEN),
        ("request_crc", handoff::REQUEST_CRC),
        ("response_len", handoff::RESPONSE_LEN),
        ("response_crc", handoff::RESPONSE_CRC),
    ];
    let fields = slot_header.get("fields");
    assert!(
        fields.members().len() == words.len(),
        "a word the SDK lacks or has too many"
    );
    for (name, field) in words {
        field_check(fields, name, field);
    }
    let assignment = region.get("assignment");
    assert!(assignment.get("first").u64() == handoff::ASSIGNMENT_FIRST);
    assert!(assignment.get("step").u64() == handoff::ASSIGNMENT_STEP);
    assert!(assignment.get("limit").u64() == handoff::ASSIGNMENT_LIMIT);
}

#[test]
fn crc_vectors() {
    for case in vector("crc_vectors.json").items() {
        let bytes = case.get("input_hex").hex();
        let expected = u32::try_from(case.get("expected_crc32").u128()).unwrap();
        assert!(
            crc::checksum(&bytes) == expected,
            "{}",
            case.get("description").str()
        );
    }
}

#[test]
fn crc_of_every_frame() {
    let frames = vector("frames.json");
    assert!(frames.get("protocol_version").u128() == protocol::PROTOCOL_VERSION.into());
    let frames = frames.get("frames").items();
    assert!(frames.len() >= 22, "frames.json holds every frame");
    for frame in frames {
        let name = frame.get("name").str();
        let bytes = frame.get("hex").hex();
        assert!(
            bytes.len() == frame.get("length").usize(),
            "{name}: its length"
        );
        assert!(
            u128::from(crc::frame(&bytes)) == frame.get("crc").u128(),
            "{name}: its CRC"
        );
        // Its first byte is a frame's tag; a RESULT's tenth its flag.
        let tag = protocol::CallTag::from_value(bytes[0]).expect("a tag");
        if tag == protocol::CallTag::Result {
            let flag = protocol::ResultFlag::from_value(bytes[9]);
            assert!(flag.is_some(), "{name}: its flag");
            // A failure's data begins with its class (protocol 26).
            if flag == Some(protocol::ResultFlag::Failure) {
                assert!(
                    protocol::FailureClass::from_value(bytes[10]).is_some(),
                    "{name}: its class"
                );
            }
        }
    }
}

/// Every area a step of rule H writes, with the length and CRC it
/// stores; the fault that stores a wrong CRC, the one whose CRC is not.
#[test]
fn crc_of_every_area_of_the_transport_steps() {
    let transport = vector("transport_vectors.json");
    assert!(transport.get("frame_max").usize() == protocol::FRAME_MAX);
    let mut checked = 0;
    for case in transport.get("cases").items() {
        for step in case.get("steps").items() {
            let words = step.get("words");
            for (area, length, stored) in [
                ("request", "request_len", "request_crc"),
                ("response", "response_len", "response_crc"),
            ] {
                if !step.has(area) {
                    continue;
                }
                let bytes = step.get(area).hex();
                assert!(words.get(length).usize() == bytes.len());
                let matches = u128::from(crc::frame(&bytes)) == words.get(stored).u128();
                let fault = step.get("do").str() == "unreadable_crc";
                assert!(matches != fault, "{}: {area}", case.get("name").str());
                checked += 1;
            }
        }
    }
    assert!(checked >= 28, "the transport vectors hold every area");
}

/// READY's registry checksum: the plain CRC of the canonical form.
#[test]
fn crc_of_the_registry() {
    let registry = vector("registry_checksum.json");
    let mut canonical = Vec::new();
    let mut previous = None;
    for entry in registry.get("entries").items() {
        let value = u16::try_from(entry.get("value").u128()).unwrap();
        assert!(
            previous.is_none_or(|previous| previous < value),
            "ascending value"
        );
        previous = Some(value);
        let name = entry.get("name").str();
        canonical.extend_from_slice(&value.to_be_bytes());
        canonical.push(u8::try_from(name.len()).unwrap());
        canonical.extend_from_slice(name.as_bytes());
    }
    assert!(u128::from(crc::checksum(&canonical)) == registry.get("checksum").u128());
}

#[test]
fn random_every_draw() {
    let vectors = vector("random_vectors.json");
    assert!(vectors.get("label").str() == protocol::RANDOM_SEED_LABEL);
    assert!(vectors.get("name_max").usize() == protocol::RANDOM_NAME_MAX);
    assert!(vectors.get("bytes_max").usize() == protocol::RANDOM_BYTES_MAX);
    assert!(vectors.get("int_bound_max").u64() == protocol::RANDOM_INT_BOUND_MAX);

    // The seed, as the server takes it: HMAC(key, label ++ [0] ++
    // reference as 16 bytes little-endian).
    let reference = u128::from_str_radix(vectors.get("reference").str(), 16).unwrap();
    let mut message = protocol::RANDOM_SEED_LABEL.as_bytes().to_vec();
    message.push(0);
    message.extend_from_slice(&reference.to_le_bytes());
    let seed = sha256::hmac(&vectors.get("key").hex(), &message);
    assert!(seed.len() == protocol::RANDOM_SEED_SIZE);
    assert!(seed.to_vec() == vectors.get("seed").hex(), "the seed");

    let random = Random::from_seed(seed);
    let ids = vectors.get("id").items();
    for &case in &ids {
        let name = case.get("name").str();
        assert!(
            random.id(name).to_string() == case.get("id").str(),
            "id({name})"
        );
    }
    let ints = vectors.get("int").items();
    for &case in &ints {
        let name = case.get("name").str();
        let n = case.get("n").u64();
        assert!(
            u128::from(random.int(name, n)) == case.get("value").u128(),
            "int({name}, {n})"
        );
    }
    let bytes = vectors.get("bytes").items();
    for &case in &bytes {
        let name = case.get("name").str();
        let expected = case.get("hex").hex();
        let drawn = match case.get("n").usize() {
            1 => random.bytes::<1>(name).to_vec(),
            16 => random.bytes::<16>(name).to_vec(),
            32 => random.bytes::<32>(name).to_vec(),
            33 => random.bytes::<33>(name).to_vec(),
            64 => random.bytes::<64>(name).to_vec(),
            256 => random.bytes::<256>(name).to_vec(),
            n => panic!("bytes({name}, {n}): a length this test does not draw"),
        };
        assert!(drawn == expected, "bytes({name}, {})", expected.len());
    }
    assert!(
        ids.len() >= 6 && ints.len() >= 30 && bytes.len() >= 30,
        "every case"
    );
}

/// FIPS 180-4's examples, and the NIST test of a million "a".
#[test]
fn sha256_standard_vectors() {
    let cases: [(&[u8], &str); 4] = [
        (
            b"",
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        ),
        (
            b"abc",
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        ),
        (
            b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1",
        ),
        (
            b"abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopq\
              klmnopqrlmnopqrsmnopqrstnopqrstu",
            "cf5b16a778af8380036ce59e7b0492370b249b11e8f07a51afac45037afee9d1",
        ),
    ];
    for (message, expected) in cases {
        assert!(
            sha256::digest(message).to_vec() == hex(expected),
            "{expected}"
        );
    }
    let mut million = sha256::Sha256::new();
    for _ in 0..1000 {
        million = million.update(&[b'a'; 1000]);
    }
    let expected = "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0";
    assert!(million.finish().to_vec() == hex(expected));
}

/// RFC 4231's test cases 1 to 7 (case 5's MAC is cut to 128 bits there).
#[test]
fn hmac_sha256_rfc_4231() {
    let long_key = [0xaa; 131];
    let cases: [(Vec<u8>, Vec<u8>, &str); 7] = [
        (
            vec![0x0b; 20],
            b"Hi There".to_vec(),
            "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7",
        ),
        (
            b"Jefe".to_vec(),
            b"what do ya want for nothing?".to_vec(),
            "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843",
        ),
        (
            vec![0xaa; 20],
            vec![0xdd; 50],
            "773ea91e36800e46854db8ebd09181a72959098b3ef8c122d9635514ced565fe",
        ),
        (
            (1..=25).collect(),
            vec![0xcd; 50],
            "82558a389a443c0ea4cc819899f2083a85f0faa3e578f8077a2e3ff46729665b",
        ),
        (
            vec![0x0c; 20],
            b"Test With Truncation".to_vec(),
            "a3b6167473100ee06e0c796c2955552b",
        ),
        (
            long_key.to_vec(),
            b"Test Using Larger Than Block-Size Key - Hash Key First".to_vec(),
            "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54",
        ),
        (
            long_key.to_vec(),
            b"This is a test using a larger than block-size key and a larger than block-size \
              data. The key needs to be hashed before being used by the HMAC algorithm."
                .to_vec(),
            "9b09ffa71b942fcb27635fbcd5b0e944bfdc63644f0713938a7f51535c3a35e2",
        ),
    ];
    for (key, message, expected) in cases {
        let expected = hex(expected);
        let mac = sha256::hmac(&key, &message);
        assert!(
            mac[..expected.len()] == expected[..],
            "{}",
            String::from_utf8_lossy(&message)
        );
        // In pieces, the same.
        let (first, second) = message.split_at(message.len() / 3);
        let pieces = sha256::HmacSha256::new(&key).update(first).update(second);
        assert!(pieces.finish() == mac);
    }
}
