//! The sidecar answer fuzzer's answers: the handle answers and route
//! results it builds (valid, at and over the limits, truncated,
//! mutated, random) and the verdict each must get. Its own file because
//! `sidecar_answer_fuzz.zig` passed tidy's 256 KiB blob limit; it is
//! part of that fuzzer, which owns the environment (`Env`) these
//! functions take.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const PRNG = stdx.PRNG;
const protocol = @import("framework/protocol.zig");
const constants = @import("framework/constants.zig");
const App = @import("app.zig");

const answer_fuzz = @import("sidecar_answer_fuzz.zig");
const AnswerForm = answer_fuzz.AnswerForm;
const AnswerMode = answer_fuzz.AnswerMode;
const Buffer = answer_fuzz.Buffer;
const Encoder = answer_fuzz.Encoder;
const Env = answer_fuzz.Env;
const HandleContext = answer_fuzz.HandleContext;
const HandleField = answer_fuzz.HandleField;
const HandleLimit = answer_fuzz.HandleLimit;
const HandleRecord = answer_fuzz.HandleRecord;
const HandleShape = answer_fuzz.HandleShape;
const ItemsFault = answer_fuzz.ItemsFault;
const List = answer_fuzz.List;
const ModelItem = answer_fuzz.ModelItem;
const RouteField = answer_fuzz.RouteField;
const RouteLimit = answer_fuzz.RouteLimit;
const RouteMode = answer_fuzz.RouteMode;
const RouteRecord = answer_fuzz.RouteRecord;
const RouteShape = answer_fuzz.RouteShape;
const Row = answer_fuzz.Row;
const SessionShape = answer_fuzz.SessionShape;
const Verdict = answer_fuzz.Verdict;
const answer_form_engine = answer_fuzz.answer_form_engine;
const answer_max = answer_fuzz.answer_max;
const buffer_size = answer_fuzz.buffer_size;
const declaration_sql = answer_fuzz.declaration_sql;
const declaration_sql_two_rows = answer_fuzz.declaration_sql_two_rows;
const engine_page_operations = answer_fuzz.engine_page_operations;
const engine_sizes = answer_fuzz.engine_sizes;
const engine_stream_event_max = answer_fuzz.engine_stream_event_max;
const insert_sql = answer_fuzz.insert_sql;
const insert_sql_parameters_max = answer_fuzz.insert_sql_parameters_max;
const items_built_max = answer_fuzz.items_built_max;
const items_fault_room = answer_fuzz.items_fault_room;
const items_parse = answer_fuzz.items_parse;
const json_validate = answer_fuzz.json_validate;
const line_breaks_put = @import("sidecar_answer_fuzz_streams.zig").line_breaks_put;
const live_route_operation = answer_fuzz.live_route_operation;
const page_budget = answer_fuzz.page_budget;
const page_max = answer_fuzz.page_max;
const queries_built_max = answer_fuzz.queries_built_max;
const route_body_at = answer_fuzz.route_body_at;
const route_operation = answer_fuzz.route_operation;
const route_operations = answer_fuzz.route_operations;
const sdk_page_max = answer_fuzz.sdk_page_max;
const taken_email = answer_fuzz.taken_email;
const users_pool = answer_fuzz.users_pool;
const worker_operations = answer_fuzz.worker_operations;

// =====================================================================
// Handle answers.
// =====================================================================

pub fn handle_make(env: *Env, context: HandleContext) HandleRecord {
    const mode = env.prng.enum_weighted(AnswerMode, env.weights.answer);
    var encoder: Encoder = .{ .buf = env.answer };
    return switch (mode) {
        .valid => handle_build(env, &encoder, context, handle_shape_valid(env, context)),
        .write_fails => handle_build(env, &encoder, context, handle_shape_fails(env, context)),
        .limit => handle_build(env, &encoder, context, handle_shape_limit(env, context)),
        .mutated => handle_mutate(env, &encoder, context),
        .truncated => handle_truncate(env, &encoder, context),
        .random => handle_random(env, &encoder),
    };
}

/// A planned stream request's answer, when its answers are valid: a
/// read's page, short, now and then of many lines; taken.
pub fn handle_valid_only(env: *Env, context: HandleContext) HandleRecord {
    const prng = &env.prng;
    assert(!context.mutation);
    var shape: HandleShape = .{
        .page_len = prng.int_inclusive(u32, 1_200),
        .line_breaks = prng.boolean(),
    };
    items_settle(prng, &shape, true);
    var encoder: Encoder = .{ .buf = env.answer };
    const record = handle_build(env, &encoder, context, shape);
    assert(record.verdict == .accept);
    return record;
}

/// Its route result: its live operation, a query at least.
pub fn route_valid_only(env: *Env) RouteRecord {
    var shape = route_shape_valid(env);
    shape.operation = @intFromEnum(live_route_operation);
    shape.queries = @max(shape.queries, 1);
    var encoder: Encoder = .{ .buf = env.answer };
    const record = route_build(env, &encoder, shape);
    assert(record.verdict == .accept);
    return record;
}

pub fn handle_shape_valid(env: *Env, context: HandleContext) HandleShape {
    const prng = &env.prng;
    var shape: HandleShape = .{ .page_len = page_len_random(env, context) };
    // A request's answer signs in or out now and then; a submitted
    // operation's, a cron's or a GET's does not (`.session_no_browser`). A mutation's, any
    // of them, revokes now and then (`.session_revoke_read`).
    if (prng.chance(PRNG.ratio(1, 4))) {
        const browser = context.form != null and !context.get;
        shape.session = switch (prng.int_inclusive(u8, 3)) {
            0 => if (browser) .sign_in else .none,
            1 => if (browser) .sign_out else .none,
            2 => if (context.mutation) .revoke else .none,
            3 => if (context.mutation and browser) .revoke_sign_in else .none,
            else => unreachable,
        };
    }
    if (context.mutation) {
        if (!prng.chance(PRNG.ratio(1, 4))) {
            shape.writes = if (prng.chance(PRNG.ratio(1, 8)))
                prng.range_inclusive(u8, 1, protocol.writes_max)
            else
                prng.range_inclusive(u8, 1, 4);
        }
        const room = @min(context.dispatch_room, constants.dispatches_per_handle_max);
        if (room > 0 and prng.chance(PRNG.ratio(1, 4))) {
            shape.dispatches = prng.range_inclusive(u8, 1, room);
        }
    }
    // A refusal now and then, keeping its writes when it has some
    // (`.refusal_unkept` is the one that does not).
    if (status_refusal(prng, context.operation) != null and prng.chance(PRNG.ratio(1, 8))) {
        shape.status = .refusal;
        if (shape.writes > 0 or shape.dispatches > 0 or prng.boolean()) shape.keep = 1;
    }
    // Now and then one the build did not read, whatever it writes.
    if (prng.chance(PRNG.ratio(1, 24))) {
        shape.status = .unknown;
        shape.keep = prng.int_inclusive(u8, 1);
    }
    // A short page now and then of many lines: a data line each in
    // the engine's event.
    if (shape.page_len <= 300 and prng.chance(PRNG.ratio(1, 3))) shape.line_breaks = true;
    items_settle(prng, &shape, context.form != null);
    return shape;
}

/// The html items a page is split into, unless the shape named them: one
/// to four for a page; for none, none at all (a submitted operation or a
/// cron has no render) or, for a request, up to two empty ones.
pub fn items_settle(prng: *PRNG, shape: *HandleShape, browser: bool) void {
    if (shape.items > 0) return;
    if (shape.page_len > 0) {
        shape.items = prng.range_inclusive(u8, 1, 4);
    } else if (browser) {
        shape.items = prng.int_inclusive(u8, 2);
    }
    assert(shape.items <= 4);
    if (shape.page_len > 0) assert(shape.items > 0);
}

pub fn handle_shape_fails(env: *Env, context: HandleContext) HandleShape {
    var shape = handle_shape_valid(env, context);
    shape.writes = @max(shape.writes, 1);
    shape.fails_index = env.prng.int_inclusive(u8, shape.writes - 1);
    // Now and then with a page in a large buffer, which the failure
    // must give back.
    if (context.form) |form| {
        if (env.prng.boolean() and form != .stream_event) {
            shape.line_breaks = false;
            shape.page_len = env.prng.range_inclusive(
                u32,
                page_budget(form, .connection, context.live) + 1,
                page_budget(form, .large, context.live),
            );
        }
    }
    items_settle(&env.prng, &shape, context.form != null);
    return shape;
}

/// A page under the response's budgets, mostly short, now and then at
/// or past what a connection's own buffer holds.
pub fn page_len_random(env: *Env, context: HandleContext) u32 {
    const prng = &env.prng;
    // A submitted operation and a cron have no render: no page
    // (`.page_no_browser`).
    const form = context.form orelse return 0;
    const connection_max = page_budget(form, .connection, context.live);
    const large_max = page_budget(form, .large, context.live);
    // A stream's first event has one budget, a connection's buffer's.
    assert((connection_max == large_max) == (form == .stream_event));
    if (connection_max == large_max) {
        return switch (prng.int_inclusive(u8, 7)) {
            0 => 0,
            1...5 => prng.int_inclusive(u32, 300),
            6 => connection_max,
            7 => prng.range_inclusive(u32, connection_max - 16, connection_max + 16),
            else => unreachable,
        };
    }
    return switch (prng.int_inclusive(u8, 9)) {
        0 => 0,
        1...5 => prng.int_inclusive(u32, 300),
        6 => connection_max,
        7 => prng.range_inclusive(u32, connection_max - 16, connection_max + 16),
        8 => prng.range_inclusive(u32, connection_max + 1, large_max),
        9 => large_max,
        else => unreachable,
    };
}

pub fn handle_shape_limit(env: *Env, context: HandleContext) HandleShape {
    const prng = &env.prng;
    const limit = prng.enum_weighted(HandleLimit, env.weights.handle_limit);
    // A submitted operation's or a cron's page is refused: none, but where the
    // limit is a page's.
    var shape: HandleShape = .{
        .page_len = if (context.form == null) 0 else prng.int_inclusive(u32, 64),
    };
    // With no browser, a budget of either form of a page.
    const form = context.form orelse if (prng.boolean()) AnswerForm.engine_event else .page;
    switch (limit) {
        .writes_at => shape.writes = protocol.writes_max,
        .writes_over => shape.writes = protocol.writes_max + 1,
        .sql_at, .sql_over, .sql_empty => {
            shape.writes = prng.range_inclusive(u8, 1, 3);
            shape.sql_len_index = prng.int_inclusive(u8, shape.writes - 1);
            shape.sql_len = switch (limit) {
                .sql_at => protocol.sql_max,
                .sql_over => protocol.sql_max + 1,
                .sql_empty => 0,
                else => unreachable,
            };
        },
        .parameters_max => {
            shape.writes = prng.range_inclusive(u8, 1, 3);
            shape.parameters_max_index = prng.int_inclusive(u8, shape.writes - 1);
        },
        .cell_value_max => {
            shape.writes = prng.range_inclusive(u8, 1, 3);
            shape.code_len_index = prng.int_inclusive(u8, shape.writes - 1);
            shape.code_len = protocol.cell_value_max;
        },
        .dispatches_at => shape.dispatches = constants.dispatches_per_handle_max,
        .dispatches_over => shape.dispatches = constants.dispatches_per_handle_max + 1,
        .page_connection_at, .page_connection_over, .page_large_at, .page_large_over => {
            const buffer: Buffer = switch (limit) {
                .page_connection_at, .page_connection_over => .connection,
                else => .large,
            };
            const over = limit == .page_connection_over or limit == .page_large_over;
            shape.page_len = page_budget(form, buffer, context.live) + @intFromBool(over);
            // The engine's budgets are of one item: split, each item
            // adds its own line.
            if (answer_form_engine(form)) shape.items = 1;
        },
        .session_unknown => shape.session = .unknown_byte,
        .session_user_zero => shape.session = .sign_in_zero,
        .session_revoke_zero => shape.session = .revoke_zero,
        .session_no_browser => shape.session = switch (prng.int_inclusive(u8, 2)) {
            0 => .sign_in,
            1 => .sign_out,
            2 => .revoke_sign_in,
            else => unreachable,
        },
        .session_revoke_read => shape.session = .revoke,
        .page_no_browser => {
            shape.page_len = prng.range_inclusive(u32, 1, 64);
            shape.items = 1;
        },
        .keep_byte_unknown => {
            shape.status = if (prng.boolean()) .unknown else .ok;
            shape.keep = prng.range_inclusive(u8, 2, 255);
        },
        .keep_beside_ok => shape.keep = 1,
        .rows_kind_unknown => {
            shape.writes = prng.range_inclusive(u8, 1, 3);
            shape.rows_kind = prng.range_inclusive(u8, 3, 255);
        },
        .rows_mismatch => {
            shape.writes = prng.range_inclusive(u8, 1, 3);
            shape.rows_wrong_index = prng.int_inclusive(u8, shape.writes - 1);
        },
        .status_unknown => {
            shape.status = .unknown;
            shape.keep = prng.int_inclusive(u8, 1);
            shape.writes = prng.int_inclusive(u8, 2);
        },
        .refusal_unkept => {
            shape.status = if (status_refusal(prng, context.operation) == null)
                .unknown
            else
                .refusal;
            shape.writes = prng.int_inclusive(u8, 2);
            if (shape.writes == 0) shape.dispatches = 1;
        },
        .frame_full => {
            // A mutation's rows fill the frame; a read's page does,
            // over every budget.
            shape.frame_full = true;
            shape.writes = if (context.mutation) 4 else 0;
            shape.page_len = if (context.mutation)
                prng.range_inclusive(u32, 1_000, 2_000)
            else
                answer_max;
        },
        else => handle_shape_limit_items(prng, &shape, limit),
    }
    items_settle(prng, &shape, context.form != null);
    if (shape.items_fault == .kind_unknown) shape.items = @max(shape.items, 1);
    return shape;
}

/// The limits of the render's list (protocol 19).
pub fn handle_shape_limit_items(prng: *PRNG, shape: *HandleShape, limit: HandleLimit) void {
    switch (limit) {
        .items_at => shape.items = protocol.items_max,
        .items_over => shape.items = protocol.items_max + 1,
        .item_kind_unknown => shape.items_fault = .kind_unknown,
        .item_cut_short => shape.items_fault = .cut_short,
        .items_trailing => shape.items_fault = .trailing,
        .item_html_control, .item_utf8_invalid => {
            // A byte of the page is the fault: a page of one at least.
            shape.page_len = prng.range_inclusive(u32, 1, 64);
            shape.items_fault = if (limit == .item_html_control) .html_control else .utf8_invalid;
        },
        .item_script_byte => shape.items_fault = .script_byte,
        .item_script_json => shape.items_fault = .script_json,
        .item_script_valid => shape.items_fault = .script_valid,
        else => unreachable,
    }
}

/// What the server must do with an answer built from `shape`, with the
/// list `list`: the limits, in the order the server reads them, then
/// what the request can take.
pub fn handle_verdict(context: HandleContext, shape: HandleShape, list: List) Verdict {
    switch (shape.session) {
        .none, .revoke => {},
        .sign_in, .sign_out, .revoke_sign_in => if (context.form == null) return .refuse,
        .unknown_byte, .sign_in_zero, .revoke_zero => return .refuse,
    }
    if (shape.keep > 1) return .refuse;
    if (shape.keep == 1 and shape.status == .ok) return .refuse;
    if (shape.writes > protocol.writes_max) return .refuse;
    if (shape.rows_kind != 0) return .refuse;
    if (shape.sql_len_index != null) {
        if (shape.sql_len == 0 or shape.sql_len > protocol.sql_max) return .refuse;
    }
    if (shape.dispatches > constants.dispatches_per_handle_max) return .refuse;
    if (context.submitted and shape.dispatches > constants.submitted_dispatches_max) {
        return .refuse;
    }
    // The list is read with the answer, before what it asks is weighed.
    if (list.count > protocol.items_max) return .refuse;
    switch (shape.items_fault) {
        .none, .script_valid => {},
        .kind_unknown,
        .cut_short,
        .trailing,
        .html_control,
        .utf8_invalid,
        .script_byte,
        .script_json,
        => return .refuse,
    }
    // The page, its html items together, over the SDK's `page_max`,
    // whatever form the request is answered in: read with the list.
    if (list.page_len > sdk_page_max()) return .refuse;
    // An operation no handler serves any more, which a route may name,
    // has no status, `ok` neither.
    const statuses = App.operation_statuses[@intFromEnum(context.operation)];
    if (shape.status == .unknown or statuses.len == 0) return .refuse_kept;
    // A GET only reads (`get_writes`), its session with it.
    const reads = shape.writes == 0 and shape.dispatches == 0 and shape.session == .none;
    if (context.get and !reads) return .refuse_kept;
    const revokes = shape.session == .revoke or shape.session == .revoke_sign_in;
    if (!context.mutation and (shape.writes > 0 or shape.dispatches > 0 or revokes)) {
        return .refuse_kept;
    }
    // A refusal that writes or dispatches and does not keep them.
    if (shape.status == .refusal and shape.keep == 0) {
        if (shape.writes > 0 or shape.dispatches > 0) return .refuse_kept;
    }
    // A js or signals item: failed, the sidecar kept, whatever the page,
    // but to the engine's forms, which keep the list whole.
    const engine = if (context.form) |form| answer_form_engine(form) else false;
    if (shape.items_fault == .script_valid and !engine) return .refuse_kept;
    // A placement or a removal: failed to a navigation, whose document is
    // the page whole (`items_unplaceable`).
    if (list.placed and context.form.? == .engine_document) {
        assert(shape.items_fault == .script_valid);
        return .refuse_kept;
    }
    const stream = if (context.form) |form| form == .stream_event else false;
    // A stream is a GET: what changes no row and no session.
    if (stream) assert(shape.session == .none);
    const page_len = list.page_len;
    assert(page_len <= sdk_page_max());
    if (context.form) |form| {
        // Within the SDK's `page_max` (above) and over what the request's
        // form fits: the render's failure.
        if (engine) {
            if (!list.engine_fits) return .refuse_kept;
        } else {
            // The document's budget is over the SDK's.
            assert(form == .page);
            assert(page_len <= page_max(.large));
        }
    } else if (list.count > 0) {
        // A submitted operation's or a cron's: no browser, no render,
        // and so no item, empty or not.
        return .refuse;
    }
    if (shape.dispatches > context.dispatch_room) return .nothing_applied;
    // Over a connection's own buffer: a large one, or none free. A
    // stream's event is sent from the connection's own.
    if (context.form != null and !stream) {
        const large = if (engine)
            list.engine_size > buffer_size(.connection)
        else
            page_len > page_max(.connection);
        if (large and context.pool_free == 0) return .nothing_applied;
    }
    if (shape.fails_index != null) return .fail;
    if (shape.rows_wrong_index != null) return .fail;
    return .accept;
}

/// A status the build read in the operation's handle that is not `ok`;
/// null when it has none.
fn status_refusal(prng: *PRNG, operation: App.Operation) ?App.Status {
    const statuses = App.operation_statuses[@intFromEnum(operation)];
    if (statuses.len <= 1) return null;
    assert(std.mem.indexOfScalar(App.Status, statuses, .ok) != null);
    const start = prng.index(statuses);
    // `ok` is there once: one of two in a row is another.
    const status = statuses[start];
    return if (status == .ok) statuses[(start + 1) % statuses.len] else status;
}

/// A status the build did not read in the operation's handle: one of the
/// project's that is another's, when it draws one, or no status at all.
fn status_other(prng: *PRNG, operation: App.Operation) []const u8 {
    const statuses = App.operation_statuses[@intFromEnum(operation)];
    const drawn = prng.enum_uniform(App.Status);
    if (std.mem.indexOfScalar(App.Status, statuses, drawn) == null) return @tagName(drawn);
    return ([_][]const u8{ "zz", "", "OK", "ok\n", "s" ** 300 })[prng.int_inclusive(u8, 4)];
}

pub fn handle_build(
    env: *Env,
    encoder: *Encoder,
    context: HandleContext,
    shape: HandleShape,
) HandleRecord {
    const prng = &env.prng;
    const status: []const u8 = switch (shape.status) {
        .ok => "ok",
        .refusal => @tagName(status_refusal(prng, context.operation).?),
        .unknown => status_other(prng, context.operation),
    };
    encoder.int(u16, @intCast(status.len));
    encoder.bytes(status);
    const session = session_build(prng, encoder, shape.session);
    encoder.int(u8, shape.keep);
    const write_count_at = encoder.len;
    encoder.int(u8, shape.writes);
    rows_build(prng, encoder, shape);
    var record: HandleRecord = .{
        .verdict = undefined,
        .len = 0,
        .write_count_at = write_count_at,
        .writes_start = encoder.len,
        .write_count = shape.writes,
        .dispatch_count_at = 0,
        .dispatch_count = shape.dispatches,
        .items_at = 0,
        .session = session,
    };
    for (0..shape.writes) |index| {
        record.write_at[index] = encoder.len;
        record.rows[index] = write_build(env, encoder, shape, @intCast(index));
    }
    record.dispatch_count_at = encoder.len;
    encoder.int(u8, shape.dispatches);
    for (0..shape.dispatches) |index| {
        record.dispatch_at[index] = encoder.len;
        dispatch_build(env, encoder);
    }
    var list = items_build(env, encoder, shape, &record);
    if (shape.frame_full) assert(encoder.len == answer_max);
    record.len = encoder.len;
    if (context.form) |form| {
        if (answer_form_engine(form)) {
            engine_measure(&list, encoder.buf[record.items_at..record.len], form, context.live);
        }
    }
    record.verdict = handle_verdict(context, shape, list);
    return record;
}

/// The bytes the engine's answer of a built list takes, and whether it
/// fits: its buffer, a large one at most; for a live page's document,
/// its event within a stream's too. A list the server refuses on sight
/// is measured as nothing: its verdict says so first.
pub fn engine_measure(list: *List, bytes: []const u8, form: AnswerForm, live: bool) void {
    var items_buf: [protocol.items_max]ModelItem = undefined;
    const items = items_parse(bytes, &items_buf) orelse {
        assert(list.engine_size == 0);
        return;
    };
    const sizes = engine_sizes(form, live, items);
    if (form == .stream_event) {
        // A stream's first event, in the connection's own buffer.
        list.engine_size = sizes.event;
        list.engine_fits = sizes.event <= engine_stream_event_max;
        return;
    }
    list.engine_size = sizes.size;
    const fits_buffer = sizes.size <= buffer_size(.large);
    const fits_stream = form != .engine_document or !live or
        sizes.event <= engine_stream_event_max;
    list.engine_fits = fits_buffer and fits_stream;
}

/// The render's list (protocol 19): `shape.items` html items of letters
/// whose join is the page, `shape.page_len` bytes (less what the frame
/// has no room for), split at random; a script item among them for a
/// script fault; then the shape's fault made.
pub fn items_build(env: *Env, encoder: *Encoder, shape: HandleShape, record: *HandleRecord) List {
    const prng = &env.prng;
    const html_count = shape.items;
    const script = shape.items_fault.script();
    const count: u8 = html_count + @intFromBool(script);
    assert(count <= items_built_max);
    if (shape.page_len > 0) assert(html_count > 0);
    record.items_at = encoder.len;
    encoder.int(u8, count);
    const headers = @as(u32, html_count) * protocol.item_header_size;
    const reserve: u32 = if (shape.items_fault == .none) 0 else items_fault_room;
    assert(encoder.room() >= headers + reserve);
    const page_len = @min(shape.page_len, encoder.room() - headers - reserve);
    if (shape.items_fault != .none) assert(page_len == shape.page_len);

    const script_index: ?u8 = if (script) prng.int_inclusive(u8, html_count) else null;
    // The script item a placement or a removal: its markup is the page's
    // too (`items_read`).
    var placed = false;
    var markup_len: u32 = 0;
    var left = page_len;
    var html_index: u8 = 0;
    for (0..count) |index| {
        record.item_at[index] = encoder.len;
        if (script_index != null and script_index.? == index) {
            const item = item_script_build(prng, encoder, shape.items_fault);
            placed = item.kind.targets();
            markup_len = placement_markup_len(item);
            continue;
        }
        const len = if (html_index + 1 == html_count)
            left
        else if (prng.boolean())
            prng.int_inclusive(u32, left)
        else
            left / (html_count - html_index);
        encoder.int(u8, @intFromEnum(protocol.ItemKind.html));
        encoder.int(u32, len);
        encoder.letters(prng, len);
        if (shape.line_breaks and len > 0) {
            assert(page_len <= 1_200);
            line_breaks_put(prng, encoder.buf[encoder.len - len ..][0..len]);
        }
        left -= len;
        html_index += 1;
    }
    assert(left == 0);
    assert(html_index == html_count);
    record.item_count = count;
    record.page_len = page_len;
    items_fault_make(prng, encoder, shape.items_fault, record);
    if (!placed) assert(markup_len == 0);
    return .{
        .count = encoder.buf[record.items_at],
        .page_len = page_len + markup_len,
        .placed = placed,
    };
}

/// A list's fault, made on the list written: an item's kind, one item
/// more than there are (with none of it or part of its header) or the
/// last item's length past the end, bytes after the last item, or a
/// byte of an html item that is a control byte or not UTF-8.
pub fn items_fault_make(
    prng: *PRNG,
    encoder: *Encoder,
    fault: ItemsFault,
    record: *const HandleRecord,
) void {
    const buf = encoder.buf;
    switch (fault) {
        .none, .script_byte, .script_json, .script_valid => {},
        .kind_unknown => {
            const at = record.item_at[prng.int_inclusive(u8, record.item_count - 1)];
            buf[at] = if (prng.boolean()) 0 else prng.range_inclusive(u8, kind_unknown_min, 255);
        },
        .cut_short => switch (prng.int_inclusive(u8, 2)) {
            0 => buf[record.items_at] += 1,
            1 => {
                buf[record.items_at] += 1;
                const part = prng.range_inclusive(u32, 1, protocol.item_header_size - 1);
                prng.fill(buf[encoder.len..][0..part]);
                encoder.len += part;
            },
            2 => if (record.item_count == 0) {
                buf[record.items_at] += 1;
            } else {
                const len_at = record.item_at[record.item_count - 1] + 1;
                const len = std.mem.readInt(u32, buf[len_at..][0..4], .big);
                const over = prng.range_inclusive(u32, 1, 8);
                std.mem.writeInt(u32, buf[len_at..][0..4], len + over, .big);
            },
            else => unreachable,
        },
        .trailing => {
            const extra = prng.range_inclusive(u32, 1, 8);
            prng.fill(buf[encoder.len..][0..extra]);
            encoder.len += extra;
        },
        .html_control, .utf8_invalid => {
            // An html item with bytes: the page has one at least.
            assert(record.page_len > 0);
            const first = prng.int_inclusive(u8, record.item_count - 1);
            for (0..record.item_count) |offset| {
                const at = record.item_at[(first + offset) % record.item_count];
                assert(buf[at] == @intFromEnum(protocol.ItemKind.html));
                const len = std.mem.readInt(u32, buf[at + 1 ..][0..4], .big);
                if (len == 0) continue;
                const byte_at = at + protocol.item_header_size + prng.int_inclusive(u32, len - 1);
                buf[byte_at] = if (fault == .html_control)
                    control_forbidden(prng)
                else if (prng.boolean())
                    // A continuation byte after a letter, or first.
                    prng.range_inclusive(u8, 0x80, 0xbf)
                else
                    // Never in UTF-8.
                    prng.range_inclusive(u8, 0xf8, 0xff);
                return;
            } else unreachable;
        },
    }
}

/// The least byte that is none of `ItemKind`: they run from 1 without a
/// gap.
const kind_unknown_min: u8 = kind_unknown_min: {
    const fields = @typeInfo(protocol.ItemKind).@"enum".fields;
    for (fields, 1..) |field, value| assert(field.value == value);
    break :kind_unknown_min fields.len + 1;
};

/// A control byte an html item may not hold: below 0x20 but TAB, LF
/// and CR, or DEL.
pub fn control_forbidden(prng: *PRNG) u8 {
    const byte = prng.int_inclusive(u8, 0x20);
    const forbidden = switch (byte) {
        '\t', '\n', '\r' => 0x00,
        0x20 => 0x7f,
        else => byte,
    };
    assert(forbidden < 0x20 or forbidden == 0x7f);
    assert(forbidden != '\t' and forbidden != '\n' and forbidden != '\r');
    return forbidden;
}

pub const ScriptItem = struct { kind: protocol.ItemKind, json: []const u8 };

/// A js item's values nested `depth` deep in all, the outermost object
/// counted: at `json_validate.depth_max` valid, one more refused. The
/// outer object is one, so `values` is `depth - 1` objects.
pub fn script_nested(comptime depth: u32) []const u8 {
    comptime {
        assert(depth >= 2);
        var values: []const u8 = "1";
        for (1..depth) |_| values = "{\"a\":" ++ values ++ "}";
        return "{\"code\":\"f(a)\",\"values\":" ++ values ++ "}";
    }
}

/// js and signals items the server must find valid: JSON of their shape,
/// no control byte and no `<` (written `\u003c`, as every SDK does).
pub const scripts_valid = [_]ScriptItem{
    .{ .kind = .js, .json = "{\"code\":\"x()\",\"values\":{}}" },
    .{ .kind = .js, .json = "{\"values\":{\"n\":[1,2.5,\"s\",null]},\"code\":\"f(n)\"}" },
    .{ .kind = .js, .json = " { \"code\" : \"a \\u003c b\" , \"values\" : { } } " },
    .{ .kind = .js, .json = script_nested(json_validate.depth_max) },
    .{ .kind = .signals, .json = "{\"a\":1}" },
    .{ .kind = .signals, .json = "{}" },
    .{ .kind = .signals, .json = "{\"a\":true,\"b\":\"\\u003cs\",\"c\":-1.5e3,\"a\":false}" },
};

/// js and signals items that are not JSON of their shape, with no
/// control byte and no `<`.
pub const scripts_invalid = [_]ScriptItem{
    .{ .kind = .js, .json = "{\"code\":\"x()\"}" },
    .{ .kind = .js, .json = "{\"code\":1,\"values\":{}}" },
    .{ .kind = .js, .json = "{\"code\":\"x\",\"values\":[]}" },
    .{ .kind = .js, .json = "{\"code\":\"x\",\"values\":{},\"z\":1}" },
    .{ .kind = .js, .json = "{\"code\":\"x\",\"code\":\"y\",\"values\":{}}" },
    .{ .kind = .js, .json = "{\"c\\u006fde\":\"x\",\"values\":{}}" },
    .{ .kind = .js, .json = "{\"code\":\"x\",\"values\":{}" },
    .{ .kind = .js, .json = "{\"code\":\"x\",\"values\":{}} x" },
    .{ .kind = .js, .json = script_nested(json_validate.depth_max + 1) },
    .{ .kind = .js, .json = "" },
    .{ .kind = .signals, .json = "{\"a\":null}" },
    .{ .kind = .signals, .json = "{\"a\":{}}" },
    .{ .kind = .signals, .json = "{\"a\":[1]}" },
    .{ .kind = .signals, .json = "[1]" },
    .{ .kind = .signals, .json = "{\"a\":1,}" },
    .{ .kind = .signals, .json = "\"a\"" },
    .{ .kind = .signals, .json = "{a:1}" },
    .{ .kind = .signals, .json = "{\"a\":01}" },
    .{ .kind = .signals, .json = "{\"a\":\"\\x\"}" },
    .{ .kind = .signals, .json = "{\"a\":\"\\udc00\"}" },
};

/// Placements and removals the server must find valid (protocol 23):
/// a selector of 1 to `selector_max` bytes with no control byte, a
/// placement's ended by a line feed, its markup as html's. The script
/// faults' `script_valid` picks from these too; `script_byte` does not,
/// as `<` and a line feed are a placement's markup.
pub const targets_valid = [_]ScriptItem{
    .{ .kind = .append, .json = "#list\n<li id=\"x\">x</li>" },
    .{ .kind = .prepend, .json = "ul > li:first-child\n" },
    .{ .kind = .before, .json = "[data-x=\"a b\"]\n<p>one\n\ntwo</p>" },
    .{ .kind = .after, .json = "#a\n\r\n<b>\t</b>\r" },
    .{ .kind = .remove, .json = "#row-1" },
};

/// Placements and removals the server must refuse, a violation: no line
/// feed after a placement's selector, an empty selector, a control byte
/// in a removal's. A selector at and over `selector_max` does not fit
/// `items_fault_room`: the sidecar simulation's tests hold that bound
/// (`sim_sidecar_engine.zig`).
pub const targets_invalid = [_]ScriptItem{
    .{ .kind = .append, .json = "#list" },
    .{ .kind = .after, .json = "\n<b>x</b>" },
    .{ .kind = .remove, .json = "" },
    .{ .kind = .remove, .json = "#a\n" },
    .{ .kind = .prepend, .json = "#a\t#b\nx" },
    .{ .kind = .append, .json = "#a\n<b>\x01</b>" },
};

comptime {
    for (targets_valid ++ targets_invalid) |item| {
        assert(item.kind.targets());
        assert(item.json.len < items_fault_room - protocol.item_header_size - 1);
    }
}

/// The markup a placement brings to the page: its bytes past its
/// selector and line feed; none for any other item, or one with no line
/// feed (refused before its page is weighed).
fn placement_markup_len(item: ScriptItem) u32 {
    if (!item.kind.places()) return 0;
    const end = std.mem.indexOfScalar(u8, item.json, '\n') orelse return 0;
    return @intCast(item.json.len - end - 1);
}

comptime {
    @setEvalBranchQuota(10_000);
    for (scripts_valid ++ scripts_invalid) |item| {
        assert(item.json.len < items_fault_room - protocol.item_header_size - 1);
        for (item.json) |byte| assert(byte >= 0x20 and byte != 0x7f and byte != '<');
    }
}

/// The tables above against the validator the server runs, at every
/// start: a table that says "invalid" of an item the server finds valid
/// makes the model expect a refusal the server never gives (seed 92,
/// a depth one short of its doc).
pub fn scripts_check() void {
    for (scripts_valid) |item| {
        assert(json_validate.validate(item.json, script_shape(item.kind)) == null);
    }
    for (scripts_invalid) |item| {
        assert(json_validate.validate(item.json, script_shape(item.kind)) != null);
    }
}

pub fn script_shape(kind: protocol.ItemKind) json_validate.Shape {
    return switch (kind) {
        .html, .append, .prepend, .before, .after, .remove => unreachable,
        .js => .js,
        .signals => .signals,
    };
}

/// A js or signals item, or a placement or a removal, with its header:
/// a valid one, one that is not of its shape, or a valid js or signals
/// item with `<` or a control byte put in at random (in a string,
/// between tokens, or anywhere: refused for the byte, whether or not it
/// leaves the JSON valid). Returns the item as built but for that byte.
pub fn item_script_build(prng: *PRNG, encoder: *Encoder, fault: ItemsFault) ScriptItem {
    const item = switch (fault) {
        .script_valid => if (prng.boolean())
            scripts_valid[prng.index(&scripts_valid)]
        else
            targets_valid[prng.index(&targets_valid)],
        .script_byte => scripts_valid[prng.index(&scripts_valid)],
        .script_json => if (prng.boolean())
            scripts_invalid[prng.index(&scripts_invalid)]
        else
            targets_invalid[prng.index(&targets_invalid)],
        else => unreachable,
    };
    encoder.int(u8, @intFromEnum(item.kind));
    if (fault != .script_byte) {
        encoder.int(u32, @intCast(item.json.len));
        encoder.bytes(item.json);
        return item;
    }
    const at = prng.int_inclusive(usize, item.json.len);
    const byte: u8 = if (prng.boolean()) '<' else switch (prng.int_inclusive(u8, 0x20)) {
        0x20 => 0x7f,
        else => |control| control,
    };
    encoder.int(u32, @intCast(item.json.len + 1));
    encoder.bytes(item.json[0..at]);
    encoder.int(u8, byte);
    encoder.bytes(item.json[at..]);
    assert(!item.kind.targets());
    return item;
}

/// The session part, `[byte]` or `[byte][user 16 LE]`; returns the
/// change the server takes from it (none for one it refuses). A revoke
/// names a user of the pool; a sign-in now and then one too.
pub fn session_build(prng: *PRNG, encoder: *Encoder, shape: SessionShape) App.SessionChange {
    const unknown_min = @intFromEnum(protocol.SessionByte.revoke_sign_in) + 1;
    switch (shape) {
        .none, .sign_out, .unknown_byte => {
            encoder.int(u8, switch (shape) {
                .none => @intFromEnum(protocol.SessionByte.none),
                .sign_out => @intFromEnum(protocol.SessionByte.sign_out),
                .unknown_byte => prng.range_inclusive(u8, unknown_min, 255),
                else => unreachable,
            });
            return if (shape == .sign_out) .sign_out else .none;
        },
        .sign_in, .sign_in_zero, .revoke, .revoke_sign_in, .revoke_zero => {
            const byte: protocol.SessionByte = switch (shape) {
                .sign_in, .sign_in_zero => .sign_in,
                .revoke, .revoke_zero => .revoke,
                .revoke_sign_in => .revoke_sign_in,
                else => unreachable,
            };
            const pool_user = users_pool[prng.index(&users_pool)];
            const user: u128 = switch (shape) {
                .sign_in_zero, .revoke_zero => 0,
                .sign_in => if (prng.boolean()) pool_user else prng.int(u128) | 1,
                .revoke, .revoke_sign_in => pool_user,
                else => unreachable,
            };
            encoder.int(u8, @intFromEnum(byte));
            encoder.int(u128, @byteSwap(user));
            if (user == 0) return .none;
            return switch (byte) {
                .sign_in => .{ .sign_in = user },
                .revoke => .{ .revoke = user },
                .revoke_sign_in => .{ .revoke_sign_in = user },
                else => unreachable,
            };
        },
    }
}

/// The rows each write expects: each insert changes its one row, so
/// unstated, `any` or exactly 1 is taken; the one `rows_wrong_index`
/// names expects 2, and its write fails, rolled back
/// (`.rows_mismatch`); `rows_kind` other than 0 is a byte past the kinds
/// (`.rows_kind_unknown`), a violation.
pub fn rows_build(prng: *PRNG, encoder: *Encoder, shape: HandleShape) void {
    for (0..shape.writes) |index| {
        if (shape.rows_kind != 0 and index == 0) {
            encoder.int(u8, shape.rows_kind);
            encoder.int(u32, 0);
            continue;
        }
        if (shape.rows_wrong_index == @as(u8, @intCast(index))) {
            encoder.int(u8, @intFromEnum(protocol.RowsKind.exactly));
            encoder.int(u32, 2);
            continue;
        }
        const kind = prng.enum_uniform(protocol.RowsKind);
        encoder.int(u8, @intFromEnum(kind));
        encoder.int(u32, if (kind == .exactly) 1 else 0);
    }
}

/// `[sql_len][sql][param_count][params]`: the insert of one row, its
/// email new (or taken, for the write that fails).
pub fn write_build(env: *Env, encoder: *Encoder, shape: HandleShape, index: u8) Row {
    const prng = &env.prng;
    const parameters_max = shape.parameters_max_index == index;
    const sql: []const u8 = if (parameters_max) insert_sql_parameters_max else insert_sql;
    const sql_len: usize = if (shape.sql_len_index == index) shape.sql_len else sql.len;
    encoder.int(u16, @intCast(sql_len));
    if (sql_len >= sql.len) {
        encoder.bytes(sql);
        @memset(encoder.buf[encoder.len..][0 .. sql_len - sql.len], ' ');
        encoder.len += @intCast(sql_len - sql.len);
    } else {
        // Shorter than the insert: none at all.
        assert(sql_len == 0);
    }
    const parameters: u8 = if (parameters_max) protocol.parameters_max else 2;
    encoder.int(u8, parameters);

    var email_buf: [16]u8 = undefined;
    const email = if (shape.fails_index == index)
        taken_email
    else
        std.fmt.bufPrint(&email_buf, "f{d}", .{env.email_next}) catch unreachable;
    env.email_next += 1;
    encoder.int(u8, @intFromEnum(protocol.TypeTag.text));
    encoder.int(u16, @intCast(email.len));
    const email_at = encoder.len;
    encoder.bytes(email);

    const code_len: u32 = if (shape.code_len_index == index)
        shape.code_len
    else if (shape.frame_full and index + 1 == shape.writes)
        frame_full_code_len(encoder, shape, index)
    else if (shape.frame_full)
        65_300
    else
        prng.int_inclusive(u32, 24);
    assert(code_len <= protocol.cell_value_max);
    encoder.int(u8, @intFromEnum(protocol.TypeTag.text));
    encoder.int(u16, @intCast(code_len));
    const code_at = encoder.len;
    encoder.letters(prng, code_len);
    if (parameters_max) {
        for (2..protocol.parameters_max) |_| encoder.int(u8, @intFromEnum(protocol.TypeTag.null));
    }
    return .{
        .email_at = email_at,
        .email_len = @intCast(email.len),
        .code_at = code_at,
        .code_len = code_len,
    };
}

/// The code of the last write of a full frame: what is left once the
/// dispatch count and the list are kept room for.
pub fn frame_full_code_len(encoder: *const Encoder, shape: HandleShape, index: u8) u32 {
    _ = index;
    // Written so far of this write: SQL length, SQL, parameter count,
    // the email's tag, length and bytes; to come: the code's tag and
    // length, then the dispatch count and the list: its count, each
    // item's header, and the page.
    const headers = @as(u32, shape.items) * protocol.item_header_size;
    const after = 1 + 2 + 1 + 1 + headers + shape.page_len;
    assert(encoder.room() >= after);
    return encoder.room() - after;
}

/// `[name_len][name][args_len][args]`: a worker of this project, with an
/// id and a JSON body.
pub fn dispatch_build(env: *Env, encoder: *Encoder) void {
    const prng = &env.prng;
    const name = @tagName(worker_operations[prng.index(worker_operations)]);
    encoder.int(u8, @intCast(name.len));
    encoder.bytes(name);
    const body = "{\"n\":1}";
    encoder.int(u16, 16 + body.len);
    var id: [16]u8 = undefined;
    prng.fill(&id);
    encoder.bytes(&id);
    encoder.bytes(body);
}

pub fn handle_random(env: *Env, encoder: *Encoder) HandleRecord {
    const prng = &env.prng;
    const len = switch (prng.int_inclusive(u8, 9)) {
        0...4 => prng.int_inclusive(u32, 16),
        5...7 => prng.int_inclusive(u32, 256),
        8 => prng.int_inclusive(u32, 8_192),
        9 => prng.int_inclusive(u32, answer_max),
        else => unreachable,
    };
    prng.fill(encoder.buf[0..len]);
    // Now and then a header the server reads past: a short status,
    // mostly `ok`, no session change, keep now and then, a few writes.
    if (len >= 7 and prng.boolean()) {
        const status_len: u16 = if (prng.chance(PRNG.ratio(3, 4)))
            2
        else
            prng.int_inclusive(u16, 2);
        encoder.buf[2..4].* = "ok".*;
        std.mem.writeInt(u16, encoder.buf[0..2], status_len, .big);
        encoder.buf[2 + status_len] = 0;
        encoder.buf[3 + status_len] = prng.int_inclusive(u8, 1);
        encoder.buf[4 + status_len] = prng.int_inclusive(u8, 3);
        // Now and then no writes, no dispatches, and a list that fills
        // the rest: one the server may take.
        const dispatch_count_at = 5 + @as(u32, status_len);
        if (dispatch_count_at < len and prng.boolean()) {
            encoder.buf[4 + status_len] = 0;
            encoder.buf[dispatch_count_at] = 0;
            items_random(prng, encoder.buf[dispatch_count_at + 1 .. len]);
        }
    }
    encoder.len = len;
    return .{
        .verdict = .either,
        .len = len,
        .write_count_at = 0,
        .writes_start = 0,
        .write_count = 0,
        .dispatch_count_at = 0,
        .dispatch_count = 0,
        .items_at = len,
    };
}

/// A list of items that fills `list` exactly, when it can: up to four,
/// their lengths at random, mostly html, of letters and the bytes a
/// page may hold (TAB, LF, CR, `<`), now and then random bytes or a
/// random kind.
pub fn items_random(prng: *PRNG, list: []u8) void {
    if (list.len == 0) return;
    const header = protocol.item_header_size;
    const count: u8 = @intCast(@min(prng.int_inclusive(u8, 4), (list.len - 1) / header));
    list[0] = count;
    var pos: usize = 1;
    for (0..count) |index| {
        const after = (count - index - 1) * header;
        const room = list.len - pos - header - after;
        const len = if (index + 1 == count) room else prng.int_inclusive(usize, room);
        list[pos] = if (prng.chance(PRNG.ratio(1, 8)))
            prng.int(u8)
        else
            @intFromEnum(protocol.ItemKind.html);
        std.mem.writeInt(u32, list[pos + 1 ..][0..4], @intCast(len), .big);
        pos += header;
        // Random bytes, as the buffer holds them, now and then.
        if (!prng.chance(PRNG.ratio(1, 4))) {
            for (list[pos..][0..len]) |*byte| {
                byte.* = if (prng.chance(PRNG.ratio(1, 16)))
                    "\t\n\r<"[prng.int_inclusive(u8, 3)]
                else
                    'a' + prng.int_inclusive(u8, 25);
            }
        }
        pos += len;
    }
    // A count of none leaves the rest: bytes after the list.
    if (count > 0) assert(pos == list.len);
}

/// A valid answer cut at one byte: refused wherever it is cut (a header,
/// write or dispatch cut short, no dispatch count or item count, or an
/// item cut short: the list runs to the answer's end).
pub fn handle_truncate(env: *Env, encoder: *Encoder, context: HandleContext) HandleRecord {
    const prng = &env.prng;
    const shape = handle_shape_valid(env, context);
    var record = handle_build(env, encoder, context, shape);
    if (record.len == 0) return record;
    // Mostly at or around a section's edge.
    const edges = [_]u32{
        0,
        2,
        record.write_count_at + 1,
        record.writes_start,
        record.dispatch_count_at,
        record.items_at,
        record.items_at + 1,
        if (record.item_count > 0) record.item_at[record.item_count - 1] else record.items_at,
    };
    const cut = if (prng.boolean())
        prng.int_inclusive(u32, record.len - 1)
    else
        @min(record.len - 1, edges[prng.index(&edges)] +| prng.int_inclusive(u32, 2) -| 1);
    assert(cut < record.len);
    record.len = cut;
    record.verdict = .refuse;
    return record;
}

/// A valid answer with one field changed. The verdict is the server's
/// to choose unless the change refuses the answer whatever follows it.
pub fn handle_mutate(env: *Env, encoder: *Encoder, context: HandleContext) HandleRecord {
    const prng = &env.prng;
    var shape = handle_shape_valid(env, context);
    if (context.mutation) {
        shape.writes = @max(shape.writes, 1);
        if (context.dispatch_room > 0) shape.dispatches = @max(shape.dispatches, 1);
    }
    var record = handle_build(env, encoder, context, shape);
    var field = prng.enum_weighted(HandleField, env.weights.handle_field);
    const writes_fields = field == .sql_len or field == .param_count or
        field == .param_tag or field == .param_len;
    if (writes_fields and record.write_count == 0) field = .write_count;
    const dispatch_fields = field == .name_len or field == .args_len;
    if (dispatch_fields and record.dispatch_count == 0) field = .dispatch_count;
    const item_fields = field == .item_kind or field == .item_len;
    if (item_fields and record.item_count == 0) field = .item_count;
    record.verdict = handle_field_mutate(env, encoder, context, &record, field);
    record.len = encoder.len;
    return record;
}

pub fn handle_field_mutate(
    env: *Env,
    encoder: *Encoder,
    context: HandleContext,
    record: *HandleRecord,
    field: HandleField,
) Verdict {
    const prng = &env.prng;
    const buf = encoder.buf;
    const len = record.len;
    switch (field) {
        .status_len => {
            const actual = std.mem.readInt(u16, buf[0..2], .big);
            const value = value_mutate(prng, actual, u16, len);
            std.mem.writeInt(u16, buf[0..2], value, .big);
            if (value == actual) return record.verdict;
            // A status cut short, or with bytes that are not its own, is
            // none the build read.
            return if (2 + @as(u32, value) + 3 > len) .refuse else .refuse_any;
        },
        .write_count => {
            const at = record.write_count_at;
            const value = value_mutate(prng, record.write_count, u8, 255);
            buf[at] = value;
            if (value == record.write_count) return record.verdict;
            if (value > protocol.writes_max) return .refuse;
            if (!context.mutation and value > 0) return .refuse_any;
            return .either;
        },
        .sql_len => {
            const at = record.write_at[prng.int_inclusive(u8, record.write_count - 1)];
            const actual = std.mem.readInt(u16, buf[at..][0..2], .big);
            const value = value_mutate(prng, actual, u16, len - @as(u32, @intCast(at)));
            std.mem.writeInt(u16, buf[at..][0..2], value, .big);
            if (value == actual) return record.verdict;
            if (value == 0 or value > protocol.sql_max) return .refuse;
            return if (at + 2 + @as(u32, value) + 1 > len) .refuse else .either;
        },
        .param_count => {
            const at = record.write_at[prng.int_inclusive(u8, record.write_count - 1)];
            const count_at = at + 2 + std.mem.readInt(u16, buf[at..][0..2], .big);
            buf[count_at] = value_mutate(prng, buf[count_at], u8, 255);
            return if (buf[count_at] == 2) record.verdict else .either;
        },
        .param_tag => {
            const row = record.rows[prng.int_inclusive(u8, record.write_count - 1)];
            const tag_at = (if (prng.boolean()) row.email_at else row.code_at) - 3;
            buf[tag_at] = prng.int(u8);
            if (buf[tag_at] == @intFromEnum(protocol.TypeTag.text)) return record.verdict;
            _ = std.meta.intToEnum(protocol.TypeTag, buf[tag_at]) catch return .refuse;
            return .either;
        },
        .param_len => {
            const row = record.rows[prng.int_inclusive(u8, record.write_count - 1)];
            const len_at = (if (prng.boolean()) row.email_at else row.code_at) - 2;
            const actual = std.mem.readInt(u16, buf[len_at..][0..2], .big);
            const value = value_mutate(prng, actual, u16, len - len_at);
            std.mem.writeInt(u16, buf[len_at..][0..2], value, .big);
            return if (value == actual) record.verdict else .either;
        },
        .item_count, .item_kind, .item_len, .item_byte => {
            return handle_items_mutate(env, encoder, record, field);
        },
        else => return handle_dispatch_mutate(env, encoder, context, record, field),
    }
}

/// The render's list of a valid answer, html items of letters, changed.
/// Its count changed, the list is refused: fewer items leave bytes after
/// the last, more are cut short. An item's kind changed to any other is
/// refused: none of `ItemKind`, js or signals that are letters, not
/// JSON, or a placement of letters with no line feed after its
/// selector. A removal of letters may be a valid one, its verdict the
/// server's to choose, as its length or any byte changed.
pub fn handle_items_mutate(
    env: *Env,
    encoder: *Encoder,
    record: *HandleRecord,
    field: HandleField,
) Verdict {
    const prng = &env.prng;
    const buf = encoder.buf;
    const len = record.len;
    assert(record.items_at < len);
    switch (field) {
        .item_count => {
            const actual = buf[record.items_at];
            assert(actual == record.item_count);
            buf[record.items_at] = value_mutate(prng, actual, u8, 255);
            return if (buf[record.items_at] == actual) record.verdict else .refuse;
        },
        .item_kind => {
            const at = record.item_at[prng.int_inclusive(u8, record.item_count - 1)];
            assert(buf[at] == @intFromEnum(protocol.ItemKind.html));
            buf[at] = prng.int(u8);
            if (buf[at] == @intFromEnum(protocol.ItemKind.html)) return record.verdict;
            if (buf[at] == @intFromEnum(protocol.ItemKind.remove)) return .either;
            const item_len = std.mem.readInt(u32, buf[at + 1 ..][0..4], .big);
            const bytes = buf[at + protocol.item_header_size ..][0..item_len];
            const placement = std.meta.intToEnum(protocol.ItemKind, buf[at]) catch
                return .refuse;
            // Letters with a line break (`line_breaks`): a selector and
            // markup, perhaps valid.
            if (placement.places() and std.mem.indexOfAny(u8, bytes, "\r\n") != null) {
                return .either;
            }
            return .refuse;
        },
        .item_len => {
            const len_at = record.item_at[prng.int_inclusive(u8, record.item_count - 1)] + 1;
            const actual = std.mem.readInt(u32, buf[len_at..][0..4], .big);
            const value = value_mutate(prng, actual, u32, len - len_at);
            std.mem.writeInt(u32, buf[len_at..][0..4], value, .big);
            return if (value == actual) record.verdict else .either;
        },
        .item_byte => {
            const at = prng.range_inclusive(u32, record.items_at, len - 1);
            const actual = buf[at];
            buf[at] = prng.int(u8);
            return if (buf[at] == actual) record.verdict else .either;
        },
        else => unreachable,
    }
}

pub fn handle_dispatch_mutate(
    env: *Env,
    encoder: *Encoder,
    context: HandleContext,
    record: *HandleRecord,
    field: HandleField,
) Verdict {
    const prng = &env.prng;
    const buf = encoder.buf;
    const len = record.len;
    switch (field) {
        .dispatch_count => {
            const at = record.dispatch_count_at;
            const value = value_mutate(prng, record.dispatch_count, u8, 255);
            buf[at] = value;
            if (value == record.dispatch_count) return record.verdict;
            if (value > constants.dispatches_per_handle_max) return .refuse;
            if (!context.mutation and value > 0) return .refuse_any;
            return .either;
        },
        .name_len => {
            const at = record.dispatch_at[prng.int_inclusive(u8, record.dispatch_count - 1)];
            const actual = buf[at];
            buf[at] = value_mutate(prng, actual, u8, 255);
            if (buf[at] == actual) return record.verdict;
            if (buf[at] == 0 or buf[at] > constants.worker_name_max) return .refuse;
            return .either;
        },
        .args_len => {
            const at = record.dispatch_at[prng.int_inclusive(u8, record.dispatch_count - 1)];
            const args_at = at + 1 + buf[at];
            const actual = std.mem.readInt(u16, buf[args_at..][0..2], .big);
            const value = value_mutate(prng, actual, u16, len - args_at);
            std.mem.writeInt(u16, buf[args_at..][0..2], value, .big);
            if (value == actual) return record.verdict;
            if (value < 16 or value > constants.worker_args_max) return .refuse;
            return if (args_at + 2 + @as(u32, value) > len) .refuse else .either;
        },
        .count_dropped => {
            // The dispatch count's byte taken out: the writes run on
            // into the dispatches.
            const at = record.dispatch_count_at;
            stdx.copy_left(.inexact, u8, buf[at .. len - 1], buf[at + 1 .. len]);
            encoder.len = len - 1;
            return .either;
        },
        .byte_inserted => {
            if (len == answer_max) return record.verdict;
            const edges = [_]u32{
                record.write_count_at + 1,
                record.writes_start,
                record.dispatch_count_at,
                record.items_at,
                record.items_at + 1,
            };
            const at = edges[prng.index(&edges)];
            stdx.copy_right(.inexact, u8, buf[at + 1 .. len + 1], buf[at..len]);
            buf[at] = prng.int(u8);
            encoder.len = len + 1;
            return .either;
        },
        else => unreachable,
    }
}

/// A length or count changed as the generator's modes say: one off
/// either way, zero, the type's most, past the end of what is there,
/// or any value.
pub fn value_mutate(prng: *PRNG, actual: anytype, comptime T: type, left: u32) T {
    const max = std.math.maxInt(T);
    return switch (prng.int_inclusive(u8, 5)) {
        0 => actual +| 1,
        1 => actual -| 1,
        2 => 0,
        3 => max,
        4 => @intCast(@min(max, left +| 1)),
        5 => prng.int(T),
        else => unreachable,
    };
}

// =====================================================================
// Route results.
// =====================================================================

pub fn route_make(env: *Env) RouteRecord {
    const mode = env.prng.enum_weighted(RouteMode, env.weights.route);
    var encoder: Encoder = .{ .buf = env.answer };
    return switch (mode) {
        .valid => route_build(env, &encoder, route_shape_valid(env)),
        .limit => route_build(env, &encoder, route_shape_limit(env)),
        .mutated => route_mutate(env, &encoder),
        .truncated => route_truncate(env, &encoder),
        .random => route_random(env, &encoder),
    };
}

pub fn route_shape_valid(env: *Env) RouteShape {
    const prng = &env.prng;
    const queries = if (prng.chance(PRNG.ratio(1, 8)))
        prng.int_inclusive(u8, protocol.queries_max)
    else
        prng.int_inclusive(u8, 3);
    // Now and then a page of the engine: two of the many operations,
    // too rare otherwise for a navigation to reach its document.
    const operations = if (prng.chance(PRNG.ratio(1, 4)))
        engine_page_operations
    else
        route_operations;
    var operation = operations[prng.index(operations)];
    // For a read's request, mostly a read: a write is refused
    // (`route_answer_make`).
    if (env.request.kind == .one_trip_read or env.request.kind == .live_read) {
        for (0..4) |_| {
            if (!operation.is_mutation()) break;
            operation = operations[prng.index(operations)];
        }
    }
    // A collection's GET, mostly to the live operation its route names,
    // so that a stream's request keeps its place; now and then to
    // another, live or not, and it lets it go.
    if (env.request.active and env.request.kind == .live_read and
        prng.chance(PRNG.ratio(3, 4)))
    {
        operation = live_route_operation;
    }
    return .{
        .operation = @intFromEnum(operation),
        .body_len = if (prng.chance(PRNG.ratio(1, 8)))
            prng.int_inclusive(u32, App.route_body_max)
        else
            prng.int_inclusive(u32, 64),
        .queries = queries,
        .text_len = prng.int_inclusive(u32, 32),
    };
}

pub fn route_shape_limit(env: *Env) RouteShape {
    const prng = &env.prng;
    var shape = route_shape_valid(env);
    shape.body_len = prng.int_inclusive(u32, 16);
    shape.queries = @max(shape.queries, 1);
    switch (prng.enum_weighted(RouteLimit, env.weights.route_limit)) {
        .queries_at => shape.queries = protocol.queries_max,
        .queries_over => shape.queries = protocol.queries_max + 1,
        .declarations_at => return route_shape_declarations(shape, false),
        .declarations_over => return route_shape_declarations(shape, true),
        .body_at => shape.body_len = App.route_body_max,
        .body_over => shape.body_len = App.route_body_max + 1,
        .sql_at, .sql_over, .sql_empty => |limit| {
            shape.sql_len_index = prng.int_inclusive(u8, shape.queries - 1);
            shape.sql_len = switch (limit) {
                .sql_at => protocol.sql_max,
                .sql_over => protocol.sql_max + 1,
                .sql_empty => 0,
                else => unreachable,
            };
        },
        .keys_fewer => shape.keys_delta = -1,
        .keys_more => shape.keys_delta = 1,
        .key_mode => shape.key_mode_wrong_index = prng.int_inclusive(u8, shape.queries - 1),
        .trailing => shape.trailing = prng.range_inclusive(u8, 1, 8),
        .no_query_count => shape.no_query_count = true,
        .rows_two => shape.rows_two_index = prng.int_inclusive(u8, shape.queries - 1),
    }
    return shape;
}

/// Three queries whose text parameters make the declarations exactly
/// `declarations_max` bytes, or one more:
///   [query_count] 3 × ([mode][sql_len][sql][param_count][tag][len][text])
///   [key_count] 3 × ([key_len][key][mode]), keys of one byte.
pub fn route_shape_declarations(shape_in: RouteShape, over: bool) RouteShape {
    var shape = shape_in;
    const query_fixed = 1 + 2 + declaration_sql.len + 1 + 1 + 2;
    const fixed = 1 + 3 * query_fixed + 1 + 3 * (1 + 1 + 1);
    const texts: u32 = protocol.declarations_max + @as(u32, @intFromBool(over)) - @as(u32, fixed);
    shape.queries = 3;
    shape.keys_delta = 0;
    shape.text_lens = .{ texts / 3, texts / 3, texts - 2 * (texts / 3) };
    for (shape.text_lens.?) |text_len| assert(text_len <= protocol.cell_value_max);
    return shape;
}

/// What the server must do with a route result built from `shape`, its
/// declarations `declarations_len` bytes.
pub fn route_verdict(shape: RouteShape, declarations_len: u32) Verdict {
    if (shape.no_query_count) return .refuse;
    if (shape.body_len > App.route_body_max) return .refuse_kept;
    if (declarations_len > protocol.declarations_max) return .refuse;
    if (shape.queries > protocol.queries_max) return .refuse;
    if (shape.sql_len_index != null) {
        if (shape.sql_len == 0 or shape.sql_len > protocol.sql_max) return .refuse;
    }
    if (shape.keys_delta != 0) return .refuse;
    if (shape.key_mode_wrong_index != null) return .refuse;
    if (shape.trailing > 0) return .refuse;
    if (shape.rows_two_index != null) return .refuse_kept;
    return .accept;
}

pub fn route_build(env: *Env, encoder: *Encoder, shape: RouteShape) RouteRecord {
    const prng = &env.prng;
    encoder.int(u16, shape.operation);
    var id: [16]u8 = undefined;
    prng.fill(&id);
    encoder.bytes(&id);
    encoder.int(u16, @intCast(shape.body_len));
    encoder.letters(prng, shape.body_len);
    var record: RouteRecord = .{
        .verdict = undefined,
        .len = 0,
        .operation = shape.operation,
        .body_len = shape.body_len,
        .query_count = shape.queries,
        .rows_two = shape.rows_two_index != null,
        .key_count_at = 0,
    };
    const declarations_at = encoder.len;
    if (!shape.no_query_count) {
        encoder.int(u8, shape.queries);
        var modes: [queries_built_max]protocol.QueryMode = undefined;
        for (modes[0..shape.queries], 0..) |*mode, index| {
            record.query_at[index] = encoder.len;
            mode.* = if (prng.boolean()) .query else .query_all;
            if (shape.rows_two_index == @as(u8, @intCast(index))) mode.* = .query;
            declaration_build(env, encoder, shape, @intCast(index), mode.*);
        }
        record.key_count_at = encoder.len;
        const keys: u8 = @intCast(@as(i16, shape.queries) + shape.keys_delta);
        encoder.int(u8, keys);
        for (0..keys) |index| {
            record.key_at[index] = encoder.len;
            const mode: protocol.QueryMode = if (index < shape.queries) modes[index] else .query;
            const wrong = shape.key_mode_wrong_index == @as(u8, @intCast(index));
            encoder.int(u8, 1);
            encoder.bytes("k");
            encoder.int(u8, @intFromEnum(mode) ^ @intFromBool(wrong));
        }
        encoder.letters(prng, shape.trailing);
    }
    record.len = encoder.len;
    record.verdict = route_verdict(shape, encoder.len - declarations_at);
    return record;
}

/// `[mode][sql_len][sql][param_count][params]`: a query of
/// `login_codes` by one text parameter.
pub fn declaration_build(
    env: *Env,
    encoder: *Encoder,
    shape: RouteShape,
    index: u8,
    mode: protocol.QueryMode,
) void {
    encoder.int(u8, @intFromEnum(mode));
    const sql_len: u32 = if (shape.sql_len_index == index) shape.sql_len else declaration_sql.len;
    encoder.int(u16, @intCast(sql_len));
    if (sql_len > 0) {
        assert(sql_len >= declaration_sql.len);
        const rows_two = shape.rows_two_index == index;
        encoder.bytes(if (rows_two) declaration_sql_two_rows else declaration_sql);
        @memset(encoder.buf[encoder.len..][0 .. sql_len - declaration_sql.len], ' ');
        encoder.len += sql_len - @as(u32, declaration_sql.len);
    }
    encoder.int(u8, 1);
    const text_len = if (shape.text_lens) |lens| lens[index] else shape.text_len;
    encoder.int(u8, @intFromEnum(protocol.TypeTag.text));
    encoder.int(u16, @intCast(text_len));
    encoder.letters(&env.prng, text_len);
}

/// A valid route result cut at one byte: refused, wherever the cut is
/// (nothing may follow the keys, so nothing may be missing either).
pub fn route_truncate(env: *Env, encoder: *Encoder) RouteRecord {
    var record = route_build(env, encoder, route_shape_valid(env));
    assert(record.verdict == .accept);
    const prng = &env.prng;
    const edges = [_]u32{
        2,
        18,
        route_body_at,
        route_body_at + record.body_len,
        record.key_count_at,
    };
    record.len = if (prng.boolean())
        prng.int_inclusive(u32, record.len - 1)
    else
        @min(record.len - 1, edges[prng.index(&edges)] +| prng.int_inclusive(u32, 2) -| 1);
    record.verdict = .refuse;
    return record;
}

pub fn route_random(env: *Env, encoder: *Encoder) RouteRecord {
    const prng = &env.prng;
    const len = switch (prng.int_inclusive(u8, 3)) {
        0, 1 => prng.int_inclusive(u32, 64),
        2 => prng.int_inclusive(u32, 1_024),
        3 => prng.int_inclusive(u32, 140_000),
        else => unreachable,
    };
    prng.fill(encoder.buf[0..len]);
    // Now and then an operation and a short body the server reads past.
    if (len >= route_body_at and prng.boolean()) {
        const operation = route_operations[prng.index(route_operations)];
        std.mem.writeInt(u16, encoder.buf[0..2], @intFromEnum(operation), .big);
        std.mem.writeInt(u16, encoder.buf[18..20], prng.int_inclusive(u16, 8), .big);
    }
    encoder.len = len;
    return .{
        .verdict = .either,
        .len = len,
        .operation = 0,
        .body_len = 0,
        .query_count = 0,
        .key_count_at = 0,
    };
}

/// A valid route result with one field changed. Refused whatever follows
/// when the change is to a value the server refuses on sight, or to a
/// mode or a key count, which the keys must repeat; otherwise the
/// server's to choose.
pub fn route_mutate(env: *Env, encoder: *Encoder) RouteRecord {
    const prng = &env.prng;
    var shape = route_shape_valid(env);
    shape.queries = @max(shape.queries, 1);
    var record = route_build(env, encoder, shape);
    assert(record.verdict == .accept);
    const field = prng.enum_weighted(RouteField, env.weights.route_field);
    record.verdict = route_field_mutate(env, encoder, &record, field);
    record.len = encoder.len;
    return record;
}

pub fn route_field_mutate(
    env: *Env,
    encoder: *Encoder,
    record: *RouteRecord,
    field: RouteField,
) Verdict {
    const prng = &env.prng;
    const buf = encoder.buf;
    const len = record.len;
    const query = prng.int_inclusive(u8, record.query_count - 1);
    switch (field) {
        .operation => {
            const value: u16 = switch (prng.int_inclusive(u8, 2)) {
                0 => prng.int(u16),
                1 => @intFromEnum(prng.enum_uniform(App.Operation)),
                2 => @intFromEnum(App.Operation.root),
                else => unreachable,
            };
            std.mem.writeInt(u16, buf[0..2], value, .big);
            // The operation the route result names now (`route_checked`).
            record.operation = value;
            const operation = std.meta.intToEnum(App.Operation, value) catch return .refuse;
            if (operation == .root) return .refuse;
            // No request runs a worker's function, nor a cron's
            // handle.
            if (operation.is_worker()) return .refuse;
            if (App.is_cron(operation)) return .refuse;
            return if (route_operation(value)) .accept else .either;
        },
        .body_len => {
            const actual: u16 = @intCast(record.body_len);
            const value = value_mutate(prng, actual, u16, len - route_body_at);
            std.mem.writeInt(u16, buf[18..20], value, .big);
            if (value == record.body_len) return .accept;
            if (route_body_at + @as(u32, value) > len) return .refuse;
            if (value > App.route_body_max) return .refuse_kept;
            return .either;
        },
        .query_count => {
            const at = route_body_at + record.body_len;
            buf[at] = value_mutate(prng, record.query_count, u8, 255);
            if (buf[at] == record.query_count) return .accept;
            if (buf[at] > protocol.queries_max) return .refuse;
            return .either;
        },
        .query_mode => {
            const at = record.query_at[query];
            const actual = buf[at];
            buf[at] = value_mutate(prng, actual, u8, 255);
            return if (buf[at] == actual) .accept else .refuse;
        },
        .sql_len => {
            const at = record.query_at[query] + 1;
            const actual = std.mem.readInt(u16, buf[at..][0..2], .big);
            const value = value_mutate(prng, actual, u16, len - @as(u32, @intCast(at)));
            std.mem.writeInt(u16, buf[at..][0..2], value, .big);
            if (value == actual) return .accept;
            if (value == 0 or value > protocol.sql_max) return .refuse;
            return .either;
        },
        .param_count => {
            const at = record.query_at[query] + 1 + 2 + declaration_sql.len;
            buf[at] = value_mutate(prng, buf[at], u8, 255);
            return if (buf[at] == 1) .accept else .either;
        },
        .param_len => {
            const at = record.query_at[query] + 1 + 2 + declaration_sql.len + 1 + 1;
            const actual = std.mem.readInt(u16, buf[at..][0..2], .big);
            const value = value_mutate(prng, actual, u16, len - @as(u32, @intCast(at)));
            std.mem.writeInt(u16, buf[at..][0..2], value, .big);
            return if (value == actual) .accept else .either;
        },
        .key_count => {
            const at = record.key_count_at;
            buf[at] = value_mutate(prng, record.query_count, u8, 255);
            return if (buf[at] == record.query_count) .accept else .refuse;
        },
        .key_len => {
            const at = record.key_at[query];
            buf[at] = value_mutate(prng, buf[at], u8, 255);
            return if (buf[at] == 1) .accept else .either;
        },
        .key_mode => {
            const at = record.key_at[query] + 2;
            const actual = buf[at];
            buf[at] = value_mutate(prng, actual, u8, 255);
            return if (buf[at] == actual) .accept else .refuse;
        },
        .trailing => {
            const count = prng.range_inclusive(u32, 1, 16);
            encoder.letters(prng, count);
            return .refuse;
        },
    }
}
