//! SHA-256 (FIPS 180-4) and HMAC-SHA256 (RFC 2104), for the handlers'
//! randomness: each value is drawn from an HMAC under the operation's seed
//! (`random.rs`, `handler_random.zig`).
//!
//! The 64 round constants and the 8 initial words are computed by the
//! compiler as the standard defines them (the first 32 bits of the
//! fractional parts of the cube roots of the first 64 primes, and of the
//! square roots of the first 8), never typed; then the digest of "abc" is
//! checked at compile time against the standard's own example. A wrong
//! constant does not build.

/// The bytes of a digest.
pub const DIGEST_SIZE: usize = 32;
/// The bytes of a block, and of an HMAC key's pad.
pub const BLOCK_SIZE: usize = 64;

const PRIMES: [u128; 64] = primes_make();
const ROUND_CONSTANTS: [u32; 64] = round_constants_make();
const INITIAL: [u32; 8] = initial_make();

/// The first 64 primes, by trial division.
const fn primes_make() -> [u128; 64] {
    let mut primes = [0u128; 64];
    let mut count = 0;
    let mut candidate: u128 = 2;
    while count < 64 {
        let mut prime = true;
        let mut index = 0;
        while index < count {
            if candidate.is_multiple_of(primes[index]) {
                prime = false;
                break;
            }
            index += 1;
        }
        if prime {
            primes[count] = candidate;
            count += 1;
        }
        candidate += 1;
    }
    primes
}

/// The largest r with r^power <= value, for power 2 or 3, by bisection.
const fn root_floor(value: u128, power: u32) -> u128 {
    // value < 2^106 here (a prime below 2^9, shifted by 96 at most): a
    // square root is below 2^53 and a cube root below 2^36, so neither
    // bound raised to its power overflows.
    assert!(value < 1 << 106);
    assert!(power == 2 || power == 3);
    let mut low: u128 = 0;
    let mut high: u128 = if power == 2 { 1 << 54 } else { 1 << 36 };
    while high - low > 1 {
        let middle = low + (high - low) / 2;
        let mut raised: u128 = 1;
        let mut times = 0;
        while times < power {
            raised *= middle;
            times += 1;
        }
        if raised <= value {
            low = middle;
        } else {
            high = middle;
        }
    }
    low
}

/// floor(cbrt(p) * 2^32) = floor(cbrt(p * 2^96)); its low 32 bits are
/// the first 32 bits of the fractional part.
const fn round_constants_make() -> [u32; 64] {
    let mut constants = [0u32; 64];
    let mut index = 0;
    while index < 64 {
        constants[index] = root_floor(PRIMES[index] << 96, 3) as u32;
        index += 1;
    }
    constants
}

/// floor(sqrt(p) * 2^32) = floor(sqrt(p * 2^64)), its low 32 bits.
const fn initial_make() -> [u32; 8] {
    let mut words = [0u32; 8];
    let mut index = 0;
    while index < 8 {
        words[index] = root_floor(PRIMES[index] << 64, 2) as u32;
        index += 1;
    }
    words
}

// The self-test, at compile time: FIPS 180-4's example B.1, "abc".
const _: () = {
    let expected: [u8; DIGEST_SIZE] = [
        0xba, 0x78, 0x16, 0xbf, 0x8f, 0x01, 0xcf, 0xea, 0x41, 0x41, 0x40, 0xde, 0x5d, 0xae, 0x22,
        0x23, 0xb0, 0x03, 0x61, 0xa3, 0x96, 0x17, 0x7a, 0x9c, 0xb4, 0x10, 0xff, 0x61, 0xf2, 0x00,
        0x15, 0xad,
    ];
    let digest = Sha256::new().update(b"abc").finish();
    let mut index = 0;
    while index < DIGEST_SIZE {
        assert!(digest[index] == expected[index]);
        index += 1;
    }
};

/// A SHA-256 being computed over bytes given in pieces.
#[derive(Clone, Copy, Debug)]
pub struct Sha256 {
    state: [u32; 8],
    block: [u8; BLOCK_SIZE],
    /// The bytes of `block` filled.
    filled: usize,
    /// Every byte given, in all.
    length: u64,
}

impl Sha256 {
    /// The digest of no bytes yet.
    pub const fn new() -> Sha256 {
        Sha256 {
            state: INITIAL,
            block: [0; BLOCK_SIZE],
            filled: 0,
            length: 0,
        }
    }

    /// The digest with `bytes` added after what it has seen.
    pub const fn update(mut self, bytes: &[u8]) -> Sha256 {
        let mut index = 0;
        while index < bytes.len() {
            self.block[self.filled] = bytes[index];
            self.filled += 1;
            index += 1;
            if self.filled == BLOCK_SIZE {
                self.state = compress(self.state, &self.block);
                self.filled = 0;
            }
        }
        self.length += bytes.len() as u64;
        self
    }

    /// The digest of every byte given.
    pub const fn finish(mut self) -> [u8; DIGEST_SIZE] {
        assert!(self.length < 1 << 61);
        let bits = self.length * 8;
        // The padding: a one bit, zeros, then the length in bits.
        self.block[self.filled] = 0x80;
        self.filled += 1;
        if self.filled > BLOCK_SIZE - 8 {
            while self.filled < BLOCK_SIZE {
                self.block[self.filled] = 0;
                self.filled += 1;
            }
            self.state = compress(self.state, &self.block);
            self.filled = 0;
        }
        while self.filled < BLOCK_SIZE - 8 {
            self.block[self.filled] = 0;
            self.filled += 1;
        }
        let length = bits.to_be_bytes();
        let mut index = 0;
        while index < 8 {
            self.block[BLOCK_SIZE - 8 + index] = length[index];
            index += 1;
        }
        self.state = compress(self.state, &self.block);
        let mut digest = [0u8; DIGEST_SIZE];
        let mut word = 0;
        while word < 8 {
            let bytes = self.state[word].to_be_bytes();
            let mut byte = 0;
            while byte < 4 {
                digest[word * 4 + byte] = bytes[byte];
                byte += 1;
            }
            word += 1;
        }
        digest
    }
}

impl Default for Sha256 {
    fn default() -> Sha256 {
        Sha256::new()
    }
}

/// FIPS 180-4, 6.2.2: one block into the state.
const fn compress(state: [u32; 8], block: &[u8; BLOCK_SIZE]) -> [u32; 8] {
    let mut schedule = [0u32; 64];
    let mut t = 0;
    while t < 16 {
        schedule[t] = u32::from_be_bytes([
            block[t * 4],
            block[t * 4 + 1],
            block[t * 4 + 2],
            block[t * 4 + 3],
        ]);
        t += 1;
    }
    while t < 64 {
        let s0 = schedule[t - 15].rotate_right(7)
            ^ schedule[t - 15].rotate_right(18)
            ^ (schedule[t - 15] >> 3);
        let s1 = schedule[t - 2].rotate_right(17)
            ^ schedule[t - 2].rotate_right(19)
            ^ (schedule[t - 2] >> 10);
        schedule[t] = schedule[t - 16]
            .wrapping_add(s0)
            .wrapping_add(schedule[t - 7])
            .wrapping_add(s1);
        t += 1;
    }
    let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut h] = state;
    t = 0;
    while t < 64 {
        let sum1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
        let choose = (e & f) ^ (!e & g);
        let temporary1 = h
            .wrapping_add(sum1)
            .wrapping_add(choose)
            .wrapping_add(ROUND_CONSTANTS[t])
            .wrapping_add(schedule[t]);
        let sum0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
        let majority = (a & b) ^ (a & c) ^ (b & c);
        let temporary2 = sum0.wrapping_add(majority);
        h = g;
        g = f;
        f = e;
        e = d.wrapping_add(temporary1);
        d = c;
        c = b;
        b = a;
        a = temporary1.wrapping_add(temporary2);
        t += 1;
    }
    [
        state[0].wrapping_add(a),
        state[1].wrapping_add(b),
        state[2].wrapping_add(c),
        state[3].wrapping_add(d),
        state[4].wrapping_add(e),
        state[5].wrapping_add(f),
        state[6].wrapping_add(g),
        state[7].wrapping_add(h),
    ]
}

/// The SHA-256 of `bytes`.
pub const fn digest(bytes: &[u8]) -> [u8; DIGEST_SIZE] {
    Sha256::new().update(bytes).finish()
}

/// An HMAC-SHA256 being computed over a message given in pieces.
#[derive(Clone, Copy, Debug)]
pub struct HmacSha256 {
    inner: Sha256,
    /// The key, as a block, each byte with 0x5c: the outer hash's start.
    key_outer: [u8; BLOCK_SIZE],
}

impl HmacSha256 {
    /// The MAC under `key` of no message yet. A key longer than a block
    /// is its digest, as RFC 2104 has it.
    pub const fn new(key: &[u8]) -> HmacSha256 {
        let mut key_block = [0u8; BLOCK_SIZE];
        if key.len() > BLOCK_SIZE {
            let key_digest = digest(key);
            let mut index = 0;
            while index < DIGEST_SIZE {
                key_block[index] = key_digest[index];
                index += 1;
            }
        } else {
            let mut index = 0;
            while index < key.len() {
                key_block[index] = key[index];
                index += 1;
            }
        }
        let mut key_inner = [0u8; BLOCK_SIZE];
        let mut key_outer = [0u8; BLOCK_SIZE];
        let mut index = 0;
        while index < BLOCK_SIZE {
            key_inner[index] = key_block[index] ^ 0x36;
            key_outer[index] = key_block[index] ^ 0x5c;
            index += 1;
        }
        HmacSha256 {
            inner: Sha256::new().update(&key_inner),
            key_outer,
        }
    }

    /// The MAC with `bytes` added to the message.
    pub const fn update(mut self, bytes: &[u8]) -> HmacSha256 {
        self.inner = self.inner.update(bytes);
        self
    }

    /// The MAC of the whole message.
    pub const fn finish(self) -> [u8; DIGEST_SIZE] {
        let inner = self.inner.finish();
        Sha256::new()
            .update(&self.key_outer)
            .update(&inner)
            .finish()
    }
}

/// The HMAC-SHA256 of `message` under `key`.
pub const fn hmac(key: &[u8], message: &[u8]) -> [u8; DIGEST_SIZE] {
    HmacSha256::new(key).update(message).finish()
}

#[cfg(test)]
mod tests {
    use super::{INITIAL, ROUND_CONSTANTS, Sha256, digest};

    #[test]
    fn constants_as_the_standard_prints_them() {
        // FIPS 180-4, 4.2.2 and 5.3.3: the first and last of each, a
        // check that the derivation is the standard's and not only
        // consistent with the one example above.
        assert!(ROUND_CONSTANTS[0] == 0x428a_2f98);
        assert!(ROUND_CONSTANTS[63] == 0xc671_78f2);
        assert!(INITIAL[0] == 0x6a09_e667);
        assert!(INITIAL[7] == 0x5be0_cd19);
    }

    #[test]
    fn pieces_and_whole_agree() {
        // Across every block boundary of a message of three blocks.
        let bytes: Vec<u8> = (0..200u8).collect();
        let whole = digest(&bytes);
        for split in 0..=bytes.len() {
            let (first, second) = bytes.split_at(split);
            assert!(Sha256::new().update(first).update(second).finish() == whole);
        }
    }

    #[test]
    fn every_length_around_the_padding() {
        // Lengths where the length field does and does not fit after
        // the one bit: each must differ from its neighbours.
        let bytes = [0x61u8; 130];
        let mut previous = digest(&[]);
        for length in 1..=bytes.len() {
            let current = digest(&bytes[..length]);
            assert!(current != previous);
            previous = current;
        }
    }
}
