//! Aggregated unit-test entry point — one binary that contains every
//! test block across the project. Mirrors TigerBeetle's
//! `src/unit_tests.zig` pattern.
//!
//! **Why this exists:** `zig build unit-test` runs each module's
//! tests directly in-process, which is great for dev speed but
//! leaves no binary on disk to attach kcov/perf/gdb to. This file,
//! paired with `zig build unit-test-build`, produces
//! `./zig-out/bin/unit-test` — the kcov-attachable artifact
//! the coverage pipeline (plan Phase G.0.b) needs.
//!
//! **When to update:** add an `_ = @import` line for the new file whenever
//! a new file gains a `test { ... }` block. The `unit_tests_aggregator_is_complete`
//! test at the bottom catches silent omissions — walks the tree and
//! asserts every test-carrying file is imported here.
//!
//! Linux-only imports are gated by `builtin.target.os.tag`. The
//! binary itself builds on both Linux and macOS; Linux-gated modules
//! contribute zero tests when cross-compiled.
//!
//! **Port note — TB quine adaptation:** TigerBeetle's
//! `src/unit_tests.zig` uses a self-updating quine: the file contains
//! its own source as a string literal and rewrites the import list
//! from a directory walk under `SNAP_UPDATE=1`. We port the
//! assertion half (walk-and-check) but not the auto-regenerate half —
//! our OS-gated import structure doesn't match TB's flat single
//! `comptime` block, so regenerating in-place is non-trivial. The
//! assertion alone closes the "silent coverage gap" failure mode
//! the TB quine exists to prevent.

const std = @import("std");
const builtin = @import("builtin");

/// The shop is this binary's `project` module, as in every other
/// binary. Its own tests run in a binary of their own, where it is the
/// root (`build_shop_tests` in build.zig).
pub const dte = @import("dte.zig");

comptime {
    // Root-level app modules.
    _ = @import("app.zig");
    _ = @import("dte/protocol.zig");
    _ = @import("dte/message.zig");
    _ = @import("dte/html.zig");
    _ = @import("dte/worker.zig");
    _ = @import("wal_test.zig");
    _ = @import("wal_recovery_test.zig");
    _ = @import("annotation_comment.zig");
    _ = @import("annotation_scanner.zig");
    _ = @import("annotation_scanner_test.zig");
    _ = @import("compile_facts_test.zig");
    _ = @import("compile_facts_scan.zig");
    _ = @import("compile_facts_scan_test.zig");
    _ = @import("compiler_app.zig");
    _ = @import("compile_files_test.zig");
    _ = @import("compile_orchestrator.zig");
    _ = @import("compile_orchestrator_test.zig");
    _ = @import("compile_read.zig");
    _ = @import("compile_record.zig");
    _ = @import("compile_record_place.zig");
    _ = @import("compile_read_test.zig");
    _ = @import("compile_emit_test.zig");
    _ = @import("compile_take_test.zig");
    _ = @import("annotation_scanner_worker_test.zig");
    _ = @import("annotation_code.zig");
    _ = @import("annotation_code_test.zig");
    _ = @import("annotation_body_checks.zig");
    _ = @import("annotation_handle_checks.zig");
    _ = @import("annotation_handle_checks_test.zig");
    _ = @import("annotation_folders.zig");
    _ = @import("annotation_plugins.zig");
    _ = @import("annotation_size_test.zig");
    _ = @import("annotation_render_checks.zig");
    _ = @import("annotation_render_checks_test.zig");
    _ = @import("annotation_handle_end.zig");
    _ = @import("annotation_get_writes.zig");
    _ = @import("annotation_placement.zig");
    _ = @import("annotation_native_sql.zig");
    _ = @import("annotation_zig_helpers.zig");
    _ = @import("annotation_zig_outside.zig");
    _ = @import("annotation_zig_phases.zig");
    _ = @import("annotation_zig_plan.zig");
    _ = @import("annotation_rust.zig");
    _ = @import("annotation_rust_glue.zig");
    _ = @import("annotation_rust_project.zig");
    _ = @import("annotation_rust_reads.zig");
    _ = @import("annotation_rust_workers.zig");
    _ = @import("annotation_query_limit.zig");
    _ = @import("annotation_mistakes.zig");
    _ = @import("annotation_row_as_list.zig");
    _ = @import("annotation_audit.zig");
    _ = @import("annotation_plans.zig");
    _ = @import("annotation_plans_test.zig");
    _ = @import("annotation_write_places.zig");
    _ = @import("audit_facts.zig");
    _ = @import("annotation_sql.zig");
    _ = @import("annotation_binding.zig");
    _ = @import("annotation_call_shape_test.zig");
    _ = @import("annotation_database_use_test.zig");
    _ = @import("annotation_binding_test.zig");
    _ = @import("tree_sitter.zig");
    _ = @import("client_html.zig");
    _ = @import("client_literals.zig");
    _ = @import("client_rust_test.zig");
    _ = @import("client_zig_test.zig");
    _ = @import("client_selector.zig");
    _ = @import("client_closure.zig");
    _ = @import("client_js.zig");
    _ = @import("client_markup.zig");
    _ = @import("client_build.zig");
    _ = @import("client_build_test.zig");
    _ = @import("client_build_audit_test.zig");
    _ = @import("client_build_cases_test.zig");
    _ = @import("client_build_review_test.zig");
    _ = @import("annotation_client.zig");
    _ = @import("annotation_imports.zig");
    _ = @import("annotation_files.zig");
    _ = @import("client_engine.zig");
    _ = @import("client_engine_check.zig");
    _ = @import("client_assets_css.zig");
    _ = @import("client_assets_test.zig");
    _ = @import("client_unknown.zig");
    _ = @import("compile_compare_app.zig");
    _ = @import("compile_compare_edits.zig");
    _ = @import("compile_compare_tree.zig");
    _ = @import("client_unknown_test.zig");
    _ = @import("copyhound.zig");
    _ = @import("build_lock.zig");
    _ = @import("build_memory.zig");
    _ = @import("neutral_paths.zig");
    _ = @import("xz_stream.zig");
    _ = @import("dev_machine.zig");
    _ = @import("project_guide.zig");
    _ = @import("project_root.zig");
    _ = @import("project_settings.zig");
    _ = @import("arguments_gone.zig");
    _ = @import("project_tools.zig");
    _ = @import("start_address.zig");
    _ = @import("check_none.zig");
    _ = @import("check_folders.zig");
    _ = @import("compiler_said.zig");
    _ = @import("compiler_said_rust.zig");
    _ = @import("command_error.zig");
    _ = @import("error_texts_test.zig");
    _ = @import("error_texts_unnamed_test.zig");
    _ = @import("dte/failure_words.zig");
    _ = @import("dte/start_error.zig");
    _ = @import("start_refusal.zig");
    _ = @import("pack_start.zig");
    _ = @import("start_command.zig");
    _ = @import("terminal.zig");
    _ = @import("terminal_paint.zig");
    _ = @import("working.zig");
    _ = @import("start_runs.zig");
    _ = @import("trace_file.zig");
    _ = @import("write_ledger.zig");
    _ = @import("kit_forms.zig");
    _ = @import("kit_pipe.zig");
    _ = @import("kit_serve.zig");
    _ = @import("kit_worker.zig");
    _ = @import("protocol_page_test.zig");
    _ = @import("css_tokenizer.zig");
    _ = @import("build_diagnostic.zig");
    _ = @import("build_diagnostic_rust.zig");
    _ = @import("build_diagnostic_zig.zig");
    _ = @import("database_guarantees.zig");
    _ = @import("database_guarantees_test.zig");
    _ = @import("annotation_migrations.zig");
    _ = @import("annotation_migrations_test.zig");
    _ = @import("annotation_queries.zig");
    _ = @import("annotation_queries_test.zig");
    _ = @import("build_diagnostic_schema.zig");
    _ = @import("build_diagnostic_examples.zig");
    _ = @import("reference.zig");
    _ = @import("dte/limits.zig");
    _ = @import("docs_check.zig");
    _ = @import("dte/supervisor.zig");
    _ = @import("dte/start_failure.zig");
    _ = @import("dte/write_places.zig");
    _ = @import("dte/admin.zig");

    // SQLite-backed modules.
    _ = @import("dte/storage.zig");
    _ = @import("dte/disk.zig");
    _ = @import("dte/sqlite.zig");
    _ = @import("dte/migrations.zig");
    _ = @import("dte/authorizer_test.zig");
    _ = @import("dte/migrations_test.zig");
    _ = @import("dte/data_mark.zig");
    _ = @import("dte/migrations_kept_test.zig");
    _ = @import("dte/database_lock.zig");
    _ = @import("dte/database_files.zig");
    _ = @import("dte/database_copy.zig");
    _ = @import("dte/panic_test.zig");
    _ = @import("data_folder.zig");
    _ = @import("create_command.zig");
    _ = @import("backup_command.zig");
    _ = @import("restore_command.zig");
    _ = @import("deleted_row_test.zig");
    _ = @import("server_arguments.zig");
    _ = @import("rescue.zig");
    _ = @import("reset_command.zig");
    _ = @import("reset_power_test.zig");
    _ = @import("replay.zig");
    _ = @import("state_machine_test.zig");

    // Framework tests.
    _ = @import("dte/bench.zig");
    _ = @import("dte/failure_page.zig");
    _ = @import("dte/handler.zig");
    // Over the fixture in dte/testdata/binding/, inside this
    // module's root (src/), as every file it imports.
    _ = @import("dte/handler_dispatch_test.zig");
    _ = @import("dte/handler_random.zig");
    _ = @import("dte/reference_given.zig");
    _ = @import("dte/http.zig");
    _ = @import("dte/http_response.zig");
    _ = @import("dte/io.zig");
    _ = @import("dte/io/test.zig");
    _ = @import("dte/iops.zig");
    _ = @import("dte/list.zig");
    _ = @import("dte/marks.zig");
    _ = @import("dte/message_pool.zig");
    _ = @import("dte/multiversion.zig");
    _ = @import("dte/parse.zig");
    _ = @import("dte/route_table.zig");
    _ = @import("dte/route_table_test.zig");
    _ = @import("dte/pending_dispatch.zig");
    _ = @import("dte/processor.zig");
    _ = @import("dte/json_check.zig");
    _ = @import("dte/prefetch_params.zig");
    _ = @import("dte/query_string.zig");
    _ = @import("dte/queue.zig");
    _ = @import("dte/read_only_storage.zig");
    _ = @import("dte/response_pool.zig");
    _ = @import("dte/revocations.zig");
    _ = @import("dte/scratch_memory.zig");
    _ = @import("dte/set_associative_cache.zig");
    _ = @import("dte/shm_bus.zig");
    _ = @import("dte/sqlite_memory.zig");
    _ = @import("dte/statement_cache.zig");
    _ = @import("dte/statement_cache_test.zig");
    _ = @import("dte/storage_reads_hold_test.zig");
    _ = @import("dte/shm_layout.zig");
    _ = @import("dte/shm_process.zig");
    _ = @import("dte/sidecar_dispatch.zig");
    _ = @import("dte/sse.zig");
    _ = @import("dte/storage_own_writes_test.zig");
    _ = @import("dte/client_wire.zig");
    _ = @import("dte/wire_vectors.zig");
    _ = @import("dte/rust_constants.zig");
    _ = @import("dte/files.zig");
    _ = @import("dte/server_dev_files.zig");
    _ = @import("dte/testing/bridge_log.zig");
    _ = @import("dte/testing/paths.zig");
    _ = @import("dte/testing/port_held.zig");
    _ = @import("dte/testing/tls_server.zig");
    _ = @import("dte/testing/bucket_server.zig");
    _ = @import("dte/pack_name.zig");
    _ = @import("dte/pack_fields.zig");
    _ = @import("dte/pack_store.zig");
    _ = @import("dte/pack_link.zig");
    _ = @import("dte/pack_memory.zig");
    _ = @import("dte/pack_contract.zig");
    _ = @import("dte/pack_folder.zig");
    _ = @import("dte/pack_sign.zig");
    _ = @import("dte/pack_call.zig");
    _ = @import("dte/pack_cloud.zig");
    _ = @import("dte/pack_admission.zig");
    _ = @import("dte/pack_pass.zig");
    _ = @import("dte/time.zig");
    _ = @import("dte/auth.zig");
    _ = @import("dte/secrets.zig");
    _ = @import("dte/checksum.zig");
    _ = @import("dte/cron.zig");
    _ = @import("dte/runs.zig");
    _ = @import("dte/first_start.zig");
    _ = @import("dte/stop_wait.zig");
    _ = @import("dte/cross_site.zig");
    _ = @import("dte/declines.zig");
    _ = @import("dte/live.zig");
    _ = @import("dte/server_streams.zig");
    _ = @import("dte/saves.zig");
    _ = @import("dte/server_saves.zig");
    _ = @import("dte/server_mutations.zig");
    _ = @import("dte/server_processes.zig");
    _ = @import("dte/failure_record.zig");
    _ = @import("dte/control_bytes.zig");
    _ = @import("dte/json_validate.zig");
    _ = @import("dte/server_failures.zig");
    _ = @import("failures_command.zig");
    _ = @import("call_text.zig");
    _ = @import("check_lists.zig");
    _ = @import("check_steps.zig");
    _ = @import("check_data.zig");
    _ = @import("check_before.zig");
    _ = @import("check_play.zig");
    _ = @import("check_kept.zig");
    _ = @import("check_made.zig");
    _ = @import("check_refusal_examples.zig");
    _ = @import("check_packs.zig");
    _ = @import("check_page.zig");
    _ = @import("check_has.zig");
    _ = @import("check_pages.zig");
    _ = @import("check_pages_has.zig");
    _ = @import("check_run.zig");
    _ = @import("check_pages_install.zig");
    _ = @import("check_data.zig");
    _ = @import("check_failure.zig");
    _ = @import("check_notes.zig");
    _ = @import("check_shown.zig");
    _ = @import("check_units.zig");
    _ = @import("check_worker_code.zig");
    _ = @import("check_worker_said.zig");
    _ = @import("check_worker_sandbox.zig");
    _ = @import("check_worker_standin.zig");
    _ = @import("repl.zig");
    _ = @import("repl_shown.zig");
    _ = @import("repl_command.zig");
    _ = @import("check_audit.zig");
    _ = @import("check_audit_list.zig");
    _ = @import("check_random.zig");
    _ = @import("check_random_less.zig");
    _ = @import("check_random_tables.zig");
    _ = @import("check_random_inputs.zig");
    _ = @import("check_random_endings.zig");
    _ = @import("check_random_steps.zig");
    _ = @import("replay_command.zig");

    // NOTE: dte/stdx/* files are intentionally NOT imported
    // here. unit_tests.zig has `stdx` wired as a module (via
    // build.zig's `addImport("stdx", ...)`), and Zig rejects
    // importing the same file via both a module path and a direct
    // filesystem path. Their tests are a program of their own, rooted
    // at dte/stdx/stdx.zig (`stdx-test`, `build_unit_tests`).
    //
    // Trace engine + event tests (need libc).
    _ = @import("trace_event.zig");
    _ = @import("trace.zig");
    _ = @import("trace_command.zig");
    _ = @import("benchmark_quiet.zig");
    _ = @import("benchmark_requests.zig");
    _ = @import("benchmark_verdict.zig");
    _ = @import("benchmark_forward.zig");
    _ = @import("benchmark_sender.zig");
    _ = @import("benchmark_counts.zig");
    _ = @import("benchmark_played.zig");
    _ = @import("benchmark_rates.zig");
    _ = @import("benchmark_round.zig");
    _ = @import("benchmark_command.zig");

    // Shell + scripts.
    _ = @import("shell.zig");
    _ = @import("scripts.zig");
    _ = @import("scripts/cfo.zig");
    _ = @import("scripts/changelog.zig");
    _ = @import("scripts/bridge_compare.zig");
    _ = @import("scripts/compare.zig");
    _ = @import("scripts/guarantees.zig");
    _ = @import("scripts/release.zig");

    // What the CLI builds a user's server with.
    _ = @import("source_archive.zig");
    _ = @import("toolchain.zig");

    // tidy.zig (TB src/tidy.zig port at 8977868dd) is intentionally
    // NOT imported here. The architectural file is in place — it's
    // the discipline-as-tests primitive that should eventually
    // replace scripts/style_check.zig — but the codebase has 1001
    // accumulated violations across 100 files (long lines, defer
    // newlines, banned patterns, dead code, type-function naming).
    // Wiring tidy into the aggregator now would block all CI red
    // until cleanup converges (~days of focused work). Run tidy
    // standalone via `zig build tidy` for incremental cleanup; add
    // `_ = @import("tidy.zig");` here once `zig build tidy` returns
    // green. Tracked as a follow-up in
    // `docs/plans/benchmark-tracking.md`.

    // Linux-only (io_uring, unix sockets, SHM).
    if (builtin.target.os.tag == .linux) {
        _ = @import("dte/message_bus.zig");
        _ = @import("dte/io/linux.zig");
        _ = @import("dte/worker_dispatch.zig");
        _ = @import("worker_integration_test.zig");
        _ = @import("zig_sidecar.zig");
        // The core as a library: its header, and the one process it opens.
        _ = @import("sidecar_core.zig");
        // Its structures for the Rust SDK, from the same types.
        _ = @import("sidecar_core_rust.zig");
    }
}

// --- Quine assertion ---
//
// Walks the repo, finds every `.zig` file with a `test ` line, and
// asserts each is imported somewhere in THIS file. Catches the
// silent-coverage-gap failure mode the file header warns about.
// TB's analog at `src/unit_tests.zig` uses a full self-updating
// quine; we port the assertion half only (see port note above).

const max_source_files: u32 = 8192;

const skip_dirs = [_][]const u8{
    ".git",
    ".zig-cache",
    "zig-out",
    "node_modules",
    "coverage",
    "docs",
    "adapters",
    "addons",
    ".framework",
    ".kissly",
    // Zig toolchain — vendored stdlib, ~960 .zig files not ours.
    "zig",
    // Examples carry their own tests not aggregated here.
    "examples",
    // Vendored / generated under src/ are name-matched anywhere
    // in the path; this catches src/vendor/,
    // src/dte/stdx/vendored/.
    "vendor",
    "generated",
    "vendored",
    // TypeScript packages ship JS tests, not Zig.
    "packages",
    // Template dir is not source.
    "templates",
};

// Files with `test ` lines that are deliberately excluded from the
// aggregator: fuzz_tests.zig is its own `fuzz` binary (not a
// unit-test target), unit_tests.zig IS this file.
const excluded_files = [_][]const u8{
    "src/unit_tests.zig",
    "src/fuzz_tests.zig",
    "src/fuzz_lib.zig",
    // Fuzzer entry points — their tests run under fuzz, not
    // unit-test.
    "src/fuzz.zig",
    "src/replay_fuzz.zig",
    "src/message_bus_fuzz.zig",
    "src/row_format_fuzz.zig",
    "src/worker_dispatch_fuzz.zig",
    // A binary of its own (`build_memory_snapshot` in build.zig), run by
    // `test-sidecar`: its numbers are of the example's production server.
    "src/memory_snapshot_test.zig",
    // A binary of its own too (`build_project_tests`), run by
    // `test-project`: it has the example's project, and starts its server.
    "src/sim_production.zig",
    // Simulation entry (sim.zig imports its own deps).
    "src/sim.zig",
    "src/sim_sidecar.zig",
    "src/sim_sidecar_answers.zig",
    "src/sim_sidecar_calls.zig",
    "src/sim_sidecar_changes.zig",
    "src/sim_sidecar_concurrency.zig",
    "src/sim_sidecar_harness.zig",
    "src/sim_sidecar_cron.zig",
    "src/sim_sidecar_trial.zig",
    "src/sim_sidecar_engine.zig",
    "src/sim_sidecar_failures.zig",
    "src/sim_sidecar_files.zig",
    "src/sim_sidecar_packs.zig",
    "src/sim_sidecar_guarantees.zig",
    "src/sim_sidecar_lifecycle.zig",
    "src/sim_sidecar_native.zig",
    "src/sim_sidecar_places.zig",
    "src/sim_sidecar_random.zig",
    "src/sim_sidecar_references.zig",
    "src/sim_sidecar_mutation_time.zig",
    "src/sim_sidecar_round_trips.zig",
    "src/sim_sidecar_saves.zig",
    "src/sim_sidecar_sessions.zig",
    "src/sim_sidecar_sql_values.zig",
    // A test root of its own (`build_sidecar_sim` in build.zig), run by
    // `test-sidecar`: the server in it has another number of slots.
    "src/sim_sidecar_slots.zig",
    "src/sim_sidecar_stop.zig",
    "src/sim_sidecar_streams.zig",
    "src/sim_sidecar_workers.zig",
    // The sidecar simulation's OS: its test runs with the simulation
    // (`sim_sidecar.zig` imports it), whose project it is compiled with.
    "src/sim_os.zig",
    "src/sim_io.zig",
    "src/sim_connection_streams.zig",
    "src/sim_connection_bounds.zig",
    "src/sim_connection_refusal.zig",
    "src/sim_connection_answers.zig",
    // Rule H on threads, built with ThreadSanitizer as a test root of
    // its own (build.zig, unit-test): in this binary it would run
    // without the sanitizer, which is what it checks with.
    "src/handoff_tsan_test.zig",
    // Benchmark files — compiled as separate binaries by build.zig.
    "src/aegis_checksum_benchmark.zig",
    "src/bridge_benchmark.zig",
    "src/hmac_session_benchmark.zig",
    "src/wal_parse_benchmark.zig",
    "src/route_match_benchmark.zig",
    "src/pack_name_benchmark.zig",
    "src/state_machine_benchmark.zig",
    // Test binaries of their own, each built with options this one
    // does not have (the path of the built server; the scaffold).
    "src/integration_tests.zig",
    // Imported by integration_tests.zig, in its binary.
    "src/integration_packs_tests.zig",
    "src/integration_tests_data.zig",
    "src/integration_tests_commands.zig",
    "src/integration_tests_errors.zig",
    "src/integration_tests_keep.zig",
    "src/integration_tests_room.zig",
    "src/integration_tests_address.zig",
    "src/integration_tests_saves.zig",
    "src/project_tests.zig",
    // The application of `packages/compiler/`, built and run: a binary of
    // its own, run by `zig build test-compiler-app`.
    "src/compiler_app_test.zig",
    "src/compile_record_test.zig",
    // The cross-language replay: a binary of its own, run by
    // `zig build test-adapter-replay`.
    "src/adapter_replay.zig",
    // Every project built two ways: a program, `zig build test-compile`.
    "src/compile_compare.zig",
    "src/compile_compare_samples.zig",
    // The Zig adapter beside a server's shared memory: a binary of its own,
    // run by `zig build test-zig-adapter`.
    "src/adapter_serve_test.zig",
    // Imported by project_tests.zig, in its binary.
    "src/project_tests_fingerprint.zig",
    "src/project_tests_call_text.zig",
    "src/project_tests_check.zig",
    "src/project_tests_check_pages.zig",
    "src/project_tests_check_has.zig",
    "src/project_tests_check_kept.zig",
    "src/project_tests_check_units.zig",
    "src/project_tests_check_beside_dev.zig",
    "src/project_tests_check_random.zig",
    "src/project_tests_check_workers.zig",
    "src/project_tests_failure_page.zig",
    "src/project_tests_mistakes.zig",
    "src/project_tests_shape.zig",
    "src/project_tests_guide.zig",
    "src/project_tests_constraints.zig",
    "src/project_tests_binding.zig",
    "src/project_tests_build_digest.zig",
    "src/project_tests_query_param.zig",
    "src/project_tests_sql_effects.zig",
    "src/project_tests_client.zig",
    "src/project_tests_client_outcome.zig",
    "src/project_tests_assets.zig",
    "src/project_tests_accounts.zig",
    "src/project_tests_handle_answers.zig",
    "src/project_tests_migrations.zig",
    "src/project_tests_dev_refusal.zig",
    "src/project_tests_dev_end.zig",
    "src/project_tests_dev_repaint.zig",
    "src/project_tests_stop.zig",
    "src/project_tests_terminal.zig",
    "src/project_tests_handoff.zig",
    "src/project_tests_reasons.zig",
    "src/project_tests_places.zig",
    "src/project_tests_sign_out.zig",
    "src/project_tests_two_tabs.zig",
    "src/project_tests_said_once.zig",
    "src/project_tests_trace.zig",
    "src/project_tests_write_places.zig",
    "src/project_tests_one_processor.zig",
    "src/project_tests_first_app.zig",
    "src/project_tests_zig_workers.zig",
    "src/project_tests_rust.zig",
    "src/project_tests_repl.zig",
    "src/project_tests_zig.zig",
    "src/project_tests_plugins.zig",
    "src/project_tests_zig_mistakes.zig",
    "src/project_tests_files.zig",
    "src/project_tests_one_part.zig",
    "src/project_tests_recipe_chaining_actions.zig",
    "src/project_tests_recipe_one_source_of_truth.zig",
    "src/project_tests_recipe_ask_dont_trust.zig",
    "src/project_tests_recipe_keep_old_promises.zig",
    "src/project_tests_load_failure.zig",
    "src/project_tests_size.zig",
    "src/project_tests_zig_size.zig",
    "src/project_tests_assert.zig",
    "src/project_tests_shop.zig",
    // project-tests binary too: a whole number JavaScript would round.
    "src/project_tests_whole_numbers.zig",
    // Build-script entry points.
    "build.zig",
    // stdx — wired as a module via build.zig's addImport("stdx").
    // Importing stdx files directly here conflicts with the module
    // path. Their tests are `stdx-test` (`build_unit_tests`).
    "src/dte/stdx/stdx.zig",
    "src/dte/stdx/bit_set.zig",
    "src/dte/stdx/bounded_array.zig",
    "src/dte/stdx/error_shape.zig",
    "src/dte/stdx/flags.zig",
    "src/dte/stdx/near.zig",
    "src/dte/stdx/part.zig",
    "src/dte/stdx/prng.zig",
    "src/dte/stdx/radix.zig",
    "src/dte/stdx/ring_buffer.zig",
    "src/dte/stdx/sort_test.zig",
    "src/dte/stdx/stack.zig",
    "src/dte/stdx/time_units.zig",
    "src/dte/stdx/zipfian.zig",
    "src/dte/stdx/testing/snaptest.zig",
};

fn should_skip_dir(name: []const u8) bool {
    for (skip_dirs) |skip| {
        if (std.mem.eql(u8, name, skip)) return true;
    }
    return false;
}

fn should_exclude(path: []const u8) bool {
    for (excluded_files) |excluded| {
        if (std.mem.eql(u8, path, excluded)) return true;
    }
    return false;
}

fn file_has_test_block(allocator: std.mem.Allocator, dir: std.fs.Dir, path: []const u8) !bool {
    const contents = dir.readFileAlloc(allocator, path, 4 * 1024 * 1024) catch |err| switch (err) {
        error.FileTooBig => return false,
        else => return err,
    };
    defer allocator.free(contents);

    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimLeft(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "test ") or
            std.mem.startsWith(u8, trimmed, "test \""))
        {
            return true;
        }
    }
    return false;
}

test "unit_tests_aggregator_is_complete" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const allocator = arena.allocator();

    var root = std.fs.cwd().openDir(".", .{ .iterate = true }) catch |err| {
        std.debug.print("quine: cannot open cwd: {s}\n", .{@errorName(err)});
        return err;
    };
    defer root.close();

    // Load this file's contents once so we can substring-check imports.
    const self_contents = try root.readFileAlloc(
        allocator,
        "src/unit_tests.zig",
        1 * 1024 * 1024,
    );

    // Not `Dir.walk`: it opens every directory before we could skip it,
    // and one of the build's cache can go in that moment, deleted by a
    // test that runs beside this one (seen on 2026-12-31).
    var directories = std.ArrayList([]const u8).init(allocator);
    try directories.append(".");

    var test_files = std.ArrayList([]const u8).init(allocator);
    var file_count: u32 = 0;

    while (directories.pop()) |directory_path| {
        var directory = try root.openDir(directory_path, .{ .iterate = true });
        defer directory.close();

        var entries = directory.iterate();
        while (try entries.next()) |entry| {
            const path = if (std.mem.eql(u8, directory_path, "."))
                try allocator.dupe(u8, entry.name)
            else
                try std.fs.path.join(allocator, &.{ directory_path, entry.name });

            if (entry.kind == .directory) {
                if (!should_skip_dir(entry.name)) try directories.append(path);
                continue;
            }
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, path, ".zig")) continue;

            // Exclude files that are intentionally not aggregated.
            if (should_exclude(path)) continue;

            file_count += 1;
            try std.testing.expect(file_count <= max_source_files);

            if (try file_has_test_block(allocator, root, path)) try test_files.append(path);
        }
    }
    try std.testing.expect(test_files.items.len > 0);

    // For each test-carrying file, assert `@import("<path>")` appears
    // in this file's source. The @import strings are relative to this
    // file's directory (src/), so strip the leading "src/" from the
    // walker-collected path before building the needle.
    var missing = std.ArrayList([]const u8).init(allocator);
    for (test_files.items) |path| {
        const import_path = if (std.mem.startsWith(u8, path, "src/"))
            path["src/".len..]
        else
            path;
        const needle = try std.fmt.allocPrint(allocator, "@import(\"{s}\")", .{import_path});
        if (std.mem.indexOf(u8, self_contents, needle) == null) {
            try missing.append(path);
        }
    }

    if (missing.items.len > 0) {
        std.debug.print(
            "\n==========================================================\n" ++
                "Coverage-gap: {d} test-carrying file(s) are not imported\n" ++
                "in unit_tests.zig. Either add them to the\n" ++
                "`comptime {{}}` block, or add them to `excluded_files`\n" ++
                "above with a rationale comment.\n\n" ++
                "Missing imports:\n",
            .{missing.items.len},
        );
        for (missing.items) |path| std.debug.print("  - {s}\n", .{path});
        std.debug.print("==========================================================\n", .{});
        return error.AggregatorIncomplete;
    }
}
