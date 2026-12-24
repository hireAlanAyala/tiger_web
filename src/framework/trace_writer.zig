/// Size-limited trace writer. Wraps a file writer and stops writing
/// when the byte limit is reached. The tracer sees a normal AnyWriter —
/// it doesn't know about the limit. The tracer writes each event with one
/// write, and a write is kept whole or not at all: the first that does
/// not fit is dropped, and every one after it, so the file ends with the
/// last whole event and is never more than the limit. The caller checks
/// `limit_reached` to know when to stop tracing.
///
/// TB principle: put a limit on everything. No unbounded files.
const std = @import("std");
const assert = std.debug.assert;

pub const TraceWriter = struct {
    inner: std.fs.File.Writer,
    bytes_written: u64,
    max_bytes: u64,
    /// A write did not fit: the file is as full as it gets.
    full: bool,

    pub fn init(file: std.fs.File, max_bytes: u64) TraceWriter {
        assert(max_bytes > 0);
        return .{
            .inner = file.writer(),
            .bytes_written = 0,
            .max_bytes = max_bytes,
            .full = false,
        };
    }

    pub fn limit_reached(self: *const TraceWriter) bool {
        assert(self.bytes_written <= self.max_bytes);
        return self.full or self.bytes_written == self.max_bytes;
    }

    fn write(ctx: *const anyopaque, bytes: []const u8) anyerror!usize {
        const self: *TraceWriter = @constCast(@ptrCast(@alignCast(ctx)));
        assert(self.bytes_written <= self.max_bytes);
        if (self.full or bytes.len > self.max_bytes - self.bytes_written) {
            self.full = true;
            return bytes.len; // dropped whole: the tracer sees it written
        }
        try self.inner.writeAll(bytes);
        self.bytes_written += bytes.len;
        assert(self.bytes_written <= self.max_bytes);
        return bytes.len;
    }

    pub fn any(self: *TraceWriter) std.io.AnyWriter {
        return .{
            .context = @ptrCast(self),
            .writeFn = write,
        };
    }
};
