//! An id: 128 bits, never zero. In SQL and JSON it is 32 lowercase hex
//! digits; in a frame, 16 bytes little-endian. The hex digits are the
//! number's, most significant first, so `random.id`'s 16 bytes in order
//! are its digits in order.

use std::fmt;
use std::num::NonZeroU128;

/// An id: a number of 128 bits that is not zero.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Id(NonZeroU128);

impl Id {
    /// The id `value`, or none for 0, which is no id.
    pub const fn new(value: u128) -> Option<Id> {
        match NonZeroU128::new(value) {
            Some(value) => Some(Id(value)),
            None => None,
        }
    }

    /// Its number.
    pub const fn get(self) -> u128 {
        self.0.get()
    }
}

/// 32 lowercase hex digits.
impl fmt::Display for Id {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "{:032x}", self.0.get())
    }
}

impl fmt::Debug for Id {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "Id({self})")
    }
}

#[cfg(test)]
mod tests {
    use super::Id;

    #[test]
    fn zero_is_no_id() {
        assert!(Id::new(0).is_none());
        assert!(Id::new(1).map(Id::get) == Some(1));
        assert!(Id::new(u128::MAX).map(Id::get) == Some(u128::MAX));
    }

    #[test]
    fn written_as_32_lowercase_hex_digits() {
        let id = Id::new(0x0123_4567_89ab_cdef_0011_2233_4455_6677).unwrap();
        assert!(id.to_string() == "0123456789abcdef0011223344556677");
        assert!(Id::new(1).unwrap().to_string() == "00000000000000000000000000000001");
        assert!(format!("{id:?}") == "Id(0123456789abcdef0011223344556677)");
    }
}
