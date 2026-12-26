//! The limits a developer can meet, as one table: each names the
//! constant that holds it, says what it bounds in a developer's words
//! and gives the first sentence of why the number is what it is. The
//! reference page of the limits (`reference.zig`, written to
//! docs/guide/reference-limits.md) is this table printed, and the
//! check of the hand-written chapters reads their numbers against it.
//!
//! The values are never written here: an entry takes its value from
//! the constant, so a changed constant changes the page. The whole
//! reasoning stays beside each constant; the sentence here is its
//! first, for someone who writes handlers and not the framework.
//!
//! A constant cannot be missing: every public number of
//! `protocol.zig`, `constants.zig` and `http.zig` is either in `met`
//! or named in `not_met` (the comptime block at the end). A new
//! limit stops the build until someone says which it is.

const std = @import("std");
const assert = std.debug.assert;

const constants = @import("constants.zig");
const failure_record = @import("failure_record.zig");
const files = @import("files.zig");
const http = @import("http.zig");
const http_response = @import("http_response.zig");
const protocol = @import("protocol.zig");

pub const Unit = enum { count, bytes, milliseconds };

/// The sections of the page, in its order.
pub const Group = enum {
    requests,
    pages,
    files,
    database,
    workers,
    crons,
    live,
    sessions,
    failures,

    pub fn title(group: Group) []const u8 {
        return switch (group) {
            .requests => "Requests",
            .pages => "Pages",
            .files => "A project's files",
            .database => "Database",
            .workers => "Workers",
            .crons => "Crons",
            .live => "Live pages",
            .sessions => "Sessions",
            .failures => "The failure record",
        };
    }
};

pub const Limit = struct {
    group: Group,
    /// The constant, as the code names it.
    name: []const u8,
    value: u64,
    unit: Unit,
    /// What it bounds.
    what: []const u8,
    /// Why the number, or what going past it gets: one sentence.
    why: []const u8,
};

/// An entry whose value is the constant `name` of `source`.
fn of(
    comptime group: Group,
    comptime source: type,
    comptime name: []const u8,
    comptime unit: Unit,
    comptime words: struct { what: []const u8, why: []const u8 },
) Limit {
    return .{
        .group = group,
        .name = name,
        .value = @field(source, name),
        .unit = unit,
        .what = words.what,
        .why = words.why,
    };
}

pub const met = [_]Limit{
    // Requests.
    of(.requests, http, "body_max", .bytes, .{
        .what = "A request's body, when the project sets no `body_max`",
        .why = "The default of a project's own limit, which `body_max` in `.tigerweb` sets.",
    }),
    of(.requests, http, "body_max_floor", .bytes, .{
        .what = "The least a project's `body_max` may be",
        .why = "A smaller limit refuses ordinary forms, and is far more likely a slip than a " ++
            "wish.",
    }),
    of(.requests, http, "body_max_ceiling", .bytes, .{
        .what = "The most a project's `body_max` may be",
        .why = "A body's length is two bytes on the wire, so a longer one could not reach a " ++
            "handler.",
    }),
    of(.requests, http, "max_header_size", .bytes, .{
        .what = "A request's line and headers",
        .why = "A request with longer headers is refused, however its bytes arrive, and its " ++
            "sender told so. Nothing sets it.",
    }),
    of(.requests, constants, "refusal_bytes_max", .bytes, .{
        .what = "What a client may still send of a request over a limit and read the page that " ++
            "says so",
        .why = "It is read and dropped; past it the connection is cut, and the browser shows " ++
            "an error of its own.",
    }),
    of(.requests, constants, "refusal_time_max_ms", .milliseconds, .{
        .what = "The time a client has to finish sending a request over a limit and read the " ++
            "page that says so",
        .why = "A connection held longer would be one fewer for everyone else.",
    }),
    of(.requests, constants, "connections_max", .count, .{
        .what = "Connections open at once",
        .why = "Every connection's buffers are allocated when the server starts.",
    }),
    of(.requests, protocol, "sidecar_response_timeout_ms", .milliseconds, .{
        .what = "The time a handler has to answer one call (a route, a prefetch, a handle with " ++
            "its render)",
        .why = "A handler runs synchronously and its process answers one call at a time, so a " ++
            "handler allowed longer would hold every request queued behind it.",
    }),
    of(.requests, constants, "request_deadline_ms", .milliseconds, .{
        .what = "The time a request waits for its turn (a free slot, a sidecar that is " ++
            "starting, the mutation before it) before its last call to a handler",
        .why = "Past it the request is told nothing was applied, and may be sent again; a " ++
            "request that waited longer would be answered after its visitor gave up.",
    }),
    of(.requests, protocol, "frame_max", .bytes, .{
        .what = "One call to a handler (the request and the rows its prefetch read), and one " ++
            "answer (status, writes, dispatches and page)",
        .why = "The query whose rows do not fit fails, and the request with it; an answer over " ++
            "it is refused whole.",
    }),
    of(.requests, protocol, "operation_name_max", .bytes, .{
        .what = "An action's name",
        .why = "The build refuses a longer one, and a worker's failure action is sized to " ++
            "carry the longest.",
    }),

    // Pages.
    .{
        .group = .pages,
        .name = "http_response.page_max",
        .value = http_response.page_max(.large),
        .unit = .bytes,
        .what = "A page a handler renders",
        .why = "A page over a connection's own 64 KiB borrows a 128 KiB buffer; a larger page " ++
            "fills a response the client waits on whole, so paginate.",
    },
    of(.pages, http_response, "stream_page_max", .bytes, .{
        .what = "A live page, as one event of its stream",
        .why = "A stream never borrows a larger buffer: one per stream would be held for the " ++
            "stream's whole life.",
    }),
    of(.pages, protocol, "items_max", .count, .{
        .what = "Pieces a render writes on `page`",
        .why = "A render sends a picture, an instruction or two and a few values.",
    }),
    of(.pages, protocol, "selector_max", .bytes, .{
        .what = "The selector of `page.html(markup, { append: selector })` and `page.remove`",
        .why = "A selector names one element its page marked beforehand, by an id or a class.",
    }),

    // A project's files.
    of(.files, files, "file_size_max", .bytes, .{
        .what = "One file of a project's `assets/`",
        .why = "What a page should make a browser fetch in one piece; a larger file wants " ++
            "ranges and a server made for files, and the build refuses it by name.",
    }),
    of(.files, files, "files_size_max", .bytes, .{
        .what = "A project's files together, as they are served",
        .why = "The files are compiled into the server and held in its memory; the build " ++
            "refuses a project over it, with the sizes.",
    }),
    of(.files, files, "assets_max", .count, .{
        .what = "The files of a project's `assets/`",
        .why = "A project with more is serving a tree, not a page's files; the build refuses " ++
            "it.",
    }),
    of(.files, files, "path_size_max", .bytes, .{
        .what = "A file's address: `/assets/`, its path, the digest and its extension",
        .why = "A path under `assets/` of 200 bytes is deeper than any tree of a page's files; " ++
            "the build refuses a longer name.",
    }),
    of(.files, files, "assets_directories_max", .count, .{
        .what = "The directories under a project's `assets/`",
        .why = "Room for every file in a directory of its own; the build stops listing past " ++
            "it and names the directory it was listing.",
    }),
    of(.files, files, "assets_entries_max", .count, .{
        .what = "Entries under a project's `assets/`: files, directories, links and hidden " ++
            "files",
        .why = "Room for every file and directory and two hidden files beside each " ++
            "directory; the build stops listing past it and names the directory it was " ++
            "listing.",
    }),

    // Database.
    of(.database, protocol, "queries_max", .count, .{
        .what = "Queries one prefetch declares",
        .why = "A page reads a few things; a prefetch that needs more is a design problem for " ++
            "the handler.",
    }),
    of(.database, protocol, "writes_max", .count, .{
        .what = "Writes one handle makes",
        .why = "A handler that needs more is a design problem for the handler, not a cap to " ++
            "raise per project.",
    }),
    of(.database, protocol, "sql_max", .bytes, .{
        .what = "The SQL of one statement",
        .why = "The longest statement a handler writes by hand is far shorter.",
    }),
    of(.database, protocol, "parameters_max", .count, .{
        .what = "Parameters of one statement",
        .why = "The count is one byte on the wire and in the log.",
    }),
    of(.database, protocol, "columns_max", .count, .{
        .what = "Columns of a query's rows",
        .why = "A query of more fails.",
    }),
    of(.database, protocol, "column_name_max", .bytes, .{
        .what = "A column's name in a query's rows",
        .why = "A longer name read from the database fails the query.",
    }),
    of(.database, protocol, "cell_value_max", .bytes, .{
        .what = "One text or blob value, read or written",
        .why = "One limit for reading and writing, so that anything a write stores, a read " ++
            "returns.",
    }),
    of(.database, protocol, "declarations_max", .bytes, .{
        .what = "The queries a prefetch declares when it runs (two trips), encoded: SQL and " ++
            "parameter values",
        .why = "Sixteen queries of the longest SQL, each with a 4,000-character search bound, " ++
            "fit.",
    }),

    // Workers.
    of(.workers, protocol, "dispatches_per_handle_max", .count, .{
        .what = "Workers one handle dispatches",
        .why = "A handle whose dispatches do not fit is refused, nothing applied.",
    }),
    of(.workers, protocol, "submitted_dispatches_max", .count, .{
        .what = "Workers dispatched by the action a worker names, or by its failure " ++
            "action",
        .why = "It takes the worker's place, so it never waits for room; more is a " ++
            "request's or a cron's to dispatch.",
    }),
    of(.workers, protocol, "worker_name_max", .bytes, .{
        .what = "A worker's name",
        .why = "The SDK refuses a longer one at the call.",
    }),
    of(.workers, protocol, "worker_args_max", .bytes, .{
        .what = "What a dispatch gives its worker: a 16-byte id, then its data as JSON",
        .why = "The SDK refuses more at the call, where the server would refuse it at the " ++
            "answer.",
    }),
    of(.workers, protocol, "worker_result_max", .bytes, .{
        .what = "The data a worker gives the action it names",
        .why = "It arrives as that action's body, so the project's `body_max` must hold it.",
    }),
    of(.workers, protocol, "worker_failure_body_max", .bytes, .{
        .what = "The body of a worker's failure action",
        .why = "The framework makes room for it whatever the project's `body_max`, so no " ++
            "setting changes for it.",
    }),
    of(.workers, protocol, "worker_queries_max", .count, .{
        .what = "Queries one worker's run makes",
        .why = "A worker that asks for one more has failed.",
    }),
    of(.workers, protocol, "worker_timeout_min_ms", .milliseconds, .{
        .what = "The least a worker's `// timeout` may be",
        .why = "The smallest the directive can say.",
    }),
    of(.workers, protocol, "worker_timeout_max_ms", .milliseconds, .{
        .what = "The most a worker's `// timeout` may be",
        .why = "A running worker holds a worker process and one of the places for dispatches " ++
            "for as long as it runs, and both are shared by every worker.",
    }),
    of(.workers, protocol, "worker_stop_grace_ms", .milliseconds, .{
        .what = "The time a worker past its timeout has to stop before its process is killed",
        .why = "The patience the server has for any answer from handler code, one number.",
    }),
    of(.workers, protocol, "in_flight_workers_max", .count, .{
        .what = "Dispatches held at once: waiting, running, or waiting for the action of " ++
            "their end",
        .why = "A request's or a cron's handle whose dispatches do not fit is refused, " ++
            "nothing applied.",
    }),
    of(.workers, constants, "held_max", .count, .{
        .what = "Dispatches held past those in flight: their failure action was refused, " ++
            "or lost twice, and they wait for new handler code or a restart",
        .why = "One worker's broken failure action cannot take the places every other " ++
            "worker needs; past these, held dispatches take places of those in flight.",
    }),
    of(.workers, constants, "submitted_lost_max", .count, .{
        .what = "Times an action submitted for a dispatch may be lost (its process closed, " ++
            "its time ran out) before the loss is taken for its own doing",
        .why = "One loss can be an accident of a process many actions share; a second for " ++
            "the same dispatch is not.",
    }),
    of(.workers, constants, "worker_processes_default", .count, .{
        .what = "Worker processes, when `--workers` is not given",
        .why = "A project's workers mostly wait on an outside service, so a few cover ordinary " ++
            "traffic.",
    }),
    of(.workers, protocol, "worker_processes_max", .count, .{
        .what = "The most `--workers` may be",
        .why = "A run holds one of the places for dispatches, so a process past that many " ++
            "could never run.",
    }),

    // Crons.
    of(.crons, protocol, "crons_max", .count, .{
        .what = "Crons in a project",
        .why = "The server runs one cron at a time, so the last of them waits for all the " ++
            "others.",
    }),
    of(.crons, protocol, "cron_interval_min_ms", .milliseconds, .{
        .what = "The least a cron's `// every` may be",
        .why = "The smallest the directive can say.",
    }),
    of(.crons, protocol, "cron_interval_max_ms", .milliseconds, .{
        .what = "The most a cron's `// every` may be",
        .why = "The schedule is not kept across a restart, so a longer interval would promise " ++
            "a period the server does not keep.",
    }),
    of(.crons, protocol, "cron_backoff_max_ms", .milliseconds, .{
        .what = "The longest wait after a cron's run failed, unless its interval is longer",
        .why = "A cron whose cause has passed resumes within minutes, unattended.",
    }),

    // Live pages.
    of(.live, constants, "live_streams_max", .count, .{
        .what = "Live pages open at once",
        .why = "Half the connections, so streams can never shut out the requests the pages " ++
            "themselves make.",
    }),
    of(.live, constants, "live_streams_per_visitor_max", .count, .{
        .what = "Live pages one visitor holds",
        .why = "A browser opens at most 6 connections to a host, and 2 are left for the page's " ++
            "own requests.",
    }),
    of(.live, constants, "live_render_gap_ms", .milliseconds, .{
        .what = "The least time between two renders of one live page",
        .why = "A change is seen within half a second, about as soon as a reader notices.",
    }),
    of(.live, constants, "live_lifetime_ms", .milliseconds, .{
        .what = "How long a live page's stream lasts before the browser opens it again",
        .why = "Places rotate, and the visitor's cookie is read again when it reopens.",
    }),
    of(.live, constants, "live_heartbeat_ms", .milliseconds, .{
        .what = "The longest a live page's stream is silent",
        .why = "Proxies close a connection idle for long; this is half the shortest common " ++
            "idle limit.",
    }),

    // Sessions.
    of(.sessions, constants, "session_lifetime_ms", .milliseconds, .{
        .what = "How long a sign-in lasts",
        .why = "A month is the longest a stolen copy of the cookie is good for even when no " ++
            "one revokes it.",
    }),
    of(.sessions, constants, "auth_key_length", .bytes, .{
        .what = "The key in `SECRET_KEY`, which signs cookies and seeds handlers' randomness",
        .why = "The server refuses to start with a key of any other length.",
    }),

    // The failure record.
    of(.failures, failure_record, "slots_default", .count, .{
        .what = "Failures kept, when `--failures` is not given",
        .why = "The newest are kept; each has its room reserved on the disk at start.",
    }),
    of(.failures, failure_record, "slots_development", .count, .{
        .what = "Records `tiger-web dev` keeps, calls and failures together",
        .why = "Successes share the ring there, so it is larger.",
    }),
    of(.failures, failure_record, "slots_max", .count, .{
        .what = "The most `--failures` may be",
        .why = "It bounds the scan at start and the disk a server reserves.",
    }),
};

/// The public numbers of the three files that are not limits a
/// developer meets: sizes of the framework's own machinery, layouts,
/// versions, and intervals no handler or flag can reach.
const not_met = [_][]const u8{
    // protocol.zig
    "failure_text_max",
    "function_name_max",
    "worker_failure_ended_longest",
    "worker_result_payload_max",
    "protocol_version",
    // constants.zig
    "sidecar_count",
    "pending_dispatches_max",
    "pipeline_slots_max",
    "response_large_buffers_max",
    "session_issued_ahead_max_ms",
    "revocations_cache_max",
    "live_streams_per_visitor_open_max",
    "tick_ms",
    "rtt_multiple",
    "releases_max",
    "multiversion_poll_interval_ms",
    "multiversion_binary_size_max",
    "metrics_interval_ms",
    "live_rerender_wait_factor",
    "live_rerender_failures_max",
    "live_pause_min_ms",
    "live_pause_max_ms",
    "live_send_max_ms",
    "live_session_window_ms",
    "live_session_changes_max",
    "live_session_retry_ms",
    "live_backoff_min_ms",
    "live_backoff_max_ms",
    "live_overdue_ms",
    "live_refusal_window_ms",
    "live_retry_per_refusal_ms",
    "live_retry_min_ms",
    "live_retry_max_ms",
    "live_refusal_bucket_ms",
    "live_ending_hold_ms",
    "refusal_quiet_max_ms",
    "live_spread_percent",
    // http.zig
    "request_size_min",
    "send_buf_max",
    "response_large_max",
};

fn met_find(comptime name: []const u8) ?Limit {
    for (met) |limit| {
        if (std.mem.eql(u8, limit.name, name)) return limit;
    }
    return null;
}

fn not_met_has(comptime name: []const u8) bool {
    for (not_met) |other| {
        if (std.mem.eql(u8, other, name)) return true;
    }
    return false;
}

/// Names that are not limits by what they end with: a count of ticks
/// derived from a limit in milliseconds, a size or offset of a layout.
fn derived(comptime name: []const u8) bool {
    return std.mem.endsWith(u8, name, "_ticks") or
        std.mem.endsWith(u8, name, "_size") or
        std.mem.endsWith(u8, name, "_offset");
}

/// Every public number of `source` is in `met` (with the constant's
/// value) or in `not_met`, and in one of them only.
fn classified(comptime source: type, comptime source_name: []const u8) void {
    @setEvalBranchQuota(1_000_000);
    for (@typeInfo(source).@"struct".decls) |declaration| {
        const name = declaration.name;
        const number = switch (@typeInfo(@TypeOf(@field(source, name)))) {
            .int, .comptime_int => true,
            else => false,
        };
        if (!number or derived(name)) continue;
        if (met_find(name)) |limit| {
            if (not_met_has(name)) {
                @compileError(source_name ++ ": " ++ name ++ " is in both `met` and `not_met`");
            }
            if (limit.value != @field(source, name)) {
                @compileError(source_name ++ ": " ++ name ++
                    " is not the value its entry in `met` took");
            }
        } else if (!not_met_has(name)) {
            @compileError(source_name ++ ": " ++ name ++ " is a public number that " ++
                "limits.zig does not name: add it to `met` (a limit a developer can meet, " ++
                "with its words) or to `not_met`");
        }
    }
}

comptime {
    classified(protocol, "protocol.zig");
    classified(constants, "constants.zig");
    classified(http, "http.zig");

    // A name in `not_met` is a constant of one of the three files: a
    // constant that is renamed or removed leaves no entry behind.
    for (not_met) |name| {
        if (!@hasDecl(protocol, name) and !@hasDecl(constants, name) and !@hasDecl(http, name)) {
            @compileError("limits.zig: `not_met` names " ++ name ++ ", which no file declares");
        }
    }
    // The page's sections are the table's order.
    var group_last: Group = met[0].group;
    for (met, 0..) |limit, index| {
        assert(@intFromEnum(limit.group) >= @intFromEnum(group_last));
        group_last = limit.group;
        assert(limit.what.len > 0);
        assert(limit.why.len > 0);
        assert(limit.why[limit.why.len - 1] == '.');
        for (met[0..index]) |other| assert(!std.mem.eql(u8, other.name, limit.name));
    }
}

test "limits: a developer's limits are the constants' values" {
    try std.testing.expectEqual(@as(u64, 21), met_find("writes_max").?.value);
    try std.testing.expectEqual(@as(u64, 130_560), met_find("http_response.page_max").?.value);
    try std.testing.expect(met_find("tick_ms") == null);
}
