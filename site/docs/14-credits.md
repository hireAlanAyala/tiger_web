# Credits

Kissly stands on the work of others. These projects shaped it most.

- **TigerBeetle:** the model for how Kissly is built. Its rules for safe code, fixed limits, dense assertions, fixed memory and deterministic simulation run through all of Kissly.
- **Rust:** the language Kissly apps are written in, and the model for its CLI and its errors. Clear messages that point at the line and suggest the fix come from Rust.
- **Zig:** the language Kissly's runtime and server are written in. It makes every use of memory explicit, which is how the runtime keeps to fixed memory.
- **Datastar:** the model for live pages. The server sends HTML, and the page keeps up with it, with no second app in the browser.

Thank you to everyone who built them.
