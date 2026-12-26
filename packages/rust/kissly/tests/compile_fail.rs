//! What each phase may not touch (design 4.5), held by rustc: each file
//! of `tests/compile/` is compiled against the SDK, and fails with the
//! errors its `// expect:` lines name, each at its line, and no other,
//! in its own file or any other. `project.rs` (`// expect: ok`) is a
//! crate root as the build writes it, glue and all, and builds with
//! every warning an error.
//!
//! The SDK is compiled here first, as an rlib, by the same `rustc` (the
//! pinned one, which rustup reads in this crate), and each fixture to an
//! object file (`--emit=obj`): far enough that an error rustc finds
//! only when it generates code (a constant's assertion, as
//! `ctx.random.bytes::<0>`'s) is found too, which metadata alone does
//! not reach. The fixtures need no cargo and no lockfile. No
//! `trybuild`: the crate has no dependency.

use std::path::{Path, PathBuf};
use std::process::Command;

fn rustc() -> Command {
    let rustc = std::env::var_os("RUSTC").unwrap_or_else(|| "rustc".into());
    let mut command = Command::new(rustc);
    command
        .current_dir(env!("CARGO_MANIFEST_DIR"))
        .args(["--edition", "2024", "--error-format=short"])
        .env_remove("RUSTFLAGS");
    command
}

/// The SDK as an rlib, in a directory of this run's own: code, not
/// metadata alone, so that a fixture's own code is generated against it.
fn sdk(out: &Path) -> PathBuf {
    let rlib = out.join("libkissly.rlib");
    let output = rustc()
        .args([
            "--crate-type",
            "rlib",
            "--crate-name",
            "kissly",
            "--emit=link",
            "src/lib.rs",
            "-o",
        ])
        .arg(&rlib)
        .output()
        .expect("rustc runs");
    assert!(
        output.status.success(),
        "the SDK does not compile:\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    rlib
}

/// A fixture's expected errors: each a line and the start of its text.
fn expected(source: &str) -> Option<Vec<(u32, String)>> {
    let mut expected = Vec::new();
    for line in source.lines() {
        let Some(expect) = line.strip_prefix("// expect: ") else {
            continue;
        };
        if expect == "ok" {
            return None;
        }
        let (number, text) = expect.split_once(": ").expect("// expect: <line>: <error>");
        expected.push((number.parse().expect("a line number"), text.to_owned()));
    }
    assert!(!expected.is_empty(), "a fixture says what it expects");
    Some(expected)
}

/// One line of rustc's short form: `path:line:column: level: text`.
fn located(line: &str) -> Option<(&str, u32, &str)> {
    let (path, rest) = line.split_once(':')?;
    let (number, rest) = rest.split_once(':')?;
    let (column, rest) = rest.split_once(':')?;
    let number = number.parse().ok()?;
    column.parse::<u32>().ok()?;
    Some((path, number, rest.trim_start()))
}

/// The errors rustc reports for `fixture`, each at a line of the
/// fixture, and the text of any error it reports elsewhere.
///
/// An error in another file is the fixture's when a note of its names
/// the fixture's line: a constant's assertion in the SDK fails when the
/// fixture's code instantiates it (`--emit=obj` runs that far), and
/// rustc says where ("the above error was encountered while
/// instantiating"). Any other error in another file is not expected.
fn errors(
    fixture: &Path,
    sdk: &Path,
    out: &Path,
) -> (bool, Vec<(u32, String)>, Vec<String>, String) {
    let output = rustc()
        .args([
            "--crate-type",
            "lib",
            "--crate-name",
            "fixture",
            "--emit=obj",
        ])
        .arg("--extern")
        .arg(format!("kissly={}", sdk.display()))
        .arg("-o")
        .arg(out.join("fixture.o"))
        .arg(fixture)
        .output()
        .expect("rustc runs");
    let stderr = String::from_utf8_lossy(&output.stderr).into_owned();
    let path = fixture.display().to_string();
    let mut found = Vec::new();
    let mut elsewhere: Vec<String> = Vec::new();
    // An error in another file, until a note places it in the fixture.
    let mut pending: Option<String> = None;
    for line in stderr.lines() {
        let Some((file, number, text)) = located(line) else {
            // `error: aborting due to ..` and the like: no place.
            continue;
        };
        if text.starts_with("error") {
            elsewhere.extend(pending.take());
            if file == path {
                found.push((number, text.to_owned()));
            } else {
                pending = Some(text.to_owned());
            }
        } else if file == path
            && text.starts_with("note: the above error was encountered")
            && let Some(error) = pending.take()
        {
            found.push((number, error));
        }
    }
    elsewhere.extend(pending);
    (output.status.success(), found, elsewhere, stderr)
}

#[test]
fn each_phase_is_refused_what_it_may_not_touch() {
    let out = std::env::temp_dir().join(format!("kissly-compile-{}", std::process::id()));
    std::fs::create_dir_all(&out).unwrap();
    let sdk = sdk(&out);
    let mut fixtures: Vec<PathBuf> = std::fs::read_dir("tests/compile")
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .filter(|path| path.extension().is_some_and(|extension| extension == "rs"))
        .collect();
    fixtures.sort();
    assert!(fixtures.len() >= 48, "the fixtures are found");
    for fixture in &fixtures {
        let source = std::fs::read_to_string(fixture).unwrap();
        let (built, found, elsewhere, stderr) = errors(fixture, &sdk, &out);
        assert!(
            elsewhere.is_empty(),
            "{}: an error in another file: {elsewhere:?}\n{stderr}",
            fixture.display()
        );
        let Some(expected) = expected(&source) else {
            assert!(built, "{} should build:\n{stderr}", fixture.display());
            continue;
        };
        assert!(!built, "{} built", fixture.display());
        for (number, text) in &found {
            let wanted = expected
                .iter()
                .any(|(line, start)| line == number && text.starts_with(start));
            assert!(
                wanted,
                "{}:{number}: not expected: {text}\n{stderr}",
                fixture.display()
            );
        }
        for (number, start) in &expected {
            let seen = found
                .iter()
                .any(|(line, text)| line == number && text.starts_with(start));
            assert!(
                seen,
                "{}:{number}: expected {start}\n{stderr}",
                fixture.display()
            );
        }
    }
    std::fs::remove_dir_all(&out).unwrap();
}
