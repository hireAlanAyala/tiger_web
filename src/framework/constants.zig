//! Constants — the single source of truth for architectural limits.
//!
//! Every cross-module constant lives here. Modules import from constants,
//! never derive independently. Follows TigerBeetle's constants.zig exactly:
//!   - Config flattening: build options → public constants
//!   - Derivation: new constants from combinations of other constants
//!   - Validation: comptime blocks assert invariant relationships
//!
//! If a constant is used by more than one module, it belongs here.
//! If a constant is derived from another constant, both belong here.
//! If two constants must maintain a relationship, assert it here.

const std = @import("std");
const assert = std.debug.assert;

// ---------------------------------------------------------------------------
// Build options — flattened from build_options (set per compilation target).
// `sidecar_count` sizes the channel array; whether a sidecar is paired at
// runtime is governed by `Server.sidecar_bus_wired` (set by `wire_sidecar`).
// ---------------------------------------------------------------------------

const build_options = @import("build_options");
const protocol = @import("protocol.zig");

/// Extra paranoia assertions — `if (constants.verify) { ... }` guards.
/// Matches TB's `constants.zig:780` semantics exactly:
///   - Default: ON in Debug, OFF in ReleaseSafe/ReleaseFast
///   - Override: -Dconfig_verify=true (used by fuzz/sim/integration builds)
///
/// This is the discipline that lets a safety-first framework ship
/// ReleaseSafe at production throughput. Cheap scalar asserts always run;
/// expensive O(N) walks (`defer self.invariants()`, `pipeline.verify()`,
/// `list.contains(...)`) are gated by this flag. Earlier tiger-web defined
/// `verify = std.debug.runtime_safety`, which left ReleaseSafe running all
/// paranoia checks unconditionally — a 73% throughput cost vs ReleaseFast.
/// TB's pattern recovers most of that without sacrificing fuzz-mode
/// correctness coverage.
pub const verify = build_options.config_verify;

pub const sidecar_count: u8 = build_options.sidecar_count;

comptime {
    assert(sidecar_count >= 1);
    assert(sidecar_count <= 32); // bounded — pipeline_slots_max derives from this
}

// ---------------------------------------------------------------------------
// Pipeline — concurrent dispatch slots.
// ---------------------------------------------------------------------------

/// Number of concurrent pipeline slots. Decoupled from sidecar_count
/// to allow N slots sharing M connections (N >= M). With async
/// multiplexing, one TS process handles many concurrent requests.
/// Native handlers use every slot too: one staged commit_dispatch
/// loop serves both (`docs/internal/decision-runtime-topology.md`).
/// The default of 4 is reasoned, not measured: see todo.md.
pub const pipeline_slots_max: u8 = build_options.pipeline_slots;

comptime {
    assert(pipeline_slots_max >= 1);
    assert(pipeline_slots_max <= 32); // bounded — trace arrays sized to this
}

// ---------------------------------------------------------------------------
// Responses — the large response buffers.
// ---------------------------------------------------------------------------

/// How many large response buffers (`http.response_large_max`, 128 KiB
/// each) the server allocates at startup (`response_pool.zig`): how
/// many responses with a page over a connection's own send buffer can
/// be in flight at once.
///
/// Why 8: measured 2026-12-09 (`docs/plans/limits.md`). Fast clients
/// never hold a buffer long: no large page was refused at any count
/// from 1 to 32. A client that reads slowly holds its buffer until its
/// response is sent, and 8 covers about 4 of them mid-page at once;
/// with 16 slow clients on a 20 ms link 71% of large pages were
/// refused (43% at 16 buffers, none at 32).
///
/// The bound behind the number: a client that stops reading holds its
/// buffer at most about 92 s. The kernel aborts a connection whose
/// response has made no progress for 90 s (`TCP_USER_TIMEOUT`, set on
/// every accepted connection in `io.zig`), the pending send fails, and
/// the connection gives the buffer back (measured 2026-12-11,
/// `docs/internal/send-stall-findings.md`). The owner held the count at
/// 8 until there was a deadline on a send (2026-12-10); that is the
/// deadline, so 8 stands. What it does not bound: a client that keeps
/// taking a few bytes, each of which starts the 90 s again, holds its
/// buffer as long as it reads. No count is safe from as many such
/// clients as buffers; a larger count only raises that number. Varied for measuring by
/// `-Dresponse-large-buffers` (an option of this repository's build
/// only, as `-Dpipeline-slots` is: a user's project build takes the
/// default).
///
/// What a large page gets when all are held: its handle answer is
/// refused whole when the server reads it, nothing of it applied
/// (`server.zig`, `page_buffer_reserve`), with a warning that names
/// the operation, the page's size and the count.
///
/// What it costs: count × 131,072 bytes on the heap, allocated once:
/// 1 MiB at 8. A connection's own send buffer stays 64 KiB, so 128
/// connections cost what they did (`decision-send-buffer-size.md`).
pub const response_large_buffers_max: u8 = build_options.response_large_buffers;

comptime {
    assert(response_large_buffers_max >= 1);
    // Bounded: the pool's busy set is one word of at most 64 bits.
    assert(response_large_buffers_max <= 64);
}

// ---------------------------------------------------------------------------
// Server — connection pool.
// ---------------------------------------------------------------------------

/// Maximum HTTP connections the server can handle simultaneously.
pub const connections_max: u32 = 128;

comptime {
    assert(connections_max >= 1);
    assert(connections_max <= std.math.maxInt(u32));
    // Must have more connections than pipeline slots — each slot serves
    // one connection, but many connections can be receiving/sending.
    assert(connections_max >= pipeline_slots_max);
}

// ---------------------------------------------------------------------------
// Protocol — binary frame limits.
// ---------------------------------------------------------------------------

/// Maximum payload size for a single CALL/RESULT/QUERY frame.
pub const frame_max: u32 = 256 * 1024; // 256 KB

comptime {
    assert(frame_max >= 1024); // reasonable minimum
    assert(frame_max <= 1024 * 1024); // 1 MB max
}

// HTTP buffer sizes live in framework/http.zig — the single source of truth
// for recv_buf_size, send_buf_max, max_header_size, body_max. Not duplicated
// here because http.zig is imported by everything that needs buffer sizes.

// ---------------------------------------------------------------------------
// Auth — cookie signing.
// ---------------------------------------------------------------------------

/// HMAC-SHA256 key length for cookie signing.
pub const auth_key_length: u32 = 32;

/// How long a sign-in lasts: a cookie that names a user and was issued
/// more than this before the time its request is resolved names nobody
/// (the same visitor, signed out; its cookie is rewritten so).
/// Absolute: a request does not renew it, since a renewal on use lets
/// a copied cookie live as long as it is used. Why 30 days: a shop's
/// customer signs in about once a month at most, and a month is the
/// longest a stolen copy is good for even when no one revokes it. It
/// also bounds the revocations kept (`tiger_web_revoked`): a cutoff
/// older than this can refuse no cookie that has not expired, and is
/// deleted. Who checks: `StateMachine.resolve_identity`.
pub const session_lifetime_ms: i64 = 30 * std.time.ms_per_day;

/// How far after a request's time a cookie's issue time may be and
/// still name its user. The server stamps a cookie with its own clock,
/// so a later stamp means its clock stepped back since (or the key
/// signed for someone else's clock). Accepting it would make the
/// session last past `session_lifetime_ms` by the step; a stamp past
/// this is refused as an expired one is (the visitor kept, signed
/// out). Why 60 s: a clock kept by NTP slews or steps by far less, and
/// a step of more than a minute is rare enough that signing those
/// browsers out is the safe answer. Who checks:
/// `StateMachine.resolve_identity`.
pub const session_issued_ahead_max_ms: i64 = 60 * std.time.ms_per_s;

/// The revocations kept in memory (`revocations.zig`): the cutoffs of
/// this many users, the newest, and below them a floor, the newest
/// cutoff that was dropped. A signed-in cookie issued after the floor
/// whose user has none of them is valid with no read of the database;
/// one issued at or before the floor costs one point read. What it
/// bounds: memory (32 bytes each, 8 KiB) and the scan of a signed-in
/// request's resolution. Why 256: revocations are rare (a password
/// changed, a device signed out, an account closed), so the floor
/// trails the newest by weeks for most shops, and a scan of 256 users
/// costs far less than the cookie's HMAC (measured in
/// `hmac_session_benchmark.zig`). Who checks: `Revocations.committed`.
pub const revocations_cache_max: u32 = 256;

comptime {
    assert(session_lifetime_ms == 2_592_000_000);
    assert(session_issued_ahead_max_ms < session_lifetime_ms);
    assert(revocations_cache_max > 0);
}

// ---------------------------------------------------------------------------
// Timing — tick intervals.
// ---------------------------------------------------------------------------

/// Server tick interval in milliseconds. Authoritative value — `*_ticks`
/// constants below derive from this via `*_ms / tick_ms`. Match the
/// IO.run_for_ns call-site in main.zig (10 * std.time.ns_per_ms).
pub const tick_ms: u32 = 10;

// cp-discipline: from tigerbeetle@5d934474:src/constants.zig:722-732 +
// src/config.zig:120-127. Backoff/RTT constants used by the Timeout
// primitive (cp'd into tiger_web.zig per docs/plans/release.md Phase 2).
// Values verbatim TB; semantics for TigerWeb are MultiversionOS poll
// interval + backoff (TB's are VSR replica round-trip coordination, but
// the math is the same — periodic timer with exponential backoff).
//
// Source values (from TB src/config.zig:120-127):
//   rtt_ms = 300, rtt_max_ms = 60000, backoff_min_ms = 10, backoff_max_ms = 10000.
//   Derived as: ticks = ms / tick_ms.
pub const rtt_ticks: u64 = 300 / tick_ms; // = 30
pub const rtt_max_ticks: u64 = 60000 / tick_ms; // = 6000
pub const rtt_multiple: u8 = 2;
pub const backoff_min_ticks: u64 = 10 / tick_ms; // = 1
pub const backoff_max_ticks: u64 = 10000 / tick_ms; // = 1000

// cp-discipline: from tigerbeetle@5d934474:src/config.zig:169 +
// constants.zig:87-89. Bounded ring size for advertised release versions
// (used by Multiversion bundling — caps how many releases can be bundled
// into a single binary). TB pattern: replica advertises this many in
// ping messages; for us, the same cap applies to bundled-binary slots.
// Value 64 verbatim from TB. The TB assertion at constants.zig:117
// (releases_max * @sizeOf(Release) <= message_body_size_max) is
// TB-VSR-specific; not ported here because we don't gossip releases
// over a message bus.
//
// Renamed from TB's `vsr_releases_max` — the `vsr_` prefix is TB's
// internal namespace and doesn't fit our domain. The MultiversionHeader
// struct field below (multiversion.zig:509) keeps the `vsr_releases_max`
// name because that's the on-disk format inherited from TB; renaming
// the field would diverge from TB's wire format.
pub const releases_max: u32 = 64;

// cp-discipline: from tigerbeetle@5d934474:src/constants.zig:90-113 +
// src/config.zig:142-143. Multiversion bundling size + poll-interval
// constants. Values verbatim TB.
//
// process.multiversion_binary_platform_size_max = 64 MiB (TB config:142)
// multiversion_binary_size_max = 64 MiB * 2 * 2 = 256 MiB (constants:104-105)
// multiversion_poll_interval_ms = 1000ms (TB config:143)
//
// The platform_size_max function takes (macos, debug) options because TB
// has Mac universal binaries (2x size) + debug builds (2x size). For
// MultiversionOS bundling these match TB's same Mac/debug semantics,
// so the function ports verbatim.
//
// Calibration (tiger-web): current `tiger-web` binary measures 11 MiB
// (ReleaseSafe x86_64-linux, measured 2026-05-07). TB's 64 MiB
// per-platform cap fits ~5 versions worth of multiversion-bundled
// past releases at our current size — sufficient runway for the
// upgrade window TB targets (a handful of recent releases, not all
// `releases_max=64`). **Revisit when the binary exceeds ~12 MiB
// (signals room for fewer than 5 bundled versions)** — either bump
// `multiversion_binary_platform_size_max` to 128 * MiB or trim the
// bundling window. TB's value is kept verbatim until that signal
// fires; lowering it now would constrain growth without benefit.
const MiB = 1024 * 1024;

const ProcessConfig = struct {
    multiversion_binary_platform_size_max: u64 = 64 * MiB,
    multiversion_poll_interval_ms: u64 = 1000,
};

const ProcessConfigInstance = ProcessConfig{};

pub fn multiversion_binary_platform_size_max(options: struct { macos: bool, debug: bool }) u64 {
    // {Linux, Windows} get the base value. macOS gets 2x since it has universal binaries. All cases
    // get a further 2x in debug.
    var size_max = ProcessConfigInstance.multiversion_binary_platform_size_max;
    if (options.macos) size_max *= 2;
    if (options.debug) size_max *= 2;
    return size_max;
}

pub const multiversion_binary_size_max =
    ProcessConfigInstance.multiversion_binary_platform_size_max * 2 * 2;

comptime {
    assert(multiversion_binary_platform_size_max(.{
        .macos = true,
        .debug = true,
    }) <= multiversion_binary_size_max);
}

pub const multiversion_poll_interval_ms: u64 = ProcessConfigInstance.multiversion_poll_interval_ms;

/// Disk sector size for Direct I/O alignment (TB pattern).
pub const sector_size: u32 = 4096;

/// CPU cache-line size in bytes. Used for aligned allocations where
/// false-sharing must be avoided and for benchmark buffers aligned to
/// a realistic load boundary. Matches TB's
/// `src/constants.zig:cache_line_size` (= `config.cluster.cache_line_size`
/// = 64 on x86_64 and arm64 — TB's `src/config.zig:154`).
pub const cache_line_size: u16 = 64;

comptime {
    // Bounds check against ISA reality — every mainstream cache-line is
    // between 16 (original ARM) and 256 (some POWER variants). A value
    // outside this range is a typo, not a port to a real architecture.
    assert(cache_line_size >= 16);
    assert(cache_line_size <= 256);
    // Power-of-two — required by alignedAlloc, and true of every
    // real-world cache-line size.
    assert(std.math.isPowerOfTwo(cache_line_size));
    // Cache-line must be large enough to hold an atomic u64 without
    // straddling two lines — the use-case that motivates aligning to
    // it in the first place.
    assert(cache_line_size >= @alignOf(std.atomic.Value(u64)));
}

/// How long a sidecar process has to answer a request's CALL: one
/// limit for every request handler. `protocol.zig` holds it and says
/// why (the build names it). TB pattern: humans reason in ms, the
/// runtime checks ticks; the conversion is the comptime derivation.
pub const sidecar_response_timeout_ms: u32 = protocol.sidecar_response_timeout_ms;
pub const sidecar_response_timeout_ticks: u32 = sidecar_response_timeout_ms / tick_ms;

/// The most a request waits before its last CALL is sent
/// (`docs/plans/client-travel.md`, section 8), through every wait there
/// is: for a pipeline slot, for a sidecar's handshake, and for the
/// mutation turn, before its first CALL and after it (a two-trip
/// mutation waits for the turn between its route and its handle). Each
/// wait alone is unbounded: a slot or the turn is held by requests that
/// keep coming, a handshake by a sidecar that never says READY.
///
/// What it bounds: from the request's first dispatch, the time until it
/// is answered or its last CALL is out. Why 10 s: the browser's engine
/// waits 30 s for a response to start; 10 s of waiting and the two
/// CALLs of `sidecar_response_timeout_ms` (5 s each) leave 10 s for the
/// commit, the send and the network. A request past it is told nothing
/// was changed (cause `request_deadline`) and may be sent again. Who
/// checks: the server, once a tick (`Server.request_deadline_check`).
pub const request_deadline_ms: u32 = 10_000;
pub const request_deadline_ticks: u32 = request_deadline_ms / tick_ms;

comptime {
    assert(request_deadline_ticks * tick_ms == request_deadline_ms);
    // Longer than one CALL's limit: a request that waits behind one
    // stuck CALL is answered by that CALL's end, not by its own deadline.
    assert(request_deadline_ms > sidecar_response_timeout_ms);
    // Within the engine's 30 s to a response's start, with both CALLs.
    assert(request_deadline_ms + 2 * sidecar_response_timeout_ms < 30_000);
}

// The server has no timeout of its own on an HTTP connection; the
// kernel's are set on each one (`io.zig`, `set_tcp_options`), and what
// they close was measured (`docs/internal/send-stall-findings.md`):
// - A response that makes no progress for 90 s (`TCP_USER_TIMEOUT`: the
//   client stopped reading, or vanished): the connection is aborted,
//   92.5 to 94 s measured, its send fails and a borrowed large buffer
//   is given back. A client that keeps reading, however slowly, is not.
// - A connection idle between requests, or one that sent half a request
//   and stopped, is never closed while its peer lives: keepalive probes
//   are answered. One whose peer vanished is closed by the same 90 s.
// TB pattern: the kernel's TCP timeouts, not the tick loop.

/// Log metrics emission interval. Documented in ms; ticks derived.
pub const metrics_interval_ms: u32 = 100_000;
pub const metrics_interval_ticks: u32 = metrics_interval_ms / tick_ms;

comptime {
    // Pair-assertion: derived ticks values round-trip back to the
    // declared milliseconds (within tick granularity).
    assert(sidecar_response_timeout_ticks * tick_ms == sidecar_response_timeout_ms);
    assert(metrics_interval_ticks * tick_ms == metrics_interval_ms);
    assert(sidecar_response_timeout_ticks >= 1);
    assert(metrics_interval_ticks >= 100);
}

// ---------------------------------------------------------------------------
// Crons — scheduled handlers (`cron.zig`).
// ---------------------------------------------------------------------------

/// A cron's interval, the most crons a project may have, and the
/// longest wait after failures: `protocol.zig` holds them and says why
/// each (the build names them). The schedule counts in ticks, as every
/// other timeout of the server does.
pub const crons_max: u8 = protocol.crons_max;
pub const cron_interval_min_ms: u32 = protocol.cron_interval_min_ms;
pub const cron_interval_max_ms: u32 = protocol.cron_interval_max_ms;
pub const cron_interval_min_ticks: u32 = cron_interval_min_ms / tick_ms;
pub const cron_interval_max_ticks: u32 = cron_interval_max_ms / tick_ms;
pub const cron_backoff_max_ticks: u32 = protocol.cron_backoff_max_ms / tick_ms;

comptime {
    // Every interval in range is a whole number of ticks: each is a
    // whole number of seconds.
    assert(1_000 % tick_ms == 0);
    assert(cron_interval_min_ticks * tick_ms == cron_interval_min_ms);
    assert(cron_interval_max_ticks * tick_ms == cron_interval_max_ms);
    assert(cron_backoff_max_ticks * tick_ms == protocol.cron_backoff_max_ms);
    // The longest wait the schedule computes (`cron.zig`) is far below
    // half the range of the tick counter, which wraps: a wait is
    // compared with `-%`, and so is every other timeout of the server.
    assert(cron_interval_max_ticks < (1 << 31) / 100);
    assert(cron_backoff_max_ticks <= cron_interval_max_ticks);
}

// ---------------------------------------------------------------------------
// Live updates — the streams' bookkeeping (`live.zig`).
// `docs/internal/decision-live-updates.md` gives the rules. The server's own limits,
// not a sidecar's: nothing here crosses the wire to it.
// ---------------------------------------------------------------------------

/// The most streams open at once. What it bounds: the streams' table
/// (`live.Streams`, a fixed array allocated with the server), the
/// connections streams may hold, and the scans of it (which stream is
/// re-rendered next, a session change). Why 64: half the connections
/// (`connections_max`), so streams can never shut out the requests
/// the pages themselves make. What the sidecar's time spent on them
/// is held to is `live_rerender_wait_factor`'s, not this number's
/// (measured: 64 streams at 5 ms a render took 64% of the sidecar
/// before that rule). What a stream request past it gets: no place,
/// refused before any handler runs, told to retry later
/// (`live_retry_*`). Who checks: `Streams.open_decide`.
pub const live_streams_max: u8 = 64;

/// The most streams one visitor may hold. Why 4: a browser opens at
/// most 6 connections to a host, and 2 are left for the page's own
/// requests, so a visitor's streams can never starve its own page.
/// What a fifth gets: refused as for no place. Who checks:
/// `Streams.open_decide`.
///
/// A stream being replaced by a request of its key is not counted: it
/// keeps its place until its replacement's first page is sent
/// (`live.Streams.open_decide`), so that a page is never without its
/// stream. That does not open the browser's limit: the engine aborts
/// the old request before it sends the new one, so the browser holds
/// one connection a key, and it is the server alone that still holds
/// the old one. Nor is it without bound: each stream being replaced
/// has one replacement, which is counted, so a visitor holds at most
/// `live_streams_per_visitor_open_max` open streams, and holds the
/// extra ones no longer than a request may take
/// (`request_deadline_ticks`): its replacement is given its page, or
/// fails, or is ended, within that.
pub const live_streams_per_visitor_max: u8 = 4;

/// The most open streams one visitor holds: those counted toward
/// `live_streams_per_visitor_max`, and one being replaced for each.
/// Who checks: `live.Streams.invariants`.
pub const live_streams_per_visitor_open_max: u8 = 2 * live_streams_per_visitor_max;

/// The least time between the end of one render of a stream and the
/// start of its next. What it bounds: how often one stream's page is
/// sent, whatever the rate of writes to the tables it reads: changes
/// within it arrive as one event. Not what the streams cost the
/// sidecar in all: 64 streams at 5 ms a render, each once a gap, took
/// 64% of it (measured with the real sidecar); that is bounded by
/// `live_rerender_wait_factor`. Why 500 ms: a change is seen within
/// half a second, about as soon as a reader notices. Counted from a
/// render's end, so a slow render never brings its stream's next one
/// forward. Who checks: `Streams.next`.
pub const live_render_gap_ms: u32 = 500;

/// After a re-render that took T, from its dispatch to the sidecar's
/// answer, no re-render starts for this many times T: re-renders take
/// at most 1 / (1 + 3), a quarter, of the sidecar's time, whatever the
/// number of streams and however slow their renders. What it bounds:
/// the sidecar's time spent on pages nobody asked for, beside the
/// requests that are asked for. Why a quarter: measured with the real
/// sidecar, 64 streams at 5 ms a render took 64% of it, writes fell
/// from 12,300 to 4,200 a second and reads' p99 rose from 0.16 to
/// 5.2 ms; a quarter leaves three of every four moments to requests.
/// What it costs: with slow renders, pages are sent less often than
/// every gap (64 streams at 5 ms: each about every 1.3 s). Measured on
/// the server's monotonic clock (`Time.monotonic`, the tracer's),
/// which a simulation drives by the tick. A re-render with no answer
/// (its sidecar killed or gone) sets no wait: the process that spent
/// the time is gone, and a time limit has its own rule
/// (`live_pause_min_ms`). Who checks: `Streams.next`.
pub const live_rerender_wait_factor: u64 = 3;

/// The re-renders of one stream in a row that may fail (not by the time
/// limit, which `live_pause_min_ms` answers) before the server ends the
/// stream, as it ends any: the browser asks again, and
/// that request's first render decides (a failure there is told to ask
/// again later, holding no place). What it bounds: the sidecar's time
/// spent on a page whose handler keeps failing, and how long a place
/// is held by a stream that shows nothing new. Why 8: with the backoff
/// of 1, 2, 4, 8, 16, 30 and 30 s between them, 8 failures take about
/// a minute and a half, two minutes with the gaps: a passing cause (a
/// sidecar restarting, a table being migrated) is waited out, a page
/// that is broken is let go. Who checks: `Streams.render_end`.
pub const live_rerender_failures_max: u32 = 8;

/// The pause of a live operation after one of its stream renders (a
/// first render or a re-render) ends by the request time limit
/// (`sidecar_response_timeout_ms`), which kills its sidecar: no stream
/// render of that operation starts for the pause, and a stream request
/// for it is refused before any handler runs, told to retry after at
/// least what is left of it (capped at `live_retry_max_ms`). The least,
/// doubled for each further time limit of the operation, up to the
/// most; a render of it that ends with a page ends the pause and the
/// doubling. A navigation to it is answered as any request. Why: a
/// render that hangs blocks the sidecar (one Node process runs handlers
/// in turn) until it is killed; without a pause the next stream's
/// re-render, or a browser opening the stream again, hangs it again,
/// with no reader asking, and the sidecar is killed every 5 s for as
/// long as the page is open somewhere. Why 30 s to 10 minutes: at
/// 30 s, a hang costs at most a sixth of the time, and less with each
/// doubling; 10 minutes is a stream's lifetime, the longest a reader
/// is kept waiting for any change. Who checks: `Streams.next` and
/// `Streams.open_decide`.
pub const live_pause_min_ms: u32 = 30_000;
pub const live_pause_max_ms: u32 = 600_000;

/// The longest a send on a stream may be in progress (an event, or a
/// heartbeat) before the server ends the stream. What it bounds: how
/// long a reader that takes bytes too slowly holds its place and its
/// connection. Measured: 8 readers taking 300 bytes a second each held
/// their places about 100 s, until the kernel gave up on them. Why
/// 30 s: an event is at most 64 KiB (the send buffer), so a reader
/// taking under about 2 KiB a second cannot take one in time; a slower
/// reader is better served by a reload than by a page behind by
/// minutes. Who checks: `Streams.send_overdue_next`.
pub const live_send_max_ms: u32 = 30_000;

/// After a session change (sign-in, sign-out) commits for a visitor,
/// for this long a stream request from that visitor whose cookie names
/// a user other than the one just set is refused before any handler
/// runs, told to retry after `live_session_retry_ms`. Why: the commit
/// ends the visitor's streams, but a stream request sent with the old
/// cookie before the answer that set the new one reached the browser
/// would open a stream for the old user. Why 5 s: a request in flight
/// arrives within a round trip or two; 5 s is far past that, and short
/// enough that the list stays small. Beyond it a copied cookie still
/// opens a stream, as it can make any request
/// (`decision-sessions.md`). Who checks: `Streams.open_decide`.
pub const live_session_window_ms: u32 = 5_000;

/// The most session changes the list for `live_session_window_ms`
/// keeps (`live.SessionChanges`): a ring, each entry a visitor, a user
/// and its time left, scanned at each stream request. What happens
/// when full: the newest takes the oldest's place, and a visitor whose
/// change is dropped before its window ends loses the check (logged).
/// Why 128: 25 session changes a second for 5 s before one is dropped,
/// about 5 KiB, and a scan of 128 at a stream request.
pub const live_session_changes_max: u8 = 128;

/// The retry told a stream request refused for a session change it
/// crossed. Why 1 s: the browser has the new cookie as soon as the
/// answer that changed the session reaches it, a round trip; 1 s is
/// the engine's own first wait (`streamRetryMinMs` in
/// `packages/client/src/engine.js`), so the page is live again as soon
/// as it would be after any end.
pub const live_session_retry_ms: u32 = 1_000;

/// The wait after a re-render that failed: the least, doubled per
/// failure in a row, up to the most. Why a backoff: a page whose
/// handler throws would otherwise take a render every gap for as long
/// as its tables change. Why 1 s to 30 s: the first retry is soon
/// enough that a passing cause (a sidecar restarting) is not seen by
/// the reader, and 30 s is the heartbeat's period, the longest a reader
/// waits for any sign of the stream. Who checks: `Streams.next`.
pub const live_backoff_min_ms: u32 = 1_000;
pub const live_backoff_max_ms: u32 = 30_000;

/// How long a stream must have been due before it is re-rendered while
/// a connection waits for a pipeline slot. Why 5 s: a re-render only
/// delays a request (one sidecar runs handlers in turn), so waiting
/// requests go first; but a page left stale for longer than a reader
/// thinks a page takes to load reads as broken. Who checks:
/// `Streams.next`.
pub const live_overdue_ms: u32 = 5_000;

/// A stream's lifetime before the server ends it, moved up to
/// `live_spread_percent` either way at random so that streams opened
/// together do not all reopen together. Why it ends at all: places
/// rotate, and the visitor's cookie is read again when it reopens (a
/// signed-out cookie stops being honoured). Why 10 minutes: a reopen
/// costs one render, so 64 streams reopening every 10 minutes is about
/// one render each 9 s, nothing beside their updates. Who checks:
/// `Streams.expired_next`.
pub const live_lifetime_ms: u32 = 600_000;

/// How long a stream may send nothing before it is sent an SSE
/// comment. Why: proxies close a connection idle for long (nginx's
/// default is 60 s), and a dead peer is only found when a send fails.
/// 30 s is half the shortest common idle limit. Who checks:
/// `Streams.heartbeat_next`.
pub const live_heartbeat_ms: u32 = 30_000;

/// The retry a refused stream request is told (`retry: N`): 50 ms for
/// each refusal in the last 5 s, at least 5 s and at most 60 s, moved
/// up to `live_spread_percent` either way at random. Why it grows with
/// refusals: browsers refused together come back together, and a
/// longer wait under more refusals spreads them out. Why at least 5 s:
/// a place is freed only when a stream ends or its tab closes, rarely
/// sooner, so asking again sooner is mostly refused again. Why at most
/// 60 s: past a minute, a page that should be live reads as stale. What
/// the count covers past the window: `live_refusal_bucket_ms`. Who
/// computes it: `Streams.open_commit`; the browser is told it in `retry: N`.
pub const live_refusal_window_ms: u32 = 5_000;
pub const live_retry_per_refusal_ms: u32 = 50;
pub const live_retry_min_ms: u32 = 5_000;
pub const live_retry_max_ms: u32 = 60_000;

/// The width of one bucket of the refusal count (`live.Refusals`): the
/// count covers the last `live_refusal_window_ms` and at most one
/// bucket more. Why 500 ms: a count up to 10% too high moves the retry
/// less than its own spread does, for 11 counters of two bytes.
pub const live_refusal_bucket_ms: u32 = 500;

/// How long a connection the server is ending (a stream it ended, or a
/// stream request it refused) has to send its last bytes, the
/// terminating chunk last, before it is cut (`live_ending_hold_ticks`,
/// `ServerStreams.periodic`). Ours, not TigerBeetle's. What it bounds:
/// a client that reads nothing more would hold its connection for as
/// long as the kernel keeps the send. Why 200 ms: the bytes are a few
/// hundred at most, or the rest of one event, and are sent within the
/// call for any client whose socket has room for them; an ending
/// connection holds no stream's place, but it is one of
/// `connections_max`. What an excess gets: its socket shut down, which
/// the engine takes as a stream that broke and opens again. Who checks:
/// `ServerStreams.periodic`.
pub const live_ending_hold_ms: u32 = 200;

// A request over a limit (its body, or its address and headers) is
// answered that it is too large while its client may still be sending
// it (`connection_refusal.zig`). A client that is still sending reads
// the answer only when it is done, and a socket closed with bytes of its
// client unread is reset, which destroys an answer not read yet: so what
// it still sends is read and dropped. These three bound that. None of
// them gives a client more than it had: one that sends half a request
// and stops has always held its connection for as long as it liked.
// Ours, not TigerBeetle's, whose peers are its own (`message_buffer.zig`:
// a message over its limit ends the connection).

/// The most bytes read and dropped after a request was found too large.
/// Why 64 MiB: a photograph or a scan sent to a page that did not expect
/// one (5 to 20 MB) arrives whole and its sender reads why; it is about
/// what a 20 Mbit/s line sends in `refusal_time_max_ms`. Dropped into the
/// connection's receive buffer: no memory. What an excess gets: the
/// connection is cut, and its sender may see the browser's own error.
/// Who checks: `connection_refusal.zig`, `recv_callback`.
pub const refusal_bytes_max: u32 = 64 * 1024 * 1024;

/// The longest a refusal takes, from the limit found to the connection
/// ended, however its client sends or reads. Why 30 s: nginx's default
/// for the same work (`lingering_time`). What an excess gets: cut, as for
/// `refusal_bytes_max`. Who checks: `connection_refusal.zig`, `tick`.
pub const refusal_time_max_ms: u32 = 30_000;

/// The longest a refusal waits with nothing arriving and nothing sent.
/// Why 5 s: nginx's default (`lingering_timeout`); a client that is
/// still sending is never quiet so long, and one that has read its answer
/// closes at once. What an excess gets: the connection ended; the answer
/// was sent long before. Who checks: `connection_refusal.zig`, `tick`.
pub const refusal_quiet_max_ms: u32 = 5_000;

pub const refusal_time_max_ticks: u32 = refusal_time_max_ms / tick_ms;
pub const refusal_quiet_max_ticks: u32 = refusal_quiet_max_ms / tick_ms;

comptime {
    assert(refusal_time_max_ticks * tick_ms == refusal_time_max_ms);
    assert(refusal_quiet_max_ticks * tick_ms == refusal_quiet_max_ms);
    assert(refusal_quiet_max_ticks > 0);
    assert(refusal_quiet_max_ms < refusal_time_max_ms);
}

/// How far the lifetime and the retry are moved at random, either
/// way, in percent of their value.
pub const live_spread_percent: u32 = 20;

pub const live_render_gap_ticks: u32 = live_render_gap_ms / tick_ms;
pub const live_backoff_min_ticks: u32 = live_backoff_min_ms / tick_ms;
pub const live_backoff_max_ticks: u32 = live_backoff_max_ms / tick_ms;
pub const live_overdue_ticks: u32 = live_overdue_ms / tick_ms;
pub const live_lifetime_ticks: u32 = live_lifetime_ms / tick_ms;
pub const live_heartbeat_ticks: u32 = live_heartbeat_ms / tick_ms;
pub const live_refusal_bucket_ticks: u32 = live_refusal_bucket_ms / tick_ms;
pub const live_ending_hold_ticks: u32 = live_ending_hold_ms / tick_ms;
pub const live_pause_min_ticks: u32 = live_pause_min_ms / tick_ms;
pub const live_pause_max_ticks: u32 = live_pause_max_ms / tick_ms;
pub const live_send_max_ticks: u32 = live_send_max_ms / tick_ms;
pub const live_session_window_ticks: u32 = live_session_window_ms / tick_ms;

comptime {
    assert(live_pause_min_ticks * tick_ms == live_pause_min_ms);
    assert(live_pause_max_ticks * tick_ms == live_pause_max_ms);
    assert(live_send_max_ticks * tick_ms == live_send_max_ms);
    assert(live_session_window_ticks * tick_ms == live_session_window_ms);
    assert(live_rerender_wait_factor >= 1);
    assert(live_rerender_failures_max >= 2);
    // A pause outlasts the time limit that began it.
    assert(live_pause_min_ms > sidecar_response_timeout_ms);
    assert(live_pause_min_ms <= live_pause_max_ms);
    // The longest pause is far below half the range of the tick counter.
    assert(live_pause_max_ticks < (1 << 31) / 100);
    // A send overdue is past a heartbeat's period, so a heartbeat is
    // never sent to a stream that is about to be ended for its send.
    assert(live_send_max_ms >= live_heartbeat_ms);
    assert(live_session_changes_max >= 1);
    assert(live_session_window_ticks >= 1);
    // A session refusal's hold ends before the retry it tells.
    assert(live_ending_hold_ms * 5 <= live_session_retry_ms);
    assert(live_session_retry_ms <= live_retry_min_ms);
}

comptime {
    assert(live_streams_max >= 1);
    assert(live_streams_max <= connections_max / 2);
    // A set of streams is one u64 (`live.Streams`, `StreamSet`).
    assert(live_streams_max <= 64);
    assert(live_streams_per_visitor_max >= 1);
    assert(live_streams_per_visitor_max <= live_streams_max);
    assert(live_streams_per_visitor_open_max <= live_streams_max);
    // Every duration is a whole number of ticks.
    assert(live_render_gap_ticks * tick_ms == live_render_gap_ms);
    assert(live_backoff_min_ticks * tick_ms == live_backoff_min_ms);
    assert(live_backoff_max_ticks * tick_ms == live_backoff_max_ms);
    assert(live_overdue_ticks * tick_ms == live_overdue_ms);
    assert(live_lifetime_ticks * tick_ms == live_lifetime_ms);
    assert(live_heartbeat_ticks * tick_ms == live_heartbeat_ms);
    assert(live_refusal_bucket_ticks * tick_ms == live_refusal_bucket_ms);
    assert(live_ending_hold_ticks * tick_ms == live_ending_hold_ms);
    assert(live_render_gap_ticks >= 1);
    assert(live_ending_hold_ticks >= 1);
    // A refusal's hold ends long before the least retry it tells.
    assert(live_ending_hold_ms * 10 <= live_retry_min_ms);
    // Its connection's index is a list link of one byte
    // (`ServerStreams.holds`).
    assert(connections_max <= std.math.maxInt(u8));
    // A backoff is never shorter than the gap it replaces.
    assert(live_backoff_min_ms >= live_render_gap_ms);
    assert(live_backoff_min_ms <= live_backoff_max_ms);
    assert(live_refusal_window_ms % live_refusal_bucket_ms == 0);
    assert(live_retry_min_ms <= live_retry_max_ms);
    assert(live_retry_max_ms % live_retry_per_refusal_ms == 0);
    assert(live_spread_percent < 100);
    // The longest countdown, a lifetime moved up, is far below half the
    // range of the tick counter, which wraps.
    assert(live_lifetime_ticks * (100 + live_spread_percent) / 100 < (1 << 31) / 100);
}

// ---------------------------------------------------------------------------
// Workers — background dispatch.
// ---------------------------------------------------------------------------

/// The most worker dispatches held at once: `protocol.zig` holds it
/// and says what it bounds (the build names it).
pub const in_flight_workers_max: u8 = protocol.in_flight_workers_max;

/// The most dispatches held, beyond `in_flight_workers_max`: a
/// dispatch whose failure operation was answered and refused, or lost
/// twice, waits for new handler code or a restart
/// (`PendingDispatch.held`, `docs/internal/lifecycles.md`). What it
/// bounds: the pending index's places past the 16 (`pending_dispatches_max`),
/// so that one worker's broken failure operation does not take the
/// places every other worker needs. Why 16: as many as can be in flight,
/// so that every dispatch in flight can be held and the next sixteen
/// still dispatched. What going over gets: a held dispatch past these
/// counts against `in_flight_workers_max`, and a request's or a cron's
/// handle that dispatches is refused for room sooner. Released, the
/// held count against it too, and such a handle is refused until
/// enough resolve; the operations submitted for them never are, as
/// each takes the place it resolves (`submitted_dispatches_max`). What
/// it costs: a place each, about 8 KiB, 132 KiB static. Who checks:
/// admission (`pending_has_room` in `server_workers.zig`).
pub const held_max: u8 = 16;

/// The places of the pending index: in flight and held. Recovery reads
/// as many unresolved dispatches from the log.
pub const pending_dispatches_max: u8 = in_flight_workers_max + held_max;

/// How many times an operation submitted for a dispatch may be lost
/// (its request process closed, the time limit passed, its CALL was not
/// sent, the marker not written) before the loss is taken for its own
/// doing. Why 2: one loss can be an accident of a process many
/// operations share; a second for the same dispatch is not. What going
/// over gets: a failure operation is held; a named operation ends its
/// run `operation_failed`, its failure operation owed. What it costs:
/// a failure operation that kills its process costs two process
/// restarts per release. Who checks: `submitted_let_go` in
/// `server_workers.zig`.
pub const submitted_lost_max: u8 = 2;

// These four are wire limits: `protocol.zig` holds them, and the
// cross-language vectors carry them to the sidecar.

/// Maximum worker name length (ASCII, validated by scanner).
pub const worker_name_max: u8 = protocol.worker_name_max;

/// Maximum serialized args size per dispatch.
pub const worker_args_max: u16 = protocol.worker_args_max;

/// The most bytes of data a worker gives the operation it names.
pub const worker_result_max: u16 = protocol.worker_result_max;

/// Maximum worker dispatches per handler invocation.
pub const dispatches_per_handle_max: u8 = protocol.dispatches_per_handle_max;

/// The most workers an operation submitted for a dispatch dispatches
/// (`protocol.zig` says why: it takes the place of the dispatch it
/// resolves).
pub const submitted_dispatches_max: u8 = protocol.submitted_dispatches_max;

/// Maximum queries one worker may make.
pub const worker_queries_max: u8 = protocol.worker_queries_max;

/// How many worker processes the supervisor starts by default (`start
/// --workers`; `dev` starts 2). What it bounds: the runs in progress at
/// once, one per process (`docs/internal/decision-worker-architecture.md`:
/// the server stops a run by killing its process, so a process runs one
/// run). Why 4: a project's workers mostly wait on an outside service,
/// so a few cover ordinary traffic, and each process is a Node
/// runtime's memory. What going over gets: a dispatch with no idle
/// process waits in the pending index, its timeout not yet counting;
/// when the index is full, a handle that dispatches is refused with
/// nothing applied. What it costs: a process's memory each, about the
/// request sidecar's. Who checks: `start` refuses a count over
/// `worker_processes_max`; a project with no worker starts none.
pub const worker_processes_default: u8 = 4;

/// The most worker processes: `protocol.zig` holds it and says what it
/// bounds (the build and the SDK name it).
pub const worker_processes_max: u8 = protocol.worker_processes_max;

/// A worker's timeout: the least and the most a developer may set
/// (`// timeout 2m`, required). `protocol.zig` holds them and says why
/// each, with the worst case the most allows; the build reads them
/// there. Each worker's own is in the project file
/// (`App.worker_timeouts_ms`); its run is ended when it passes
/// (`WorkerDispatch.expire_past_deadline`), counted in ticks.
pub const worker_timeout_min_ms: u32 = protocol.worker_timeout_min_ms;
pub const worker_timeout_max_ms: u32 = protocol.worker_timeout_max_ms;
pub const worker_timeout_max_ticks: u32 = worker_timeout_max_ms / tick_ms;

/// How long a stopped run's process has to give its worker slot back
/// before the server kills it. What it bounds: the time a run past its
/// timeout can keep its process and its slot (`WorkerDispatch.stop`,
/// `stop_overdue`). Why this number: `protocol.zig` holds it, the
/// sidecar response timeout, one patience for handler code. What going
/// over gets: the process's group is killed (`sidecar_kills` in
/// `server.zig`), the supervisor starts another, and the connection's
/// close frees the slot. What it costs: the slot and the process are
/// held, unused, for at most this long after a timeout. Who checks:
/// the server, at each tick, in ticks.
pub const worker_stop_grace_ms: u32 = protocol.worker_stop_grace_ms;
pub const worker_stop_grace_ticks: u32 = worker_stop_grace_ms / tick_ms;

comptime {
    assert(in_flight_workers_max >= 1);
    assert(in_flight_workers_max <= 64); // bounded — static allocation
    assert(held_max >= 1);
    assert(held_max <= in_flight_workers_max);
    assert(pending_dispatches_max == in_flight_workers_max + held_max);
    assert(submitted_lost_max >= 1);
    assert(worker_processes_default >= 1);
    assert(worker_processes_default <= worker_processes_max);
    // A process runs one run, and a run holds a place: a process past
    // the places could never run.
    assert(worker_processes_max <= in_flight_workers_max);
    assert(worker_name_max >= 1);
    assert(worker_name_max <= 128);
    assert(worker_args_max >= 1);
    assert(worker_args_max <= 8192);
    // Every timeout in range is a whole number of ticks: the least
    // and the most are, and every one is a whole number of seconds.
    assert(worker_timeout_min_ms % tick_ms == 0);
    assert(1_000 % tick_ms == 0);
    assert(worker_timeout_max_ticks * tick_ms == worker_timeout_max_ms);
    assert(worker_timeout_min_ms / tick_ms >= 100); // at least 1 second
    assert(worker_stop_grace_ticks >= 1);
    assert(worker_stop_grace_ticks * tick_ms == worker_stop_grace_ms);
    assert(worker_stop_grace_ticks == sidecar_response_timeout_ticks);
    // A worker's timeout and a connection's are unrelated: no
    // connection waits for a worker (the operation its end submits
    // runs with none, `server_workers.zig`).

    // Cross-relation pair-assertion: connections_max must accommodate
    // every active sidecar plus per-pipeline-slot reserve. Catches
    // runaway sidecar_count growth without a connection-pool bump.
    assert(connections_max >= sidecar_count + pipeline_slots_max);
}

// ---------------------------------------------------------------------------
// Release identity — comptime parse from -Dconfig-release / -Dconfig-release-
// client-min. Stamped into the binary at build time.
// ---------------------------------------------------------------------------
//
// cp-discipline: from tigerbeetle@5d934474:src/config.zig:271-295. TB's parse
// block lives inside Config.current; we expose the equivalent shape as
// `config.process.{release, release_client_min}` to match the access pattern
// used by framework/multiversion.zig (constants.config.process.release).
//
// The dependency cycle (constants.zig → multiversion.zig → constants.zig) is
// the same shape as TB's (config.zig → vsr.zig → constants.zig → config.zig);
// Zig resolves it via lazy type evaluation.

const multiversion_types = @import("multiversion.zig");

pub const config = struct {
    pub const process = struct {
        // cp-discipline: from tigerbeetle@5d934474:src/config.zig:289 —
        // base.process.git_commit = build_options.git_commit. ?[40]u8
        // matches the addOption shape in build.zig.
        pub const git_commit: ?[40]u8 = build_options.git_commit;
        pub const release = release: {
            const triple = multiversion_types.ReleaseTriple.parse(
                build_options.release,
            ) catch {
                @compileError("invalid config-release version");
            };
            break :release multiversion_types.Release.from(triple);
        };
        pub const release_client_min = release_client_min: {
            const triple = multiversion_types.ReleaseTriple.parse(
                build_options.release_client_min,
            ) catch {
                @compileError("invalid config-release-client-min version");
            };
            break :release_client_min multiversion_types.Release.from(triple);
        };
    };
};

comptime {
    assert(config.process.release.value >= config.process.release_client_min.value);
}
