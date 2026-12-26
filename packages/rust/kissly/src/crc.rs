//! CRC-32 as the wire carries it: ISO-HDLC, the one zlib, Zig's
//! `std.hash.crc.Crc32` and Node's `zlib.crc32` compute (reflected
//! polynomial `0xEDB88320`, both ends inverted). The shared memory's
//! frames carry the CRC of their length, four bytes little-endian, then
//! of their bytes (`frame`, as `shm_layout.crc_frame`); READY's registry
//! checksum is the plain CRC of the registry's canonical form.
//!
//! The table is computed by the compiler from the polynomial, never
//! typed, and checked at compile time against the standard's check value:
//! a table that is wrong does not build.

use crate::protocol_generated::FRAME_MAX;

/// The polynomial, reflected (`primitives.json`, `crc.polynomial`).
pub const POLYNOMIAL: u32 = 0xEDB8_8320;

/// The value of each byte, one per entry.
const TABLE: [u32; 256] = table_make();

const fn table_make() -> [u32; 256] {
    let mut table = [0u32; 256];
    let mut index = 0;
    while index < 256 {
        let mut value = index as u32;
        let mut bit = 0;
        while bit < 8 {
            value = if value & 1 == 1 {
                (value >> 1) ^ POLYNOMIAL
            } else {
                value >> 1
            };
            bit += 1;
        }
        table[index] = value;
        index += 1;
    }
    table
}

// The table's self-test, at compile time. The first and the 128th
// entries follow from the polynomial alone (0, and the polynomial); the
// check value is the catalogue's for "123456789", the one every CRC-32
// of this kind is held to.
const _: () = {
    assert!(TABLE[0] == 0);
    assert!(TABLE[128] == POLYNOMIAL);
    assert!(checksum(b"123456789") == 0xCBF4_3926);
    assert!(checksum(b"") == 0);
};

/// A CRC-32 being computed over bytes given in pieces.
#[derive(Clone, Copy, Debug)]
pub struct Crc32 {
    state: u32,
}

impl Crc32 {
    /// The CRC of no bytes yet.
    pub const fn new() -> Crc32 {
        Crc32 { state: u32::MAX }
    }

    /// The CRC with `bytes` added after what it has seen.
    pub const fn update(self, bytes: &[u8]) -> Crc32 {
        let mut state = self.state;
        let mut index = 0;
        while index < bytes.len() {
            state = TABLE[((state ^ bytes[index] as u32) & 0xff) as usize] ^ (state >> 8);
            index += 1;
        }
        Crc32 { state }
    }

    /// The CRC of every byte given.
    pub const fn finish(self) -> u32 {
        !self.state
    }
}

impl Default for Crc32 {
    fn default() -> Crc32 {
        Crc32::new()
    }
}

/// The CRC-32 of `bytes`.
pub const fn checksum(bytes: &[u8]) -> u32 {
    Crc32::new().update(bytes).finish()
}

/// The CRC of a frame in shared memory: of its length as four bytes
/// little-endian, then of its bytes. A frame is at most `FRAME_MAX`
/// bytes; a longer one is the caller's mistake, not a frame.
pub fn frame(bytes: &[u8]) -> u32 {
    assert!(bytes.len() <= FRAME_MAX);
    let length = u32::try_from(bytes.len()).expect("FRAME_MAX fits in a u32");
    Crc32::new()
        .update(&length.to_le_bytes())
        .update(bytes)
        .finish()
}

#[cfg(test)]
mod tests {
    use super::{Crc32, FRAME_MAX, checksum, frame};

    #[test]
    fn pieces_and_whole_agree() {
        let bytes = b"the quick brown fox jumps over the lazy dog";
        for split in 0..=bytes.len() {
            let (first, second) = bytes.split_at(split);
            assert!(Crc32::new().update(first).update(second).finish() == checksum(bytes));
        }
    }

    #[test]
    fn frame_is_the_length_then_the_bytes() {
        let bytes = [
            0x10, 0x00, 0x00, 0x00, 0x01, 0x00, 0x08, 0x70, 0x72, 0x65, 0x66,
        ];
        let mut prefixed = vec![11, 0, 0, 0];
        prefixed.extend_from_slice(&bytes);
        assert!(frame(&bytes) == checksum(&prefixed));
        assert!(frame(&[]) == checksum(&[0, 0, 0, 0]));
    }

    #[test]
    fn frame_at_its_limit() {
        let bytes = vec![0xa5; FRAME_MAX];
        let mut prefixed = u32::try_from(FRAME_MAX).unwrap().to_le_bytes().to_vec();
        prefixed.extend_from_slice(&bytes);
        assert!(frame(&bytes) == checksum(&prefixed));
    }

    #[test]
    #[should_panic(expected = "FRAME_MAX")]
    fn frame_past_its_limit() {
        frame(&vec![0; FRAME_MAX + 1]);
    }
}
