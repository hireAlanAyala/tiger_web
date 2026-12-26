//! Replay's loop (2.8, 4.12): the project's handlers, as they are now,
//! given recorded CALLs again, as `packages/ts/src/replay.ts` gives them
//! to TypeScript's. `tiger-web replay` starts the binary with the
//! recorded CALLs on standard input and reads the answers from the
//! descriptor `TIGER_WEB_REPLAY_FD` names; each frame, both ways, is
//! `[len: u32 LE][frame]`, and the first this process writes is its
//! READY. Each CALL is answered by `Process::answer`, the one the live
//! process answers its CALLs with: what replay runs is what the
//! server's requests ran. Nothing here opens shared memory or a
//! database, applies a write or runs a worker.

use std::io::{self, Read, Write};

use crate::answer::{self, Ready};
use crate::dispatch::Process;
use crate::protocol_generated::{FRAME_MAX, ProcessRole};

/// Writes `ready`, then answers every CALL read from `input` on
/// `output`, each flushed before the next CALL is read (the server is
/// lockstep), until `input` ends between two frames. A failed CALL's
/// reason goes to standard error, the developer's terminal. The READY
/// is a request process's: the CALLs replay sends are the ones a
/// request process answers (`replay.ts` names process 1).
pub fn replay(
    process: &mut Process,
    ready: &Ready,
    input: &mut dyn Read,
    output: &mut dyn Write,
) -> io::Result<()> {
    assert!(ready.role == ProcessRole::Requests);
    let mut frame = Vec::new();
    answer::ready(&mut frame, ready);
    frame_write(output, &frame)?;
    // The server sends the next CALL once it has this answer: each is
    // flushed before the next is read, or a buffered output deadlocks.
    output.flush()?;
    while frame_read(input, &mut frame)? {
        let answer = process.answer(&frame);
        frame_write(output, answer)?;
        output.flush()?;
        if let Some(refusal) = process.failed() {
            // A closed standard error is no reason to stop replaying.
            _ = writeln!(io::stderr(), "[replay] {refusal}");
        }
    }
    Ok(())
}

fn frame_write(output: &mut dyn Write, frame: &[u8]) -> io::Result<()> {
    let length = u32::try_from(frame.len()).expect("a frame is at most FRAME_MAX");
    output.write_all(&length.to_le_bytes())?;
    output.write_all(frame)
}

/// The next frame into `frame`; false when the input ended before it.
fn frame_read(input: &mut dyn Read, frame: &mut Vec<u8>) -> io::Result<bool> {
    let mut length = [0u8; 4];
    let mut read = 0;
    while read < length.len() {
        let count = match input.read(&mut length[read..]) {
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            count => count?,
        };
        if count == 0 {
            if read == 0 {
                return Ok(false);
            }
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                format!("the input ended after {read} bytes of a frame's length"),
            ));
        }
        read += count;
    }
    let length = usize::try_from(u32::from_le_bytes(length)).expect("a u32 fits");
    if length > FRAME_MAX {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("a frame of {length} bytes; the most is {FRAME_MAX} (frame_max)"),
        ));
    }
    frame.resize(length, 0);
    input.read_exact(frame).map_err(|error| {
        io::Error::new(
            error.kind(),
            format!("the input ended inside a frame of {length} bytes"),
        )
    })?;
    Ok(true)
}
