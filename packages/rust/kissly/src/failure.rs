//! Why a CALL failed, as its answer says it (protocol 26): a class and a
//! text, `[class: u8][text]` after the failure flag. `limit` is the SDK's
//! refusal of a limit of the wire's at the call that met it, its text
//! naming the constant; `call_unreadable` is a CALL the SDK could not
//! read, before any handler ran; `threw` is anything else of the
//! handler's (`assertion` is the SDK's `assert!` alone, which the
//! failure boundary tells apart, not this module).

use std::fmt;

use crate::protocol_generated::FailureClass;

/// A failure: its class, and its text for the server's log.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Refusal {
    pub class: FailureClass,
    pub text: String,
}

impl Refusal {
    /// A limit of the wire's, met at a call. `text` names the constant.
    pub fn limit(text: impl Into<String>) -> Refusal {
        Refusal {
            class: FailureClass::Limit,
            text: text.into(),
        }
    }

    /// A CALL this SDK could not read: no handler ran.
    pub fn unreadable(text: impl Into<String>) -> Refusal {
        Refusal {
            class: FailureClass::CallUnreadable,
            text: text.into(),
        }
    }

    /// The handler's own mistake, which no limit names: a value SQL
    /// cannot be given, markup that cannot be sent.
    pub fn threw(text: impl Into<String>) -> Refusal {
        Refusal {
            class: FailureClass::Threw,
            text: text.into(),
        }
    }

    /// The same refusal, its text after `prefix` and a colon: the phase
    /// and action that met it (`[handle] .add_todo`).
    pub fn within(self, prefix: &str) -> Refusal {
        Refusal {
            class: self.class,
            text: format!("{prefix}: {}", self.text),
        }
    }
}

impl fmt::Display for Refusal {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "{} ({})", self.text, self.class.name())
    }
}

/// `text` in at most `max` bytes, cut on a character: no UTF-8 sequence
/// is left half.
pub fn text_cut(text: &str, max: usize) -> &str {
    if text.len() <= max {
        return text;
    }
    let mut end = max;
    // A character is at most 4 bytes: the loop runs at most 3 times.
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    assert!(end <= max);
    assert!(max - end < 4);
    &text[..end]
}

#[cfg(test)]
mod tests {
    use super::{Refusal, text_cut};
    use crate::protocol_generated::FailureClass;

    #[test]
    fn cut_on_a_character() {
        assert!(text_cut("abc", 3) == "abc");
        assert!(text_cut("abc", 2) == "ab");
        // é is 2 bytes, 😀 4.
        assert!(text_cut("aé", 2) == "a");
        assert!(text_cut("aé", 3) == "aé");
        assert!(text_cut("😀", 3).is_empty());
        assert!(text_cut("x😀", 4) == "x");
        assert!(text_cut("", 0).is_empty());
    }

    #[test]
    fn classes() {
        assert!(Refusal::limit("l").class == FailureClass::Limit);
        assert!(Refusal::threw("t").class == FailureClass::Threw);
        assert!(Refusal::unreadable("u").class == FailureClass::CallUnreadable);
        let within = Refusal::limit("more than writes_max").within("[handle] .a");
        assert!(within.text == "[handle] .a: more than writes_max");
        assert!(within.class == FailureClass::Limit);
    }
}
