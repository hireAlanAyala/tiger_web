//! The SDK's values against the server's vectors: `param_vectors.json`
//! (every value's bytes; every source of a one-trip parameter but a
//! query parameter's, taken from the request as a handler's prefetch
//! takes it; every list as one JSON parameter) and `method_vectors.json`.

mod json;

use json::{Json, vector};
use kissly::Id;
use kissly::Method;
use kissly::json::{Place, read};
use kissly::value::{ToValue, Value, list};

fn encoded(value: &Value<'_>) -> Vec<u8> {
    let mut out = Vec::new();
    value.encode(&mut out);
    assert!(out.len() == value.encoded_len());
    out
}

/// A vector's value: `null`, or one member naming its kind.
fn value_of(value: Json) -> Value<'static> {
    if value.value().is_null() {
        return Value::Null;
    }
    let (kind, given) = value.members().into_iter().next().expect("a kind");
    match kind.as_str() {
        "integer" => Value::Integer(given.str().parse().expect("an i64")),
        "float_bits" => Value::Float(f64::from_bits(
            u64::from_str_radix(given.str(), 16).expect("hex"),
        )),
        "text" => Value::Text(given.str().to_owned().into()),
        "blob" => Value::Blob(given.hex().into()),
        // No `ToValue` for a bool, a conversion: the developer writes the
        // integer, which is what the other SDKs send for it.
        "boolean" => Value::Integer(i64::from(given.bool())),
        other => panic!("a value of kind {other}"),
    }
}

#[test]
fn values() {
    let values = vector("param_vectors.json").get("values").items();
    assert!(values.len() == 18);
    for each in values {
        let value = value_of(each.get("value"));
        assert!(
            encoded(&value) == each.get("hex").hex(),
            "{}",
            each.get("name").str()
        );
        // Through `ToValue`, from the type a developer holds.
        let through = match &value {
            Value::Integer(integer) => encoded(&integer.to_value()),
            Value::Float(float) => encoded(&float.to_value()),
            Value::Text(text) => encoded(&text.as_ref().to_value()),
            Value::Blob(blob) => encoded(&blob.to_vec().to_value()),
            Value::Null => encoded(&None::<i64>.to_value()),
        };
        assert!(through == each.get("hex").hex());
    }
}

fn id(text: &str) -> Id {
    kissly::rows::id_parse(text.as_bytes()).expect("an id")
}

/// What a handler's prefetch gives for a source, from the request the
/// vectors name; none for a query parameter, which needs a reader of
/// the query string the crate does not hold yet.
fn source_value(request: Json, source: Json) -> Option<Value<'static>> {
    let field = source.get("field").str();
    let absent = source.get("absent").str();
    let body = read(request.get("body").str().as_bytes(), Place::Body).unwrap();
    let text = |value: Option<&str>| value.map(str::to_owned).to_value().into_owned();
    let value = match source.get("source").str() {
        "id" => id(request.get("id").str()).to_value().into_owned(),
        // `ctx.id` is `Option<Id>`: zero is none, which is NULL. The 32
        // zeros a TypeScript handler gives are written out here.
        "zero_id" => Value::Text("0".repeat(32).into()),
        "path_param" => {
            let params = request.get("path_params");
            text(params.has(field).then(|| params.get(field).str()))
        }
        "body_field" => {
            let found = body.root().text(field);
            match absent {
                "null_value" => text(found),
                "empty" => text(Some(found.unwrap_or(""))),
                "zeros" => {
                    let zeros = "0".repeat(32);
                    text(Some(
                        found.filter(|found| !found.is_empty()).unwrap_or(&zeros),
                    ))
                }
                other => panic!("{other}"),
            }
        }
        "query_param" => return None,
        "literal_int" => (-7i64).to_value(),
        "now" => Value::Integer(request.get("now_ms").str().parse().unwrap()),
        "visitor" => id(request.get("visitor").str()).to_value().into_owned(),
        "user" => id(request.get("user").str()).to_value().into_owned(),
        "body_json_array" => {
            let items = body.root().get(field).unwrap().items().unwrap();
            let pids: Vec<&str> = items.map(|item| item.text("pid").unwrap()).collect();
            list(&pids).unwrap()
        }
        other => panic!("a source {other}"),
    };
    Some(value)
}

#[test]
fn sources() {
    let vectors = vector("param_vectors.json");
    let request = vectors.get("request");
    let sources = vectors.get("sources").items();
    assert!(sources.len() == 16);
    let mut taken = 0;
    for source in sources {
        let Some(value) = source_value(request, source) else {
            assert!(source.get("source").str() == "query_param");
            continue;
        };
        taken += 1;
        assert!(
            value == value_of(source.get("value")),
            "{}",
            source.get("name").str()
        );
        assert!(
            encoded(&value) == source.get("hex").hex(),
            "{}",
            source.get("name").str()
        );
    }
    assert!(taken == 13);
}

#[test]
fn lists() {
    let lists = vector("param_vectors.json").get("lists").items();
    assert!(lists.len() == 7);
    for each in lists {
        let text = each.get("json").str();
        assert!(encoded(&Value::Text(text.into())) == each.get("hex").hex());
        let document = read(text.as_bytes(), Place::Data).unwrap();
        let elements: Vec<_> = document.root().items().unwrap().collect();
        let types: Vec<&str> = each
            .get("json_each")
            .items()
            .iter()
            .map(|e| e.get("type").str())
            .collect();
        // What the SDK writes for the elements it can hold: the same
        // JSON, and of the same type to json_each.
        let values: Option<Vec<Value<'_>>> = elements
            .iter()
            .map(|element| match element.number() {
                Some(number) if number.is_integer() => number.i64().map(Value::Integer),
                Some(number) => Some(Value::Float(number.f64())),
                None => element.str().map(|text| Value::Text(text.into())),
            })
            .collect();
        let Some(values) = values else {
            // true, false, null, arrays and objects: no value of the SDK's
            // is one, but NULL.
            continue;
        };
        let Value::Text(written) = list(&values).unwrap() else {
            panic!("text")
        };
        let again = read(written.as_bytes(), Place::Data).unwrap();
        assert!(again.root().items().unwrap().count() == types.len());
        for (element, kind) in again.root().items().unwrap().zip(&types) {
            let found = match element.number() {
                Some(number) if number.is_integer() => "integer",
                Some(_) => "real",
                None => "text",
            };
            assert!(found == *kind, "{}", each.get("name").str());
        }
        match each.get("name").str() {
            // `1e3` is written `1000.0`, the shortest that reads back and
            // is no integer: a real all the same (above).
            "floats, and an integer written with an exponent" => {}
            // `\u00e9` is written as the character: the same text.
            "text with escapes" => assert!(again.root() == document.root()),
            name => assert!(written == text, "{name}"),
        }
    }
}

#[test]
fn methods() {
    let methods = vector("method_vectors.json").get("methods").items();
    assert!(methods.len() == Method::ALL.len());
    for (index, (name, method)) in methods.iter().zip(Method::ALL).enumerate() {
        assert!(method.name() == name.str());
        assert!(method as usize == index);
        assert!(Method::from_value(u8::try_from(index).unwrap()) == Some(method));
    }
    assert!(Method::from_value(4).is_none());
}
