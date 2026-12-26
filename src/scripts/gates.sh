#!/usr/bin/env bash
# Run the gates a commit must pass, on the working tree as it is, and
# record that tree when every gate passed. The pre-commit hook
# (src/scripts/pre-commit.sh) refuses a commit whose files are not the
# ones recorded, so a red gate stops the commit mechanically.
#
# Usage: bash src/scripts/gates.sh          every gate, stopping at the
#                                      first that fails
#        bash src/scripts/gates.sh --keep-going   every gate, whatever fails
#        bash src/scripts/gates.sh --docs   tidy only; accepted for a commit
#                                      that changes only documentation
#
# Several clones of this repository on one machine run their gates
# through one queue (gates_slot_take, below).
#
# First, in either mode: no file that differs from HEAD is over tidy's
# blob limit (256 KiB; tidy itself sees only committed history). Then,
# when the build cache is over its bound (8 GiB) and nothing else is
# using it, it is emptied (build_cache_trim, below).
# The gates, in order (each a `./zig/zig` command):
#   build ci -- smoke     CI's smoke job: fmt --check, check (the shop),
#                         check (the TypeScript example's project), tidy,
#                         scripts --help
#   build ci -- scan      CI's canonical scan (--registry-check) and the
#                         freshness of examples/ecommerce-zig/generated/,
#                         of the reference pages, of packages/vectors/ and
#                         of the Rust SDK's generated constants
#   build unit-test, build bench, build test, build test-sidecar,
#   build fuzz -- smoke, build test-adapter: the rest of CI's test job
#   build test-rust       CI's rust job: the Rust SDK on its pinned
#                         toolchain, refusing any other (rustfmt, clippy,
#                         its tests; src/scripts/test_rust.sh). Fails,
#                         never skips, where that toolchain is missing
#   build ledger          after bench, and not in CI: the large writes of
#                         a fixed size in the production server, against
#                         src/write_ledger.txt (src/write_ledger.zig)
#   build test-integration
#   example               CI's clients job's example script
#                         (src/scripts/ci.zig): the CLI built, the
#                         TypeScript example's production build
#                         (`npm run build`), and the freshness of its
#                         committed tigerweb/ (example_gate, below)
#   build test-project    CI's clients job
#   build test-client     the end of CI's clients job: the browser
#                         engine's model and its tests in a headless
#                         Chromium (fails where no browser is found)
# What CI runs and the gates do not: the rest of the clients job's
# example script (its npm ci, the native addon for every platform, a
# new project scaffolded with npm ci), the test job's npm ci at the
# root (the gates use the root's node_modules as installed; the
# adapter tests refuse to fetch a tsx), the fuzz job's seeded run,
# shellcheck of zig/download.sh, and a shallow clone (tidy needs the
# whole history; a developer's clone always has it).
#
# Every git command in a gate sees the working tree as if it were all
# staged (GIT_INDEX_FILE, below): the tree the gates record. So the
# freshness check compares the scan's output with the files as they
# were, committed or not, and tidy sees files not yet added.
#
# A failing gate's output is kept in .git/tiger-gates/failures/ (in a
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
state=$git_dir/tiger-gates
mkdir -p "$state/failures" "$state/logs"

mode=all
keep_going=0
for argument in "$@"; do
    case "$argument" in
        --docs) mode=docs ;;
        --keep-going) keep_going=1 ;;
        *)
            echo "gates.sh: unknown argument $argument (--docs, --keep-going)"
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

if [ $mode = docs ]; then
    gates=("build tidy")
else
    gates=(
        "build ci -- smoke"
        "build ci -- scan"
        "example"
        "build unit-test"
        "build bench"
        "build ledger"
        "build test"
        "build test-sidecar"
        "build fuzz -- smoke"
        "build test-adapter"
        "build test-rust"
        "build test-integration"
        "build test-project"
        "build test-client"
    )
fi

tree_before=$(tree_of_worktree)
rm -f "$state/passed"
gates_index=$(mktemp)
trap 'rm -f "$gates_index"' EXIT
index_of_worktree "$gates_index"

# No file over tidy's blob limit (src/tidy.zig, "tidy no large blobs":
# 256 KiB). Tidy reads committed history only, so a file that grows
# past the limit in the working tree passes the gates, is committed,
# and fails every run from then on, when history already holds it:
# sim_sidecar.zig on 2026-12-09, annotation_scanner.zig on 2026-12-10.
# Checked here, in either mode, on every file that differs from HEAD
# as the gates' index sees it (modified, staged or new).
blob_size_max=262144
oversized=0
while IFS= read -r -d '' path; do
    size=$(GIT_INDEX_FILE=$gates_index git cat-file -s ":$path")
    if [ "$size" -gt $blob_size_max ]; then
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
# so, while all are taken. 3: each run still gets a third of the
# machine while it compiles, and most of a run is tests on few cores.
# TIGER_GATES_SLOTS changes it for one run. The docs mode takes no slot:
# it runs for seconds.
gates_queue=${XDG_RUNTIME_DIR:-/tmp}/tiger-gates-queue
gates_slots_max=${TIGER_GATES_SLOTS:-3}
gates_slot_take() {
    local slot waited=0
    mkdir -p "$gates_queue"
    while :; do
        for slot in $(seq 1 "$gates_slots_max"); do
            exec 8>"$gates_queue/slot-$slot.lock"
            if flock -xn 8; then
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
# (src/scripts/ci.zig, "integration"), and its committed tigerweb/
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
# writes into the example's node_modules), the repository's compiler,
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
            name !== "" && !entry.optional &&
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
    # The example's build script calls ../../tiger-web (ci.zig links it).
    [ -e tiger-web ] || ln -s zig-out/dist/tiger-web tiger-web || return 1
    mkdir -p .zig-cache/tmp/tigerweb-cache
    (
        cd "$example" &&
            TIGERWEB_ZIG=$root/zig/zig TIGERWEB_CACHE=$root/.zig-cache/tmp/tigerweb-cache \
                npm run build
    ) || return 1
    test -x "$example/tigerweb/bin/tiger-web" || return 1
    # What the build wrote against the gates' index, both ways a file
    # can differ from it: changed or deleted, and new. Not `git status`:
    # it also lists what differs between the index and HEAD, and the
    # index holds the whole working tree, so it called every intended
    # change to these files stale. A git command that fails is a failed
    # gate, not "nothing changed".
    local rewritten added
    rewritten=$(git diff --name-only -- "$example/tigerweb") || return 1
    added=$(git ls-files --others --exclude-standard -- "$example/tigerweb") || return 1
    changed=$rewritten${rewritten:+${added:+$'\n'}}$added
    if [ -n "$changed" ]; then
        echo "$example: generated files are stale. The build rewrote them:"
        echo "$changed"
        git diff -- "$example/tigerweb"
        echo "CI fails on this. The files the build wrote are in the tree: read them, add"
        echo "them to the commit, and run the gates again."
        return 1
    fi
}

failed=0
for gate in "${gates[@]}"; do
    name=$(echo "$gate" | tr ' /=-' '____')
    log="$state/logs/$name.log"
    start=$(date +%s)
    if [ "$gate" = example ]; then
        GIT_INDEX_FILE=$gates_index example_gate >"$log" 2>&1 8>&- 9>&-
    else
        # shellcheck disable=SC2086
        GIT_INDEX_FILE=$gates_index ./zig/zig $gate >"$log" 2>&1 8>&- 9>&-
    fi
    rc=$?
    echo "$gate: rc=$rc ($(($(date +%s) - start)) s)"
    # The example's refusals say what to do: shown here, not only kept.
    if [ $rc -ne 0 ] && [ "$gate" = example ]; then tail -n 30 "$log" | sed 's/^/  /'; fi
    if [ $rc -ne 0 ]; then
        failed=1
        kept="$state/failures/$(date +%Y%m%d-%H%M%S)-$name.log"
        {
            echo "# gate: $gate"
            echo "# rc: $rc"
            echo "# tree: $tree_before"
            echo "# head: $(git rev-parse HEAD)"
            echo "# date: $(date -Is)"
            cat "$log"
        } >"$kept"
        echo "  output kept: $kept"
        # A failed gate refuses the commit whatever the rest do: the
        # run ends here, and its slot goes to the next run.
        if [ $keep_going -eq 0 ]; then
            echo "stopped at the first failing gate (--keep-going runs the rest)"
            break
        fi
    fi
done

tree_after=$(tree_of_worktree)
if [ "$tree_before" != "$tree_after" ]; then
    echo "the working tree changed while the gates ran: nothing recorded"
    exit 1
fi
if [ $failed -ne 0 ]; then
    echo "a gate failed: nothing recorded, a commit will be refused"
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
