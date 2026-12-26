//! Markup a render writes: `Html`, made by `html![..]`.
//!
//! In `html!["<p>Added ", ctx.data.title, ".</p>"]` a string literal is
//! markup, an `Html` value is markup, and anything else is text, escaped
//! (`& < > " '`). A `String` becomes markup only through
//! `Html::trusted`, the developer's word for it.
//!
//! That escaping is right in two places only: text content, and a
//! double-quoted attribute value. So text goes nowhere else: the build
//! is to refuse an interpolation it can see in another place
//! (`rust_html_context`), and the macro holds the same rule as it runs,
//! over the markup as written so far, the markup of `Html` values
//! included, which the build cannot see. An interpolation in a
//! tag outside a quoted value, in a single-quoted or unquoted value,
//! inside `<script>`, `<style>` or a comment, in a `style`, `on..`,
//! `srcdoc` or a `meta`'s `content` attribute, or in a URL attribute
//! before a prefix that fixes where it points (`/`, `?`, `#`, or a whole
//! scheme and its colon, not `javascript:` or `vbscript:`) panics at the
//! `html!`'s line. Names compare without regard to case, as a browser
//! compares them. The rule is a guardrail, the build's own reading of
//! HTML, and no more is claimed: a `String` does not become markup or a
//! script in silence in the places a handler ordinarily writes.

use std::fmt::Write as _;

use crate::id::Id;

/// Markup.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Html(String);

impl Html {
    /// `markup` as it is: the developer's word that it is markup.
    pub fn trusted(markup: impl Into<String>) -> Html {
        Html(markup.into())
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }

    pub fn into_string(self) -> String {
        self.0
    }
}

/// `html![part, ..]`: each string literal markup, each other part text
/// (escaped) or an `Html` (markup).
///
/// ```
/// let title = String::from("<b>");
/// assert!(kissly::html!["<p>", title, "</p>"].as_str() == "<p>&lt;b&gt;</p>");
/// ```
///
/// ```compile_fail
/// let markup: kissly::Html = String::from("<b>"); // Only through Html::trusted.
/// ```
///
/// ```compile_fail
/// let page = kissly::html![vec![1u8]]; // Bytes are neither text nor markup.
/// ```
#[macro_export]
macro_rules! html {
    ($($part:tt)*) => {{
        let mut builder = $crate::html::Builder::new();
        $crate::__html_parts!(builder; $($part)*);
        builder.finish()
    }};
}

#[doc(hidden)]
#[macro_export]
macro_rules! __html_parts {
    ($builder:ident;) => {};
    ($builder:ident; $literal:literal $(, $($rest:tt)*)?) => {
        $crate::html::Literal::put($literal, &mut $builder);
        $crate::__html_parts!($builder; $($($rest)*)?);
    };
    ($builder:ident; $part:expr $(, $($rest:tt)*)?) => {
        $crate::html::Interpolate::put(&$part, &mut $builder);
        $crate::__html_parts!($builder; $($($rest)*)?);
    };
}

/// What `html!` builds with: the markup so far and where it has left
/// the reader of it.
#[doc(hidden)]
#[derive(Debug, Default)]
pub struct Builder {
    out: String,
    reader: Reader,
}

impl Builder {
    pub fn new() -> Builder {
        Builder::default()
    }

    /// Markup: a literal's, an `Html`'s.
    pub fn markup(&mut self, markup: &str) {
        for &byte in markup.as_bytes() {
            self.reader.step(byte);
        }
        self.out.push_str(markup);
    }

    /// Text, escaped, where escaped text is text.
    #[track_caller]
    pub fn text(&mut self, text: &str) {
        if let Some(place) = self.reader.refusal() {
            panic!("html!: text is not escaped right {place}; see the rule in kissly::html");
        }
        for character in text.chars() {
            match character {
                '&' => self.out.push_str("&amp;"),
                '<' => self.out.push_str("&lt;"),
                '>' => self.out.push_str("&gt;"),
                '"' => self.out.push_str("&quot;"),
                '\'' => self.out.push_str("&#39;"),
                _ => self.out.push(character),
            }
        }
        self.reader.interpolated();
    }

    pub fn finish(self) -> Html {
        Html(self.out)
    }
}

/// A literal of an `html!`: a string literal is markup; a number, a
/// character or a boolean is text.
#[doc(hidden)]
#[diagnostic::on_unimplemented(
    message = "this literal cannot be put in html!",
    note = "a string literal is markup; a number, a char or a bool is text"
)]
pub trait Literal {
    fn put(self, builder: &mut Builder);
}

impl Literal for &'static str {
    fn put(self, builder: &mut Builder) {
        builder.markup(self);
    }
}

/// What may be put in an `html!` that is not a literal.
#[diagnostic::on_unimplemented(
    message = "`{Self}` cannot be put in html!",
    note = "html! takes text (a str or String, escaped), a number, a char, an Id, or Html \
            (markup); a String is markup only through Html::trusted"
)]
pub trait Interpolate {
    #[track_caller]
    fn put(&self, builder: &mut Builder);
}

impl Interpolate for Html {
    fn put(&self, builder: &mut Builder) {
        builder.markup(&self.0);
    }
}

impl Interpolate for str {
    #[track_caller]
    fn put(&self, builder: &mut Builder) {
        builder.text(self);
    }
}

impl Interpolate for String {
    #[track_caller]
    fn put(&self, builder: &mut Builder) {
        builder.text(self);
    }
}

impl<T: Interpolate + ?Sized> Interpolate for &T {
    #[track_caller]
    fn put(&self, builder: &mut Builder) {
        (**self).put(builder);
    }
}

macro_rules! displayed {
    ($($Type:ty),*) => {$(
        impl Interpolate for $Type {
            #[track_caller]
            fn put(&self, builder: &mut Builder) {
                let mut text = String::new();
                write!(text, "{self}").expect("a String takes it");
                builder.text(&text);
            }
        }

        impl Literal for $Type {
            #[track_caller]
            fn put(self, builder: &mut Builder) {
                Interpolate::put(&self, builder);
            }
        }
    )*};
}

displayed!(
    i8, i16, i32, i64, i128, isize, u8, u16, u32, u64, u128, usize, f32, f64, char, bool
);

impl Interpolate for Id {
    #[track_caller]
    fn put(&self, builder: &mut Builder) {
        builder.text(&self.to_string());
    }
}

/// Where the markup so far has left a reader of it: the states of
/// HTML's tokenizer that the rule tells apart.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
enum State {
    #[default]
    Text,
    /// After `<`.
    Open,
    /// After `<!`: a comment, or a declaration to its `>`.
    Bang,
    Comment,
    Declaration,
    /// A tag's name, after `<` or `</`.
    TagName,
    /// Inside a tag, between its attributes.
    Tag,
    AttributeName,
    /// After an attribute's name, before `=` or the next.
    AfterName,
    /// After `=`.
    BeforeValue,
    Double,
    Single,
    Unquoted,
    /// The contents of `<script>` or `<style>`, to its end tag.
    Raw,
}

/// A name, lowercased, as far as the rule needs it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct Name {
    bytes: [u8; 16],
    len: u8,
    /// Longer than 16 bytes: no name the rule names.
    long: bool,
}

impl Name {
    fn push(&mut self, byte: u8) {
        if usize::from(self.len) == self.bytes.len() {
            self.long = true;
            return;
        }
        self.bytes[usize::from(self.len)] = byte.to_ascii_lowercase();
        self.len += 1;
    }

    fn is(&self, name: &str) -> bool {
        !self.long && &self.bytes[..usize::from(self.len)] == name.as_bytes()
    }

    fn starts(&self, prefix: &str) -> bool {
        self.bytes[..usize::from(self.len)].starts_with(prefix.as_bytes())
    }
}

/// The attributes whose value is a URL.
const URL_ATTRIBUTES: [&str; 11] = [
    "href",
    "src",
    "action",
    "formaction",
    "srcset",
    "poster",
    "data",
    "ping",
    "cite",
    "background",
    "xlink:href",
];

/// Where a URL attribute's value has got to: whether its prefix fixes
/// where it points.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct Url {
    /// A byte that is not blank was written.
    started: bool,
    fixed: bool,
    /// The value so far could still be a scheme.
    scheme: bool,
    name: Name,
}

impl Url {
    fn step(&mut self, byte: u8) {
        // A browser strips leading blanks and controls, and tabs and
        // line breaks anywhere.
        if self.fixed || matches!(byte, b'\t' | b'\n' | b'\r') {
            return;
        }
        if !self.started {
            if byte <= b' ' {
                return;
            }
            self.started = true;
            self.scheme = byte.is_ascii_alphabetic();
        }
        if matches!(byte, b'/' | b'?' | b'#') {
            self.fixed = true;
        } else if byte == b':' && self.scheme {
            self.fixed = !self.name.is("javascript") && !self.name.is("vbscript");
            self.scheme = false;
        } else if self.scheme && (byte.is_ascii_alphanumeric() || b"+.-".contains(&byte)) {
            self.name.push(byte);
        } else {
            self.scheme = false;
        }
    }
}

#[derive(Clone, Copy, Debug, Default)]
struct Reader {
    state: State,
    tag: Name,
    closing: bool,
    attribute: Name,
    url: Url,
    /// `-`s seen in a row: a comment's start and end.
    dashes: u8,
    /// How much of `</script` or `</style` the contents have matched.
    raw_matched: u8,
}

impl Reader {
    fn step(&mut self, byte: u8) {
        let blank = matches!(byte, b' ' | b'\t' | b'\n' | b'\r' | b'\x0c');
        self.state = match self.state {
            State::Text if byte == b'<' => State::Open,
            State::Text => State::Text,
            State::Open => self.open(byte),
            State::Bang => self.bang(byte),
            State::Comment => self.comment(byte),
            State::Declaration if byte == b'>' => State::Text,
            State::Declaration => State::Declaration,
            State::TagName if blank => State::Tag,
            State::TagName => self.tag_byte(byte),
            State::Tag | State::AfterName | State::AttributeName => self.attribute_byte(byte),
            State::BeforeValue => self.value_start(byte, blank),
            State::Double if byte == b'"' => State::Tag,
            State::Single if byte == b'\'' => State::Tag,
            State::Unquoted if blank => State::Tag,
            State::Unquoted if byte == b'>' => self.tag_end(),
            State::Double => {
                self.url.step(byte);
                State::Double
            }
            state @ (State::Single | State::Unquoted) => state,
            State::Raw => self.raw(byte),
        };
    }

    fn open(&mut self, byte: u8) -> State {
        self.tag = Name::default();
        self.closing = false;
        match byte {
            b'!' => {
                self.dashes = 0;
                State::Bang
            }
            b'/' => {
                self.closing = true;
                State::TagName
            }
            _ if byte.is_ascii_alphabetic() => {
                self.tag.push(byte);
                State::TagName
            }
            b'<' => State::Open,
            _ => State::Text,
        }
    }

    fn bang(&mut self, byte: u8) -> State {
        if byte != b'-' {
            return if byte == b'>' {
                State::Text
            } else {
                State::Declaration
            };
        }
        self.dashes += 1;
        if self.dashes < 2 {
            return State::Bang;
        }
        self.dashes = 0;
        State::Comment
    }

    fn comment(&mut self, byte: u8) -> State {
        if byte == b'>' && self.dashes >= 2 {
            return State::Text;
        }
        self.dashes = if byte == b'-' {
            self.dashes.saturating_add(1)
        } else {
            0
        };
        State::Comment
    }

    fn tag_byte(&mut self, byte: u8) -> State {
        match byte {
            b'>' => self.tag_end(),
            b'/' => State::Tag,
            _ => {
                self.tag.push(byte);
                State::TagName
            }
        }
    }

    fn attribute_byte(&mut self, byte: u8) -> State {
        let blank = matches!(byte, b' ' | b'\t' | b'\n' | b'\r' | b'\x0c');
        match byte {
            b'>' => self.tag_end(),
            b'=' if self.state != State::Tag => State::BeforeValue,
            b'/' => State::Tag,
            _ if blank && self.state == State::AttributeName => State::AfterName,
            _ if blank => self.state,
            _ if self.state == State::AttributeName => {
                self.attribute.push(byte);
                State::AttributeName
            }
            _ => {
                self.attribute = Name::default();
                self.attribute.push(byte);
                State::AttributeName
            }
        }
    }

    fn value_start(&mut self, byte: u8, blank: bool) -> State {
        match byte {
            _ if blank => State::BeforeValue,
            b'"' => {
                self.url = Url::default();
                State::Double
            }
            b'\'' => State::Single,
            b'>' => self.tag_end(),
            _ => State::Unquoted,
        }
    }

    fn tag_end(&mut self) -> State {
        let raw = self.tag.is("script") || self.tag.is("style");
        if raw && !self.closing {
            self.raw_matched = 0;
            return State::Raw;
        }
        State::Text
    }

    fn raw(&mut self, byte: u8) -> State {
        let end: &[u8] = if self.tag.is("script") {
            b"</script"
        } else {
            b"</style"
        };
        let matched = usize::from(self.raw_matched);
        if matched == end.len() {
            let ends = matches!(byte, b' ' | b'\t' | b'\n' | b'\r' | b'\x0c' | b'/' | b'>');
            if ends {
                self.closing = true;
                return if byte == b'>' {
                    self.tag_end()
                } else {
                    State::Tag
                };
            }
            self.raw_matched = 0;
        } else if byte.to_ascii_lowercase() == end[matched] {
            self.raw_matched += 1;
            return State::Raw;
        }
        self.raw_matched = u8::from(byte == b'<');
        State::Raw
    }

    /// Text escaped at this place: no state changes for it, as escaped
    /// text holds no `<` and no quote, but a URL has begun.
    fn interpolated(&mut self) {
        assert!(matches!(self.state, State::Text | State::Double));
        if self.state == State::Double {
            self.url.started = true;
            self.url.scheme = false;
        }
    }

    /// Why text cannot be put here, said after "right", or none.
    fn refusal(&self) -> Option<&'static str> {
        let attribute = &self.attribute;
        match self.state {
            State::Text => None,
            State::Double if attribute.is("style") => Some("in a style attribute"),
            State::Double if attribute.starts("on") => Some("in an on.. attribute"),
            State::Double if attribute.is("srcdoc") => Some("in srcdoc, a document"),
            State::Double if self.tag.is("meta") && attribute.is("content") => {
                Some("in a meta's content")
            }
            State::Double if URL_ATTRIBUTES.iter().any(|url| attribute.is(url)) => {
                (!self.url.fixed).then_some(
                    "in a URL before a prefix that fixes where it points (/, ?, # or a scheme)",
                )
            }
            State::Double => None,
            State::Comment | State::Bang => Some("in a comment"),
            State::Raw => Some("inside <script> or <style>"),
            State::BeforeValue | State::Single | State::Unquoted => {
                Some("in an attribute value that is not double-quoted")
            }
            _ => Some("inside a tag, outside a quoted value"),
        }
    }
}
