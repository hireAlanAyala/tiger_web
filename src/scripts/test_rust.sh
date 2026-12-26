#!/usr/bin/env bash
# The Rust SDK's gate (packages/rust/kissly/): `zig build test-rust`
# runs it, the gates run that, and CI's rust job runs it on x86-64 and
# arm64 Linux.
#
#   1. The toolchain is the pinned one (packages/rust/rust-toolchain.toml,
#      which rustup reads in the crate's directory): any other rustc is
#      refused, never used. A missing toolchain or cargo is a failure,
#      not a skip. Install it with:
#        (cd packages/rust && rustup toolchain install)
#   2. cargo fmt --check
#   3. cargo clippy on the library and its tests, every warning an error
#   4. cargo test: the unit tests, the vector tests (tests/vectors.rs,
#      tests/json_vectors.rs, tests/frame_vectors.rs and
#      tests/value_vectors.rs, against packages/vectors/), html!'s
#      (tests/html.rs), the loop's (tests/dispatch.rs and
#      tests/worker_host.rs, over the project in tests/project/, some in
#      child processes of their own binary), the fuzzers (tests/json_fuzz.rs and
#      tests/boundary_fuzz.rs, their seeds fixed), what each phase may
#      not touch (tests/compile_fail.rs, which compiles tests/compile/
#      with the same rustc) and the doc tests, the compile-fail ones
#      among them
#   5. cargo doc of the crate, every rustdoc warning an error (a broken
#      or private intra-doc link among them)
#
# Offline and locked: the crate has no dependency, so nothing is
# fetched, and a lockfile that is not the committed one fails. The
# developer's RUSTFLAGS and compiler wrappers are shut out, so that what
# runs here is what runs in CI. Output under .zig-cache/, which the
# gates' cache bound covers.
set -eu
cd "$(git rev-parse --show-toplevel)"
root=$(pwd)
crate=packages/rust/kissly

channel=$(sed -n 's/^channel = "\(.*\)"$/\1/p' packages/rust/rust-toolchain.toml)
if [ -z "$channel" ]; then
    echo "test_rust.sh: no channel in packages/rust/rust-toolchain.toml"
    exit 1
fi

unset RUSTFLAGS RUSTDOCFLAGS CARGO_BUILD_RUSTFLAGS CARGO_TARGET_DIR CARGO_BUILD_TARGET
export CARGO_ENCODED_RUSTFLAGS=
export RUSTC_WRAPPER=
export RUSTC_WORKSPACE_WRAPPER=
export CARGO_TERM_COLOR=never

cd "$crate"
if ! command -v cargo >/dev/null 2>&1; then
    echo "test_rust.sh: cargo is not on the PATH. Install rustup, then:"
    echo "    (cd packages/rust && rustup toolchain install)"
    exit 1
fi
version=$(rustc --version) || {
    echo "test_rust.sh: rustc $channel is not installed:"
    echo "    (cd packages/rust && rustup toolchain install)"
    exit 1
}
case "$version" in
    "rustc $channel "*) ;;
    *)
        echo "test_rust.sh: $version, not the pinned $channel (packages/rust/rust-toolchain.toml)."
        echo "Run cargo through rustup, which reads the pin, and install it:"
        echo "    (cd packages/rust && rustup toolchain install)"
        exit 1
        ;;
esac
echo "$version"

target=$root/.zig-cache/kissly-target
cargo fmt --check
cargo clippy --offline --locked --all-targets --target-dir "$target" -- -D warnings
cargo test --offline --locked --target-dir "$target"
RUSTDOCFLAGS="-D warnings" cargo doc --offline --locked --no-deps --target-dir "$target"
