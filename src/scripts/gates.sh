#!/usr/bin/env bash
# Run the gates a commit must pass, on the working tree as it is, and
# record that tree when every gate passed. The pre-commit hook
# (src/scripts/pre-commit.sh) refuses a commit whose files are not the
# ones recorded, so a red gate stops the commit mechanically.
#
# Usage: bash src/scripts/gates.sh          every gate
#        bash src/scripts/gates.sh --docs   tidy only; accepted for a commit
#                                      that changes only documentation
#
# First, in either mode: no file that differs from HEAD is over tidy's
# blob limit (256 KiB; tidy itself sees only committed history).
# The gates, in order (each a `./zig/zig` command):
#   build ci -- smoke     CI's smoke job: fmt --check, check (the shop),
#                         check (the TypeScript example's project), tidy,
#                         scripts --help
#   build ci -- scan      CI's canonical scan (--registry-check) and the
#                         freshness of examples/ecommerce-zig/generated/
#   build unit-test, build bench, build test, build test-sidecar,
#   build fuzz -- smoke, build test-adapter: the rest of CI's test job
#   build test-integration
#   build test-project    the end of CI's clients job
# What CI runs and the gates do not: the clients job's example script
# (src/scripts/ci.zig: npm install, the example's build and the
# freshness of its tigerweb/, the native addon for every platform, a
# new project scaffolded with npm install), the fuzz job's seeded run,
# shellcheck of zig/download.sh, and a shallow clone (tidy needs the
# whole history; a developer's clone always has it).
#
# Every git command in a gate sees the working tree as if it were all
# staged (GIT_INDEX_FILE, below): the tree the gates record. So the
# freshness check compares the scan's output with the files as they
# were, committed or not, and tidy sees files not yet added.
#
# A failing gate's output is kept in .git/tiger-gates/failures/, with
# the date, the gate and the tree it ran on: a fuzz seed in it can be
# run again (zig build fuzz -- <fuzzer> <seed>).
#
# Install the hook once (git runs it; the file in .git/hooks is not tracked):
#   printf '#!/bin/sh\nexec bash src/scripts/pre-commit.sh\n' > .git/hooks/pre-commit
#   chmod +x .git/hooks/pre-commit
set -u
cd "$(git rev-parse --show-toplevel)"
state=.git/tiger-gates
mkdir -p "$state/failures" "$state/logs"

mode=all
[ "${1:-}" = "--docs" ] && mode=docs

# The index of the working tree as it is: .git/index with everything
# added. Written to the file named by $1.
index_of_worktree() {
    cp .git/index "$1"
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
        "build unit-test"
        "build bench"
        "build test"
        "build test-sidecar"
        "build fuzz -- smoke"
        "build test-adapter"
        "build test-integration"
        "build test-project"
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

failed=0
for gate in "${gates[@]}"; do
    name=$(echo "$gate" | tr ' /=-' '____')
    log="$state/logs/$name.log"
    start=$(date +%s)
    # shellcheck disable=SC2086
    GIT_INDEX_FILE=$gates_index ./zig/zig $gate >"$log" 2>&1
    rc=$?
    echo "$gate: rc=$rc ($(($(date +%s) - start)) s)"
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
