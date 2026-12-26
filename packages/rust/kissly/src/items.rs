//! What a render writes: one ordered list of items, which the browser
//! applies in order (protocol 19 and 23; `protocol.zig`, `ItemKind`):
//!
//! - `html`: markup, put in place by its elements' ids;
//! - `append`, `prepend`, `before`, `after`: markup put at that place of
//!   the one element a selector names: the selector, a line feed, then
//!   the markup;
//! - `remove`: the element a selector names, taken away;
//! - `signals`: one line of JSON, an object of names to a boolean, a
//!   finite number or a string;
//! - `js`: one line of JSON, `{"code":...,"values":{...}}`.
//!
//! Each is checked at the call that writes it against what the server
//! takes (`item_check` in `sidecar_answer.zig`): markup with no control
//! byte but TAB, LF and CR; a selector of 1 to `SELECTOR_MAX` bytes with
//! no control byte; JSON written by `kissly::json`'s writer for the
//! item's place, so with `<`, DEL, U+2028 and U+2029 escaped and at most
//! `JSON_DEPTH_MAX` deep. The list's limits, `ITEMS_MAX` items and
//! `PAGE_MAX` bytes of markup, are checked at the call that passes them,
//! class `limit`; a page that passed one stays refused, so a render
//! cannot send part of what it wrote.

use crate::failure::Refusal;
use crate::html::Html;
use crate::json::{Place as JsonPlace, Shape, Value, WriteError, Writer};
use crate::protocol_generated::{ITEMS_MAX, ItemKind, JSON_DEPTH_MAX, PAGE_MAX, SELECTOR_MAX};

/// One item: its kind, and the bytes the answer carries.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Item {
    kind: ItemKind,
    text: String,
}

impl Item {
    pub fn kind(&self) -> ItemKind {
        self.kind
    }

    pub fn text(&self) -> &str {
        &self.text
    }
}

/// Where markup goes beside the one element a selector names.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Place {
    /// Inside it, last.
    Append,
    /// Inside it, first.
    Prepend,
    Before,
    After,
}

impl Place {
    fn kind(self) -> ItemKind {
        match self {
            Place::Append => ItemKind::Append,
            Place::Prepend => ItemKind::Prepend,
            Place::Before => ItemKind::Before,
            Place::After => ItemKind::After,
        }
    }
}

/// A render's list.
#[derive(Clone, Debug, Default)]
pub struct Page {
    items: Vec<Item>,
    /// The bytes of its markup: html items and placements.
    markup_bytes: usize,
    /// One of its items is a whole document.
    document: bool,
    /// The first limit a call passed.
    refused: Option<Refusal>,
}

impl Page {
    pub fn new() -> Page {
        Page::default()
    }

    /// Markup, put in place by its elements' ids. A whole document (it
    /// begins with `<!doctype` or `<html`) is the only markup of its page.
    pub fn html(&mut self, markup: Html) -> Result<(), Refusal> {
        let document = document_is(markup.as_str());
        self.markup_check(markup.as_str(), document)?;
        self.push(ItemKind::Html, markup.into_string())?;
        self.document = document;
        Ok(())
    }

    /// Markup put at `place` of the one element `selector` names.
    pub fn html_at(&mut self, place: Place, selector: &str, markup: Html) -> Result<(), Refusal> {
        selector_check(selector)?;
        if document_is(markup.as_str()) {
            return Err(Refusal::threw(
                "a whole document (markup that begins with <!doctype or <html) is not placed",
            ));
        }
        self.markup_check(markup.as_str(), false)?;
        self.push(place.kind(), format!("{selector}\n{}", markup.as_str()))
    }

    /// The one element `selector` names, taken away.
    pub fn remove(&mut self, selector: &str) -> Result<(), Refusal> {
        selector_check(selector)?;
        self.push(ItemKind::Remove, selector.to_owned())
    }

    /// New values for signals, by name.
    pub fn signals(&mut self, signals: Signals) -> Result<(), Refusal> {
        let json = signals.0.finish()?;
        self.push(ItemKind::Signals, json)
    }

    /// Code the browser runs at its turn, with the values beside it.
    pub fn run(&mut self, js: Js) -> Result<(), Refusal> {
        let mut object = js.0;
        if object.error.is_none() {
            object.writer.end_object(); // "values"
        }
        let json = object.finish()?;
        self.push(ItemKind::Js, json)
    }

    /// The list, once the render has returned: refused when a call
    /// passed a limit (even if the render went on), or when nothing was
    /// written, which shows the visitor nothing.
    pub fn items(&self) -> Result<&[Item], Refusal> {
        if let Some(refused) = &self.refused {
            return Err(refused.clone());
        }
        if self.items.is_empty() {
            return Err(Refusal::threw("the render wrote nothing on its page"));
        }
        assert!(self.items.len() <= ITEMS_MAX);
        assert!(self.markup_bytes <= PAGE_MAX as usize);
        Ok(&self.items)
    }

    fn markup_check(&mut self, markup: &str, document: bool) -> Result<(), Refusal> {
        let control = markup.bytes().position(|byte| {
            (byte < 0x20 && !matches!(byte, b'\t' | b'\n' | b'\r')) || byte == 0x7f
        });
        if let Some(at) = control {
            return Err(Refusal::threw(format!(
                "markup holds the control byte 0x{:02x} at {at}; it holds none but tab, line \
                 feed and carriage return",
                markup.as_bytes()[at]
            )));
        }
        let markup_any = self.items.iter().any(|item| markup_is(item.kind));
        if self.document || (document && markup_any) {
            return Err(self.refuse(Refusal::threw(
                "a whole document (markup that begins with <!doctype or <html) is the only \
                 markup of its page",
            )));
        }
        let bytes = self.markup_bytes + markup.len();
        if bytes > PAGE_MAX as usize {
            return Err(self.refuse(Refusal::limit(format!(
                "the page's markup would be {bytes} bytes; the most a response carries is \
                 {PAGE_MAX} (page_max)"
            ))));
        }
        self.markup_bytes = bytes;
        Ok(())
    }

    fn push(&mut self, kind: ItemKind, text: String) -> Result<(), Refusal> {
        if let Some(refused) = &self.refused {
            return Err(refused.clone());
        }
        if self.items.len() == ITEMS_MAX {
            return Err(self.refuse(Refusal::limit(format!(
                "item {} of the page; a render writes at most {ITEMS_MAX} (items_max)",
                ITEMS_MAX + 1
            ))));
        }
        self.items.push(Item { kind, text });
        Ok(())
    }

    fn refuse(&mut self, refusal: Refusal) -> Refusal {
        self.refused.get_or_insert(refusal).clone()
    }
}

fn markup_is(kind: ItemKind) -> bool {
    !matches!(kind, ItemKind::Js | ItemKind::Signals | ItemKind::Remove)
}

/// Markup that begins, after white space, with `<!doctype` or `<html`.
fn document_is(markup: &str) -> bool {
    let start = markup.trim_start().as_bytes();
    let begins =
        |word: &[u8]| start.len() >= word.len() && start[..word.len()].eq_ignore_ascii_case(word);
    begins(b"<!doctype") || begins(b"<html")
}

fn selector_check(selector: &str) -> Result<(), Refusal> {
    if selector.is_empty() {
        return Err(Refusal::threw(
            "the selector is empty; it names the one element to change",
        ));
    }
    if selector.len() > SELECTOR_MAX {
        return Err(Refusal::limit(format!(
            "the selector is {} bytes; a selector is at most {SELECTOR_MAX} (selector_max)",
            selector.len()
        )));
    }
    if let Some(at) = selector
        .bytes()
        .position(|byte| byte < 0x20 || byte == 0x7f)
    {
        return Err(Refusal::threw(format!(
            "the selector holds a control byte at {at}"
        )));
    }
    Ok(())
}

/// An item's object being written, and the first thing refused in it.
#[derive(Clone, Debug)]
struct Object {
    writer: Writer,
    error: Option<Refusal>,
}

impl Object {
    fn new(shape: Shape) -> Object {
        let mut writer = Writer::new(JsonPlace::Item(shape));
        writer.begin_object().expect("an object is one deep");
        Object {
            writer,
            error: None,
        }
    }

    fn member(&mut self, name: &str, write: impl FnOnce(&mut Writer) -> Result<(), WriteError>) {
        if self.error.is_some() {
            return;
        }
        // On an error the writer is left with a name and no value, and
        // nothing more is written with it: `finish` refuses the item.
        self.writer.name(name);
        if let Err(error) = write(&mut self.writer) {
            self.error = Some(match error {
                WriteError::Depth => Refusal::limit(format!(
                    "{name:?} nests more than {JSON_DEPTH_MAX} deep, the item's own object \
                     counted (json_depth_max)"
                )),
                WriteError::Float => Refusal::threw(format!("{name:?} is not a finite number")),
                WriteError::Surrogate => Refusal::threw(format!(
                    "{name:?} holds a lone surrogate, which JSON a browser reads cannot carry"
                )),
            });
        }
    }

    fn finish(mut self) -> Result<String, Refusal> {
        if let Some(error) = self.error {
            return Err(error);
        }
        self.writer.end_object();
        Ok(self.writer.finish())
    }
}

/// A `signals` item: names to a boolean, a finite number or a string.
#[derive(Clone, Debug)]
pub struct Signals(Object);

impl Default for Signals {
    fn default() -> Signals {
        Signals::new()
    }
}

impl Signals {
    pub fn new() -> Signals {
        Signals(Object::new(Shape::Signals))
    }

    #[must_use]
    pub fn bool(mut self, name: &str, value: bool) -> Signals {
        self.0.member(name, |writer| {
            writer.bool(value);
            Ok(())
        });
        self
    }

    #[must_use]
    pub fn int(mut self, name: &str, value: i64) -> Signals {
        self.0.member(name, |writer| {
            writer.i64(value);
            Ok(())
        });
        self
    }

    /// A float, never NaN or an infinity.
    #[must_use]
    pub fn float(mut self, name: &str, value: f64) -> Signals {
        self.0.member(name, |writer| writer.f64(value));
        self
    }

    #[must_use]
    pub fn text(mut self, name: &str, value: &str) -> Signals {
        self.0.member(name, |writer| {
            writer.string(value);
            Ok(())
        });
        self
    }
}

/// A `js` item: the code, fixed in the source, and the values beside it
/// by name, each a name the code reads.
#[derive(Clone, Debug)]
pub struct Js(Object);

impl Js {
    pub fn new(code: &str) -> Js {
        let mut object = Object::new(Shape::Js);
        object.writer.name("code");
        object.writer.string(code);
        object.writer.name("values");
        object.writer.begin_object().expect("two deep");
        Js(object)
    }

    #[must_use]
    pub fn bool(mut self, name: &str, value: bool) -> Js {
        self.0.member(name, |writer| {
            writer.bool(value);
            Ok(())
        });
        self
    }

    #[must_use]
    pub fn int(mut self, name: &str, value: i64) -> Js {
        self.0.member(name, |writer| {
            writer.i64(value);
            Ok(())
        });
        self
    }

    #[must_use]
    pub fn float(mut self, name: &str, value: f64) -> Js {
        self.0.member(name, |writer| writer.f64(value));
        self
    }

    #[must_use]
    pub fn text(mut self, name: &str, value: &str) -> Js {
        self.0.member(name, |writer| {
            writer.string(value);
            Ok(())
        });
        self
    }

    #[must_use]
    pub fn null(mut self, name: &str) -> Js {
        self.0.member(name, |writer| {
            writer.null();
            Ok(())
        });
        self
    }

    /// A value read from JSON, whole: at most 14 deep, beside the item's
    /// object and its `values`.
    #[must_use]
    pub fn json(mut self, name: &str, value: Value<'_>) -> Js {
        self.0.member(name, |writer| writer.value(value));
        self
    }
}

#[cfg(test)]
mod tests {
    use super::{Js, Page, Place, Signals};
    use crate::html::Html;
    use crate::protocol_generated::{FailureClass, ITEMS_MAX, ItemKind, PAGE_MAX, SELECTOR_MAX};

    #[test]
    fn each_kind() {
        let mut page = Page::new();
        page.html(Html::trusted("<p>a</p>")).unwrap();
        page.html_at(Place::Append, "#list", Html::trusted("<li>b</li>"))
            .unwrap();
        page.remove(".old").unwrap();
        page.signals(
            Signals::new()
                .int("count", 3)
                .bool("ok", true)
                .text("label", "<x>"),
        )
        .unwrap();
        page.run(Js::new("f(n)").int("n", 1).text("s", "</b>"))
            .unwrap();
        let items = page.items().unwrap();
        let kinds: Vec<ItemKind> = items.iter().map(super::Item::kind).collect();
        let expected = [
            ItemKind::Html,
            ItemKind::Append,
            ItemKind::Remove,
            ItemKind::Signals,
            ItemKind::Js,
        ];
        assert!(kinds == expected);
        assert!(items[1].text() == "#list\n<li>b</li>");
        assert!(items[3].text() == "{\"count\":3,\"ok\":true,\"label\":\"\\u003cx>\"}");
        assert!(items[4].text() == "{\"code\":\"f(n)\",\"values\":{\"n\":1,\"s\":\"\\u003c/b>\"}}");
    }

    #[test]
    fn limits_stay_refused() {
        let mut page = Page::new();
        for _ in 0..ITEMS_MAX {
            page.remove("#a").unwrap();
        }
        let refusal = page.remove("#a").unwrap_err();
        assert!(refusal.class == FailureClass::Limit);
        assert!(refusal.text.contains("items_max"));
        assert!(page.items().unwrap_err() == refusal);

        let mut page = Page::new();
        page.html(Html::trusted("x".repeat(PAGE_MAX as usize)))
            .unwrap();
        let refusal = page.html(Html::trusted("y")).unwrap_err();
        assert!(refusal.class == FailureClass::Limit);
        assert!(page.items().unwrap_err() == refusal);
        assert!(Page::new().items().unwrap_err().class == FailureClass::Threw);
    }

    #[test]
    fn refused_at_the_call() {
        let mut page = Page::new();
        let selector = "s".repeat(SELECTOR_MAX);
        page.remove(&selector).unwrap();
        let longer = format!("{selector}s");
        assert!(page.remove(&longer).unwrap_err().class == FailureClass::Limit);
        assert!(page.remove("").unwrap_err().class == FailureClass::Threw);
        assert!(page.remove("a\nb").unwrap_err().class == FailureClass::Threw);
        assert!(page.html(Html::trusted("a\u{7}b")).is_err());
        page.html(Html::trusted("a\tb\r\n")).unwrap();
        let signals = Signals::new().float("x", f64::NAN);
        assert!(page.signals(signals).unwrap_err().class == FailureClass::Threw);
        let document = Html::trusted("  <!DOCTYPE html><p>");
        assert!(page.html_at(Place::After, "#a", document.clone()).is_err());
        // A document with other markup, either way round.
        assert!(page.html(document.clone()).is_err());
        let mut whole = Page::new();
        whole.html(document).unwrap();
        assert!(whole.html(Html::trusted("<p>")).is_err());
    }

    #[test]
    fn json_values_nest_to_the_limit() {
        let deep = |levels: usize| format!("{}{}", "[".repeat(levels), "]".repeat(levels));
        let fits = crate::json::read(deep(14).as_bytes(), crate::json::Place::Data).unwrap();
        let over = crate::json::read(deep(15).as_bytes(), crate::json::Place::Data).unwrap();
        let mut page = Page::new();
        page.run(Js::new("g()").json("v", fits.root())).unwrap();
        let refusal = page.run(Js::new("g()").json("v", over.root())).unwrap_err();
        assert!(refusal.class == FailureClass::Limit);
        assert!(refusal.text.contains("json_depth_max"));
    }
}
