use std::collections::BTreeMap;

use super::{
    Object, Out, ReadError, data_json, data_read, field, field_with, field_write, field_write_with,
    object, object_write, vec, vec_write,
};
use crate::Id;
use crate::protocol_generated::FailureClass;

#[derive(Debug, PartialEq)]
struct Line {
    sku: String,
    count: u32,
}

#[derive(Debug, PartialEq)]
struct Order {
    id: Id,
    total: i64,
    rate: f64,
    paid: bool,
    note: Option<String>,
    lines: Vec<Line>,
    tags: BTreeMap<String, Option<i64>>,
    small: u8,
}

fn line_read(o: &mut Object<'_>) -> Result<Line, ReadError> {
    Ok(Line {
        sku: field(o, "sku")?,
        count: field(o, "count")?,
    })
}

fn line_write(d: &Line, out: &mut Out) {
    field_write(out, "sku", &d.sku);
    field_write(out, "count", &d.count);
}

// As the build writes them.
fn order_read(o: &mut Object<'_>) -> Result<Order, ReadError> {
    Ok(Order {
        id: field(o, "id")?,
        total: field(o, "total")?,
        rate: field(o, "rate")?,
        paid: field(o, "paid")?,
        note: field(o, "note")?,
        lines: field_with(o, "lines", |v| vec(v, |v| object(v, line_read)))?,
        tags: field(o, "tags")?,
        small: field(o, "small")?,
    })
}

fn order_write(d: &Order, out: &mut Out) {
    let Order {
        id,
        total,
        rate,
        paid,
        note,
        lines,
        tags,
        small,
    } = d;
    field_write(out, "id", id);
    field_write(out, "total", total);
    field_write(out, "rate", rate);
    field_write(out, "paid", paid);
    field_write(out, "note", note);
    field_write_with(out, "lines", |out| {
        vec_write(out, lines, |line, out| {
            object_write(out, |out| line_write(line, out));
        });
    });
    field_write(out, "tags", tags);
    field_write(out, "small", small);
}

fn order() -> Order {
    Order {
        id: Id::new(0xab).unwrap(),
        total: -12,
        rate: 0.5,
        paid: true,
        note: Some("<b>\u{2028}".to_owned()),
        lines: vec![Line {
            sku: "a".to_owned(),
            count: 2,
        }],
        tags: BTreeMap::from([("z".to_owned(), None), ("a".to_owned(), Some(1))]),
        small: 255,
    }
}

const ORDER: &str = "{\"id\":\"000000000000000000000000000000ab\",\"total\":-12,\"rate\":0.5,\
    \"paid\":true,\"note\":\"\\u003cb>\\u2028\",\"lines\":[{\"sku\":\"a\",\"count\":2}],\
    \"tags\":{\"a\":1,\"z\":null},\"small\":255}";

#[test]
fn written_in_declaration_order_and_read_back() {
    let text = data_json(&order(), order_write).unwrap();
    assert!(text == ORDER, "{text}");
    assert!(data_read(&text, order_read).unwrap() == order());
    // The members in any order: each is read by its name.
    let reordered = "{\"small\":1,\"tags\":{},\"lines\":[],\"note\":null,\"paid\":false,\
        \"rate\":1,\"total\":0,\"id\":\"00000000000000000000000000000001\"}";
    let read = data_read(reordered, order_read).unwrap();
    assert!(read.note.is_none() && read.lines.is_empty() && read.rate == 1.0);
}

fn refused(text: &str) -> String {
    let refusal = data_read(text, order_read).unwrap_err();
    assert!(refusal.class == FailureClass::Threw, "{refusal}");
    refusal.text
}

/// `ORDER` with the member `name`'s value replaced.
fn with(name: &str, value: &str) -> String {
    let mut text = ORDER.to_owned();
    let start = text.find(&format!("\"{name}\":")).unwrap() + name.len() + 3;
    let end = if text[start..].starts_with('[') {
        start + text[start..].find(']').unwrap() + 1
    } else {
        start + text[start..].find([',', '}']).unwrap()
    };
    text.replace_range(start..end, value);
    text
}

#[test]
fn each_field_exactly_once() {
    let missing = ORDER.replace(",\"small\":255", "");
    assert!(refused(&missing) == "the action's data, small: missing");
    let unknown = ORDER.replace("\"small\":255", "\"small\":255,\"extra\":1");
    assert!(refused(&unknown) == "the action's data, extra: not a field of the struct");
    let twice = ORDER.replace("\"small\":255", "\"small\":255,\"small\":1");
    assert!(refused(&twice) == "the action's data, small: named twice");
    // An Option is null; an absent one is refused all the same.
    let absent = ORDER.replace("\"note\":\"\\u003cb>\\u2028\",", "");
    assert!(refused(&absent).contains("note: missing"));
    assert!(refused(&with("lines", "[{\"sku\":\"a\"}]")).contains("lines[0].count: missing"));
    assert!(refused(&with("lines", "[1]")).contains("lines[0]: a number where an object"));
    let tag = ORDER.replace("\"a\":1", "\"a\":\"1\"");
    assert!(refused(&tag).contains("tags.a: a string where an integer is read"));
    let tags = ORDER.replace("\"a\":1", "\"a\":1,\"a\":2");
    assert!(refused(&tags).contains("tags.a: named twice"));
    assert!(refused("[]") == "the action's data, an array where an object is read");
}

#[test]
fn each_type_exactly() {
    for (name, value, why) in [
        ("total", "1.0", "1.0 is not an integer as JSON writes one"),
        ("total", "1e2", "1e2 is not an integer"),
        ("total", "-0", "-0 is not an integer"),
        ("total", "9223372036854775808", "out of i64's range"),
        ("total", "\"1\"", "a string where an integer is read"),
        ("small", "256", "256 is out of u8's range"),
        ("small", "-1", "-1 is out of u8's range"),
        ("rate", "1e400", "1e400 is out of f64's range"),
        ("rate", "null", "null where a number is read"),
        ("paid", "1", "a number where a boolean is read"),
        ("id", "\"00000000000000000000000000000000\"", "is not an id"),
        ("id", "\"000000000000000000000000000000AB\"", "is not an id"),
        ("note", "\"\\ud800\"", "a string with a lone surrogate"),
    ] {
        let text = refused(&with(name, value));
        assert!(
            text.contains(&format!("{name}: ")) && text.contains(why),
            "{text}"
        );
    }
    assert!(data_read(&with("total", "-9223372036854775808"), order_read).is_ok());
    let negative_zero = data_read(&with("rate", "-0"), order_read).unwrap();
    assert!(negative_zero.rate.is_sign_negative());
}

#[test]
fn not_json_is_unreadable() {
    let refusal = data_read("{", order_read).unwrap_err();
    assert!(refusal.class == FailureClass::CallUnreadable);
    assert!(refusal.text.starts_with("the action's data: JSON refused"));
}

#[test]
fn a_value_json_has_not_is_the_handlers() {
    let mut nan = order();
    nan.rate = f64::NAN;
    let refusal = data_json(&nan, order_write).unwrap_err();
    assert!(refusal.class == FailureClass::Threw);
    assert!(refusal.text.contains("NaN"));
    nan.rate = f64::INFINITY;
    assert!(data_json(&nan, order_write).is_err());
}

fn deep_write(depth: &usize, out: &mut Out) {
    if *depth > 0 {
        field_write_with(out, "d", |out| {
            object_write(out, |out| deep_write(&(depth - 1), out));
        });
    }
}

#[test]
fn nested_as_deep_as_data_goes() {
    // The outer object is 1 deep: 4,095 more fit in DATA_DEPTH_MAX.
    assert!(data_json(&4095, deep_write).is_ok());
    let refusal = data_json(&4096, deep_write).unwrap_err();
    assert!(refusal.text.contains("too deep"), "{refusal}");
}
