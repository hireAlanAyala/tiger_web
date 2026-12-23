//! The engine's modules as bytes, for the build tool
//! (`src/client_engine.zig`), which joins them with a project's table
//! into the one file a browser loads. Here because a Zig file embeds
//! only what is under its own directory: `build.zig` gives this file to
//! every binary that holds the client's build, as the module
//! `kissly_engine_sources` (`client_engine_add`).

pub const vendor_morph = @embedFile("src/vendor/morph.js");
pub const signals_script = @embedFile("src/signals_script.js");
pub const wire = @embedFile("src/wire.js");
pub const arrival = @embedFile("src/arrival.js");
pub const engine = @embedFile("src/engine.js");
