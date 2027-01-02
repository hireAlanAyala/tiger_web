#!/usr/bin/env bash
# Run the gates a commit must pass, on the working tree as it is, and
# record that tree when every gate passed. The pre-commit hook
# (src/scripts/pre-commit.sh) refuses a commit whose files are not the
# ones recorded, so a red gate stops the commit mechanically.
#
# Usage: bash src/scripts/gates.sh          every gate; after one that
#                                      fails, no other is started
#        bash src/scripts/gates.sh --keep-going   every gate, whatever fails
#        bash src/scripts/gates.sh --quick  the gates of minutes; accepted for
#                                      a commit on a branch, never on main
#        bash src/scripts/gates.sh --docs   tidy only; accepted for a commit
#                                      that changes only documentation
#
# Several clones of this repository on one machine run their gates
# through one queue (gates_slot_take, below).
#
# First, in either mode: no file that differs from HEAD is over tidy's
# blob limit (256 KiB; tidy itself sees only committed history), but the
# ones tidy exempts by name. Then,
# when the build cache is over its bound (8 GiB) and nothing else is
# using it, it is emptied (build_cache_trim, below).
# --quick (owner, 2026-12-29): the gates that write into the tree, the
# unit tests, the SDKs' surface, and the one gate CI does not run
# (ledger). The rest run on
# GitHub, some on the branch's pull request and all once when it lands
# (src/scripts/land.sh), and main gets nothing before they pass there: run
# here too, they took the machine for twenty minutes a change, and a loaded
# machine failed them by itself. A failure is told half an hour later, on
# the branch.
# The gates (each a `./zig/zig` command). Those that write into the tree
# run first, one at a time; most of the rest run side by side; those
# that measure time run last, one at a time (gates_first, gates_together
# and gates_alone, below):
#   build tidy            what smoke runs of it, before anything is
#                         compiled but tidy itself
#   build ci -- smoke     CI's smoke job: fmt --check, check (the shop),
#                         check (the TypeScript example's project), tidy,
#                         scripts --help
#   build ci -- scan      CI's canonical scan (--registry-check) and the
#                         freshness of examples/ecommerce-zig/generated/,
#                         of the reference pages, of packages/vectors/ and
#                         of the Rust SDK's generated constants
#   build unit-test, build bench, build test, build test-sidecar,
#   build fuzz -- smoke, build test-adapter: the rest of CI's test job
#   build test-zig-adapter  CI's test job: the Zig sidecar's adapter
#                         (packages/zig/, working, not official) over a
#                         project of its own, and the program over a pipe
#   build test-adapter-replay
#                         CI's test job: the first app in TypeScript on a
#                         real server, each CALL it answered given to the
#                         Zig one, every byte compared
#                         (src/adapter_replay.zig)
#   build test-compiler-app
#                         CI's test job, on x86-64: the application of
#                         packages/compiler/ built as a user's project is,
#                         its own `kissly check`, and the repository's Zig
#                         projects sent to it as it runs
#                         (src/compiler_app_test.zig)
#   build scripts -- coverage --skip-kcov
#                         what CI's coverage job runs under kcov, without
#                         it: each fuzzer with that job's events and its
#                         fixed seed, from the one list of them
#                         (src/scripts/coverage.zig). The job's unit tests
#                         are the unit-test gate's
#   build test-surface    CI's core job: each SDK's calls held to the one
#                         list of them, packages/vectors/surface.json,
#                         both ways (src/scripts/surface_check.ts), and
#                         the check held to what it must catch. Needs the
#                         root's node_modules and the Rust toolchain below
#   build test-rust       CI's core job: the Rust SDK on its pinned
#                         toolchain, refusing any other (rustfmt, clippy,
#                         its tests; src/scripts/test_rust.sh). Fails,
#                         never skips, where that toolchain is missing
#   build test-install    CI's test job: the script a person installs
#                         `kissly` with, against a server of files here
#                         (src/scripts/install_test.ts). No network
#   build test-kit        CI's handoff job: the adapter kit on its own broken
#                         adapters (packages/kit/controls/), then on
#                         TypeScript's, whose report must be the one kept in
#                         packages/kit/reports/ (src/kit_runner.zig)
#   build ledger          not in CI: the large writes of
#                         a fixed size in the production server, against
#                         src/write_ledger.txt (src/write_ledger.zig)
#   build test-integration
#   build test-transfer   CI's test job: the core as a library between
#                         separate processes, every byte compared, and
#                         every planted fault caught
#                         (src/transfer_driver.zig). Its five million
#                         messages (test-transfer-full) are CI's alone
#   build test-compile    CI's test job, on x86-64: every project of the
#                         repository built two ways, every file compared,
#                         and every planted damage seen; then projects
#                         changed a little and built again and again
#                         in one folder, some builds killed
#                         (src/compile_compare.zig). --quick runs it
#                         without the project of a thousand actions
#   build test-compile -- --second=app
#                         CI's test job, on x86-64: the same projects, each
#                         built once more with the application of
#                         packages/compiler/ making the two files it can,
#                         and every project it does not take yet by name;
#                         then the small changes, with that application's
#                         server killed in the middle of some builds
#                         (src/compile_compare_app.zig). --quick runs the
#                         planted faults and the changes of two projects
#   example               CI's clients job's example script
#                         (src/scripts/ci.zig): the CLI built, the
#                         TypeScript example's production build
#                         (`npm run build`), and the freshness of its
#                         committed framework/ (example_gate, below)
#   build test-project    CI's test-project job, all of its parts
#   build test-client     the end of CI's clients job: the browser
#                         engine's model and its tests in a headless
#                         Chromium (fails where no browser is found)
# What CI runs and the gates do not: the rest of the clients job's
# example script (its npm ci, the native addon for every platform, a
# new project scaffolded with npm ci), the test job's npm ci at the
# root (the gates use the root's node_modules as installed; the
# adapter tests refuse to fetch a tsx), the fuzz job's seeded run,
# shellcheck of zig/download.sh and the install scripts, and a shallow
# clone (tidy needs the whole history; a developer's clone always has it).
#
# Every git command in a gate sees the working tree as if it were all
# staged (GIT_INDEX_FILE, below): the tree the gates record. So the
# freshness check compares the scan's output with the files as they
# were, committed or not, and tidy sees files not yet added.
#
# A failing gate's output is kept in .git/gates/failures/ (in a
# worktree, under that worktree's own git directory), with
# the date, the gate and the tree it ran on: a fuzz seed in it can be
# run again (zig build fuzz -- <fuzzer> <seed>).
#
# Install the hook once (git runs it; the file is not tracked; worktrees
# share the one hooks directory):
#   hook=$(git rev-parse --git-path hooks/pre-commit)
#   printf '#!/bin/sh\nexec bash src/scripts/pre-commit.sh\n' > "$hook"
#   chmod +x "$hook"
set -u
cd "$(git rev-parse --show-toplevel)"
# The repository's own directory: .git, or, in a worktree (`git
# worktree add`), where .git points, which holds that worktree's index.
git_dir=$(git rev-parse --git-dir)
state=$git_dir/gates
mkdir -p "$state/failures" "$state/logs"

mode=all
keep_going=0
for argument in "$@"; do
    case "$argument" in
        --docs) mode=docs ;;
        --quick) mode=quick ;;
        --keep-going) keep_going=1 ;;
        *)
            echo "gates.sh: unknown argument $argument (--quick, --docs, --keep-going)"
            exit 2
            ;;
    esac
done

# The index of the working tree as it is: git's index with everything
# added. Written to the file named by $1.
index_of_worktree() {
    cp "$git_dir/index" "$1"
    GIT_INDEX_FILE=$1 git add -A >/dev/null 2>&1
}

tree_of_worktree() {
    local index
    index=$(mktemp)
    index_of_worktree "$index"
    GIT_INDEX_FILE=$index git write-tree
    rm -f "$index"
}

gates_docs=("build tidy")
# One at a time. `tidy` first and by itself, though smoke runs it too: what
# it finds most, a line that is too long, is said in seconds, and not after
# what smoke compiles. The others write generated files into the tree and
# compare them, and smoke also reads the whole tree. Every other gate reads
# some of those files, and one read while it is written is cut short.
gates_first=(
    "build tidy"
    "build ci -- smoke"
    "build ci -- scan"
    "example"
)
# Side by side (gates_run, below), the longest first. What two of them
# share is safe to share: the build cache is Zig's to lock, zig-out/ is
# installed by a rename and only when it differs, a server's port is the
# kernel's to give and names its shared memory, and what a test makes in
# /tmp has its process's id in it (src/dte/testing/paths.zig).
gates_together=(
    "build test-project"
    "build unit-test"
    "build test-kit"
    "build test"
    "build ledger"
    "build scripts -- coverage --skip-kcov --concurrency=2"
    "build fuzz -- smoke"
    "build test-sidecar"
    "build test-adapter"
    "build test-zig-adapter"
    "build test-adapter-replay"
    "build test-compiler-app"
    "build test-surface"
    "build test-install"
    "build test-rust"
    "build test-integration"
    "build test-transfer"
    "build test-compile"
    "build test-compile -- --second=app"
)
# What --quick runs side by side, after gates_first. A gate that CI does
# not run has to be here: nothing else would run it before a merge.
# test-surface: seconds, and a new folder under packages/ fails it.
gates_quick=(
    "build unit-test"
    "build ledger"
    "build test-kit"
    "build test-surface"
    "build test-compile -- --quick"
    "build test-compile -- --second=app --quick"
)
# One at a time again: these measure time. The benchmarks do nothing
# else, and the browser tests wait fixed times, of 100 ms and up, for a
# page to have done something.
gates_alone=(
    "build bench"
    "build test-client"
)

# This run's own folder for temporary files, empty at its start and
# removed when it ends, however it ends but by a kill -9. tsx, which every
# process of handlers is started with, keeps a file there for each source
# it has read, for a week, and lists all of them at each start of Node.
# Every test project has a path of its own, so each run left thousands:
# on 2026-12-28 a folder that all runs had shared held 285,166 of them, a
# start took 1.9 s instead of 0.15, and a `kissly check` 46 s instead
# of 8. A short name: a browser's socket is in it, whose whole path may
# have 107 bytes.
gates_tmp=$(mktemp -d "${TMPDIR:-/tmp}/gates.XXXXXX")
trap 'find "$gates_tmp" -delete' EXIT
export TMPDIR=$gates_tmp

tree_before=$(tree_of_worktree)
rm -f "$state/passed"
gates_index=$(mktemp)
index_of_worktree "$gates_index"

# No file over tidy's blob limit (src/tidy.zig, "tidy no large blobs":
# 256 KiB). Tidy reads committed history only, so a file that grows
# past the limit in the working tree passes the gates, is committed,
# and fails every run from then on, when history already holds it:
# sim_sidecar.zig on 2026-12-09, annotation_scanner.zig on 2026-12-10.
# Checked here, in either mode, on every file that differs from HEAD
# as the gates' index sees it (modified, staged or new). A file tidy
# exempts by name (`server.zig`) is read from tidy's own line, so that
# the exemptions are listed once: a line worded otherwise exempts nothing.
blob_size_max=262144
oversized=0
while IFS= read -r -d '' path; do
    size=$(GIT_INDEX_FILE=$gates_index git cat-file -s ":$path")
    if [ "$size" -gt $blob_size_max ] &&
        ! grep -qF "if (std.mem.eql(u8, path, \"$path\")) continue;" src/tidy.zig; then
        echo "$path: $size bytes, over tidy's limit of $blob_size_max (src/tidy.zig)"
        oversized=1
    fi
done < <(GIT_INDEX_FILE=$gates_index git diff --cached --name-only --diff-filter=d -z HEAD)
if [ $oversized -ne 0 ]; then
    echo "a file is over the blob limit: nothing recorded, a commit will be refused"
    exit 1
fi

# The build cache is bounded: Zig never removes anything from it, and
# every gates run after a change to the source adds to it. It reached
# 75 GB in six days and filled the disk (2026-12-11). Measured that day:
# a cold full run of the gates writes 1.5 GB (of which 0.4 GB is the
# project test's own cache, bounded by itself in src/project_tests.zig),
# and a rerun after a one-line change to the framework adds 1.0 GB. The
# bound is about five cold runs: emptied every five or so changed runs,
# never much past 8 GiB plus what one run adds. A cold run takes about
# 20 s longer than a warm one (285 s against 265 s), so emptying is cheap.
# The Zig global cache (~/.cache/zig) did not grow across those runs.
#
# Emptied only when nothing else can be using it. Zig does not survive
# its cache being removed under a running build: a build that is
# compiling hangs, spinning, and one whose output went but whose records
# stayed fails every later build (docs/plans/todo.md, 2026-12-11). So
# the gates never empty it while another gates run holds the lock below
# (each holds it shared for its whole run; the gates' children do not
# inherit it) or while any process of this tree's compiler, or one run
# from the cache (a build runner, a test binary), is alive. Then the
# trim is skipped and said so. Measuring costs little: du takes 0.3 s
# on 226 GB in 300,000 files on the same drive. The cache may be a
# symlink to another drive: its contents are removed, never the link.
build_cache_size_max_kib=$((8 * 1024 * 1024))
build_cache_trim() {
    local cache zig_exe pid exe others
    [ -d .zig-cache ] || return 0
    cache=$(readlink -f .zig-cache)
    zig_exe=$(readlink -f zig/zig)
    local size_kib
    size_kib=$(du -sk "$cache/" | cut -f1)
    [ "$size_kib" -gt $build_cache_size_max_kib ] || return 0
    if ! flock -xn 9; then
        echo "build cache: $((size_kib / 1024)) MiB, over the bound, kept: another gates run is using it"
        return 0
    fi
    others=0
    for pid in /proc/[0-9]*; do
        exe=$(readlink "$pid/exe" 2>/dev/null) || continue
        case "$exe" in
            "$zig_exe" | "$zig_exe "* | "$cache"/*) others=$((others + 1)) ;;
        esac
    done
    if [ $others -ne 0 ]; then
        echo "build cache: $((size_kib / 1024)) MiB, over the bound, kept: $others process(es) of this tree's zig are running"
        return 0
    fi
    find "$cache" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
    echo "build cache: $((size_kib / 1024)) MiB, over $((build_cache_size_max_kib / 1024)) MiB: emptied"
}
exec 9>"$state/build-cache.lock"
build_cache_trim
flock -s 9

# One queue for every clone on the machine. A full run compiles on
# every core and then starts servers, sidecars and browsers; seven
# clones running at once (2026-12-23, 28 cores) took 30 to 45 minutes
# each for a run that takes about 18 alone (measured that day: 1,100 s,
# of which test-project 680 s). So a full run first takes one of gates_slots_max slots
# (a file lock each, held for the run; the gates' children do not
# inherit it, so an orphaned child cannot keep a slot) and waits, saying
# so, while all are taken. 4: with two, 40% of the 28 cores and half of
# the 94 GB were idle (2026-12-27). A test's two minutes for its server to
# be compiled were not enough with three then; they are five now
# (`compile_poll_count_max`).
#
# A slot is also a share of the cores, half of them: the odd slots have the
# even cores and the even slots the odd ones, and the run keeps to them
# (taskset; what it starts inherits it, the compiler, servers and browsers
# too). So whatever its gates start, a run leaves half of the machine to
# others. Why not a share of its own for each: most of a run is one gate
# after another, and a share nobody else may use is idle meanwhile. `nproc`
# and Zig count the cores a process may use, so everything below that
# counts cores counts the share. What is started outside the gates is in
# no slot.
# GATES_SLOTS changes the number for one run: 1, on a machine where
# nothing else runs, gives it every core. The docs mode takes no slot: it
# runs for seconds.
gates_queue=${XDG_RUNTIME_DIR:-/tmp}/gates-queue
gates_slots_max=${GATES_SLOTS:-4}
gates_cores_keep() {
    local slot=$1 cores
    # One slot has every core.
    [ "$gates_slots_max" -gt 1 ] || return 0
    cores=$(seq -s, $(((slot - 1) % 2)) 2 $(($(nproc --all) - 1)))
    # A machine of one core: no share to keep to.
    [ -n "$cores" ] || return 0
    taskset -cp "$cores" $$ >/dev/null || {
        echo "gates.sh: the run could not be kept to its cores ($cores)"
        return 1
    }
}
gates_slot_take() {
    local slot waited=0
    mkdir -p "$gates_queue"
    while :; do
        for slot in $(seq 1 "$gates_slots_max"); do
            exec 8>"$gates_queue/slot-$slot.lock"
            if flock -xn 8; then
                gates_cores_keep "$slot" || exit 1
                [ $waited -eq 0 ] || echo "gates: slot $slot taken after $waited s"
                return 0
            fi
        done
        [ $waited -ne 0 ] || echo "gates: $gates_slots_max runs are going on this machine, waiting for a slot"
        sleep 5
        waited=$((waited + 5))
    done
}
[ $mode = docs ] || gates_slot_take

# The TypeScript example built as CI's clients job builds it
# (src/scripts/ci.zig, "integration"), and its committed framework/
# compared with what the build wrote. A change to packages/client or to
# the SDK changes the example's generated files; the gates did not
# build the example, so such a commit passed here and failed in CI with
# "ecommerce-ts: generated files are stale" (PRs #66 and #73). A gate
# of its own, not a `./zig/zig` command: it runs npm and the CLI.
#
# The example's node_modules is the developer's to install (npm ci
# fetches from the network, and the gates fetch nothing): missing, or
# not what its lockfile pins, the gate fails and says what to run. The
# build is CI's: the CLI as the tree builds it (it carries the SDK it
# writes into the example's framework/node), the repository's compiler,
# and a cache under .zig-cache/, as ci.zig gives them. It runs under the
# gates' index, so what the build changed is told against the tree as the
# gates took it; what it wrote is left in place, to be read and added.
example=examples/ecommerce-ts
example_gate() {
    local root installed changed
    root=$(pwd)
    installed=$example/node_modules/.package-lock.json
    if [ ! -f "$installed" ] || ! node -e '
        const [lock, installed] = process.argv.slice(1).map((path) => require(path));
        const wrong = Object.entries(lock.packages).filter(([name, entry]) =>
            name.startsWith("node_modules/") && !entry.optional &&
            installed.packages[name]?.version !== entry.version);
        for (const [name, entry] of wrong) {
            console.log(`${name}: the lockfile pins ${entry.version}, installed is ` +
                `${installed.packages[name]?.version ?? "none"}`);
        }
        process.exit(wrong.length === 0 ? 0 : 1);
    ' "$root/$example/package-lock.json" "$root/$installed"; then
        echo "$example: its node_modules is missing or is not what its package-lock.json pins."
        echo "Install it as CI does, then run the gates again:"
        echo ""
        echo "    cd $example && npm ci"
        return 1
    fi
    ./zig/zig build cli || return 1
    # The example's build script calls ../../kissly (ci.zig links it).
    [ -e kissly ] || ln -s zig-out/dist/kissly kissly || return 1
    mkdir -p .zig-cache/tmp/framework-cache
    (
        cd "$example" &&
            KISSLY_ZIG=$root/zig/zig KISSLY_CACHE=$root/.zig-cache/tmp/framework-cache \
                npm run build
    ) || return 1
    test -x "$example/framework/bin/server" || return 1
    # What the build wrote against the gates' index, both ways a file
    # can differ from it: changed or deleted, and new. Not `git status`:
    # it also lists what differs between the index and HEAD, and the
    # index holds the whole working tree, so it called every intended
    # change to these files stale. A git command that fails is a failed
    # gate, not "nothing changed".
    local rewritten added
    rewritten=$(git diff --name-only -- "$example/framework" \
        "$example/operations.json") || return 1
    added=$(git ls-files --others --exclude-standard -- "$example/framework" \
        "$example/operations.json") || return 1
    changed=$rewritten${rewritten:+${added:+$'\n'}}$added
    if [ -n "$changed" ]; then
        echo "$example: generated files are stale. The build rewrote them:"
        echo "$changed"
        git diff -- "$example/framework" "$example/operations.json"
        echo "CI fails on this. The files the build wrote are in the tree: read them, add"
        echo "them to the commit, and run the gates again."
        return 1
    fi
}

# How many gates run at once in the second group. test-project's processes
# take two thirds of the run's cores (build.zig,
# `project_processes_for_machine`), and nearly all of any other gate is
# one program compiling or testing on one core: with a third of the
# cores for the number of gates, they fit. At least one: with few cores
# they run in turn.
gates_at_once=$(($(nproc) / 3))
[ "$gates_at_once" -ge 1 ] || gates_at_once=1

failed=0
# The gates that are running: each one's process, and when it started.
declare -A gate_of=() started_at=()

gate_log() { echo "$state/logs/$(echo "$1" | tr ' /=-' '____').log"; }

# Start a gate. In a process group of its own (set -m), so that a run
# stopped by hand stops what its gates started: a process in the
# background of a script does not hear Ctrl-C.
gate_start() {
    local gate=$1 log
    log=$(gate_log "$gate")
    set -m
    if [ "$gate" = example ]; then
        GIT_INDEX_FILE=$gates_index example_gate >"$log" 2>&1 </dev/null 8>&- 9>&- &
    else
        # shellcheck disable=SC2086
        GIT_INDEX_FILE=$gates_index ./zig/zig $gate >"$log" 2>&1 </dev/null 8>&- 9>&- &
    fi
    set +m
    gate_of[$!]=$gate
    started_at[$!]=$(date +%s)
}

gates_stop() {
    local pid
    for pid in "${!gate_of[@]}"; do kill -TERM -- "-$pid" 2>/dev/null; done
    echo "gates: stopped: nothing recorded"
    exit 130
}
trap gates_stop INT TERM

# Wait for one of the running gates to end, and say how it did. One at a
# time, here, so that what two gates say is never mixed.
gate_finish() {
    local pid='' rc gate log kept
    wait -n -p pid "${!gate_of[@]}"
    rc=$?
    if [ -z "$pid" ]; then
        echo "gates.sh: a gate was started and cannot be waited for: nothing recorded"
        exit 1
    fi
    gate=${gate_of[$pid]}
    log=$(gate_log "$gate")
    echo "$gate: rc=$rc ($(($(date +%s) - started_at[$pid])) s)"
    unset "gate_of[$pid]" "started_at[$pid]"
    [ $rc -ne 0 ] || return 0
    failed=1
    # The example's refusals say what to do: shown here, not only kept.
    if [ "$gate" = example ]; then tail -n 30 "$log" | sed 's/^/  /'; fi
    kept="$state/failures/$(date +%Y%m%d-%H%M%S)-$(basename "$log")"
    {
        echo "# gate: $gate"
        echo "# rc: $rc"
        echo "# tree: $tree_before"
        echo "# head: $(git rev-parse HEAD)"
        echo "# date: $(date -Is)"
        cat "$log"
    } >"$kept"
    echo "  output kept: $kept"
    echo "  the machine then: load $(cut -d' ' -f1 /proc/loadavg) on $(nproc --all) cores, this run kept to $(nproc)"
}

# Run gates, at most $1 at once, in the order given. A failed gate
# refuses the commit whatever the rest do: no other starts after it, the
# ones running end and are said, and the run's slot goes to the next run.
gates_run() {
    local at_once=$1 gate
    shift
    for gate in "$@"; do
        while [ ${#gate_of[@]} -ge "$at_once" ]; do gate_finish; done
        [ $failed -eq 0 ] || [ $keep_going -eq 1 ] || break
        gate_start "$gate"
        gates_run_count=$((gates_run_count + 1))
    done
    while [ ${#gate_of[@]} -gt 0 ]; do gate_finish; done
}

gates_run_count=0
if [ $mode = docs ]; then
    gates_run 1 "${gates_docs[@]}"
elif [ $mode = quick ]; then
    gates_run 1 "${gates_first[@]}"
    gates_run "$gates_at_once" "${gates_quick[@]}"
else
    gates_run 1 "${gates_first[@]}"
    gates_run "$gates_at_once" "${gates_together[@]}"
    gates_run 1 "${gates_alone[@]}"
fi
if [ $failed -ne 0 ] && [ $keep_going -eq 0 ]; then
    echo "stopped at the first failing gate (--keep-going runs the rest)"
fi

tree_after=$(tree_of_worktree)
if [ "$tree_before" != "$tree_after" ]; then
    echo "the working tree changed while the gates ran: nothing recorded"
    exit 1
fi
if [ $failed -ne 0 ]; then
    echo "a gate failed: nothing recorded, a commit will be refused"
    exit 1
fi
# Pair assertion: each gate of the mode was run, and none is running.
gates_all=("${gates_first[@]}" "${gates_together[@]}" "${gates_alone[@]}")
case $mode in
    all) ;;
    quick) gates_all=("${gates_first[@]}" "${gates_quick[@]}") ;;
    docs) gates_all=("${gates_docs[@]}") ;;
esac
if [ $gates_run_count -ne ${#gates_all[@]} ] || [ ${#gate_of[@]} -ne 0 ]; then
    echo "gates.sh: $gates_run_count gates ran of ${#gates_all[@]}: nothing recorded"
    exit 1
fi
echo "$mode $tree_after" >"$state/passed"
echo "passed ($mode): tree $tree_after recorded"

# How long since the throughput was measured (src/scripts/compare.zig).
# Said, not refused: the comparison needs a quiet machine, which no gate
# can ask for. 50 commits are three to four days of this repository.
compare_age_max=50
compare_head=$(tail -n 1 docs/internal/throughput-log.md | cut -d'|' -f4 | tr -d ' ')
compare_when=
if ! [[ $compare_head =~ ^[0-9a-f]{12}$ ]]; then
    compare_when="never"
elif ! git merge-base --is-ancestor "$compare_head" HEAD 2>/dev/null; then
    compare_when="at $compare_head, which is not in this history"
else
    compare_age=$(git rev-list --count "$compare_head..HEAD")
    [ "$compare_age" -le $compare_age_max ] || compare_when="$compare_age commits ago"
fi
if [ -n "$compare_when" ]; then
    echo "throughput last measured: $compare_when; ./zig/zig build scripts -- compare"
fi
