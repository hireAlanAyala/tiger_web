//! The randomness a handler is given (`ctx.random`): values drawn by name
//! from the operation's seed, which every CALL of the operation carries.
//! The derivation is the server's (`src/framework/handler_random.zig`,
//! `docs/internal/decision-handler-random.md`), the TypeScript SDK's
//! (`packages/ts/src/random.ts`) and this; all three pass
//! `packages/vectors/random_vectors.json`.
//!
//! ```text
//! block(kind, name, counter) = HMAC-SHA256(key = seed,
//!     message = [kind] ++ u16_be(len(name)) ++ name ++ u32_be(counter))
//!
//! id(name)        kind 1: the first 16 bytes of block(1, name, 0), as a
//!                 number most significant first (counter 1, 2, 3 while
//!                 they are all zero)
//! bytes(name)     kind 2: the first N bytes of block(2, name, 0) ++ ...
//! int(name, n)    kind 3: the first 8 bytes of block(3, name, 0),
//!                 big-endian, mod n
//! ```
//!
//! Nothing is kept between draws: the same draw gives the same value in
//! every phase of one operation, and every run of it. A `Random` is made
//! for each CALL from that CALL's seed. A draw that breaks a limit panics,
//! at the caller's line, naming the limit.

use crate::id::Id;
use crate::protocol_generated::{
    RANDOM_BYTES_MAX, RANDOM_ID_COUNTERS_MAX, RANDOM_INT_BOUND_MAX, RANDOM_NAME_MAX,
    RANDOM_SEED_SIZE, RandomKind,
};
use crate::sha256::{DIGEST_SIZE, HmacSha256};

/// An operation's randomness: its seed, and nothing else.
#[derive(Clone, Copy, Debug)]
pub struct Random {
    seed: [u8; RANDOM_SEED_SIZE],
}

impl Random {
    /// The randomness of a CALL, from the seed it carries.
    pub const fn from_seed(seed: [u8; RANDOM_SEED_SIZE]) -> Random {
        Random { seed }
    }

    /// An id, never zero, drawn by `name`.
    #[track_caller]
    pub fn id(&self, name: &str) -> Id {
        name_check("id", name);
        let mut counter: u32 = 0;
        loop {
            assert!((counter as usize) < RANDOM_ID_COUNTERS_MAX);
            let block = self.block(RandomKind::Id, name, counter);
            let mut first = [0u8; 16];
            first.copy_from_slice(&block[..16]);
            if let Some(id) = Id::new(u128::from_be_bytes(first)) {
                return id;
            }
            counter += 1;
        }
    }

    /// An integer from 0 to `n` - 1, drawn by `name`: `n` is 1 to 2^32.
    ///
    /// 64 bits mod `n`, with no rejection loop: the bias is below
    /// n / 2^64, at most 2^-32 (`handler_random.zig`, `int`).
    #[track_caller]
    pub fn int(&self, name: &str, n: u64) -> u32 {
        name_check("int", name);
        if n == 0 || n > RANDOM_INT_BOUND_MAX {
            panic!(
                "random.int: n is 1 to 2^32 ({RANDOM_INT_BOUND_MAX}, random_int_bound_max), \
                 not {n}"
            );
        }
        let block = self.block(RandomKind::Int, name, 0);
        let mut first = [0u8; 8];
        first.copy_from_slice(&block[..8]);
        let value = u32::try_from(u64::from_be_bytes(first) % n).expect("below 2^32");
        assert!(u64::from(value) < n);
        value
    }

    /// `N` bytes drawn by `name`: `N` is 1 to 256, held by the compiler. A
    /// shorter draw is the start of a longer one by the same name.
    ///
    /// ```
    /// let random = kissly::random::Random::from_seed([7; 32]);
    /// let token: [u8; 16] = random.bytes("token");
    /// let longer: [u8; 32] = random.bytes("token");
    /// assert!(token[..] == longer[..16]);
    /// ```
    ///
    /// ```compile_fail
    /// let random = kissly::random::Random::from_seed([7; 32]);
    /// let none: [u8; 0] = random.bytes("token");
    /// ```
    ///
    /// ```compile_fail
    /// let random = kissly::random::Random::from_seed([7; 32]);
    /// let many: [u8; 257] = random.bytes("token");
    /// ```
    #[track_caller]
    pub fn bytes<const N: usize>(&self, name: &str) -> [u8; N] {
        const {
            assert!(N >= 1, "random.bytes: N is 1 to 256 (random_bytes_max)");
            assert!(
                N <= RANDOM_BYTES_MAX,
                "random.bytes: N is 1 to 256 (random_bytes_max)"
            );
        }
        name_check("bytes", name);
        let mut out = [0u8; N];
        let mut filled = 0;
        let mut counter: u32 = 0;
        while filled < N {
            assert!((counter as usize) < RANDOM_BYTES_MAX / DIGEST_SIZE);
            let block = self.block(RandomKind::Bytes, name, counter);
            let take = DIGEST_SIZE.min(N - filled);
            out[filled..filled + take].copy_from_slice(&block[..take]);
            filled += take;
            counter += 1;
        }
        assert!(filled == N);
        out
    }

    fn block(&self, kind: RandomKind, name: &str, counter: u32) -> [u8; DIGEST_SIZE] {
        assert!(!name.is_empty() && name.len() <= RANDOM_NAME_MAX);
        let length = u16::try_from(name.len()).expect("RANDOM_NAME_MAX fits in a u16");
        HmacSha256::new(&self.seed)
            .update(&[kind as u8])
            .update(&length.to_be_bytes())
            .update(name.as_bytes())
            .update(&counter.to_be_bytes())
            .finish()
    }
}

/// A name is 1 to `RANDOM_NAME_MAX` bytes of UTF-8 (a `&str` is UTF-8).
#[track_caller]
fn name_check(draw: &str, name: &str) {
    if name.is_empty() || name.len() > RANDOM_NAME_MAX {
        panic!(
            "random.{draw}: a name is 1 to {RANDOM_NAME_MAX} bytes of UTF-8 \
             (random_name_max), not {}",
            name.len()
        );
    }
}

#[cfg(test)]
mod tests {
    use super::Random;
    use crate::protocol_generated::{RANDOM_INT_BOUND_MAX, RANDOM_NAME_MAX};

    const SEED: [u8; 32] = [0x5a; 32];

    #[test]
    fn the_same_draw_the_same_value() {
        let random = Random::from_seed(SEED);
        assert!(random.id("order") == random.id("order"));
        assert!(random.int("die", 6) == random.int("die", 6));
        assert!(random.bytes::<32>("token") == random.bytes::<32>("token"));
        assert!(random.id("a") != random.id("b"));
        assert!(random.id("x").get().to_be_bytes() != random.bytes::<16>("x"));
        let other = Random::from_seed([0x5b; 32]);
        assert!(other.id("order") != random.id("order"));
    }

    #[test]
    fn names_at_their_limits() {
        let random = Random::from_seed(SEED);
        random.id("x");
        random.id(&"n".repeat(RANDOM_NAME_MAX));
        // 32 characters of two bytes each: 64 bytes.
        random.id(&"é".repeat(32));
        assert!(random.int("x", 1) == 0);
        random.int("x", RANDOM_INT_BOUND_MAX);
        random.bytes::<1>("x");
        random.bytes::<256>("x");
    }

    #[test]
    #[should_panic(
        expected = "random.id: a name is 1 to 64 bytes of UTF-8 (random_name_max), not 0"
    )]
    fn an_empty_name() {
        Random::from_seed(SEED).id("");
    }

    #[test]
    #[should_panic(expected = "(random_name_max), not 65")]
    fn a_name_of_65_bytes() {
        Random::from_seed(SEED).id(&"n".repeat(65));
    }

    #[test]
    #[should_panic(expected = "(random_name_max), not 66")]
    fn a_name_of_33_characters_and_66_bytes() {
        Random::from_seed(SEED).bytes::<4>(&"é".repeat(33));
    }

    #[test]
    #[should_panic(
        expected = "random.int: n is 1 to 2^32 (4294967296, random_int_bound_max), not 0"
    )]
    fn int_with_n_0() {
        Random::from_seed(SEED).int("x", 0);
    }

    #[test]
    #[should_panic(expected = "random_int_bound_max), not 4294967297")]
    fn int_with_n_past_2_to_the_32() {
        Random::from_seed(SEED).int("x", RANDOM_INT_BOUND_MAX + 1);
    }
}
