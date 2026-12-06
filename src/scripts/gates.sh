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

tree_of_worktree() {
    local index
    index=$(mktemp)
    cp .git/index "$index"
    GIT_INDEX_FILE=$index git add -A >/dev/null 2>&1
    GIT_INDEX_FILE=$index git write-tree
    rm -f "$index"
}

if [ $mode = docs ]; then
    gates=("build tidy")
else
    gates=(
        "build unit-test"
        "build test"
        "build test-sidecar"
        "build fuzz -- smoke"
        "build tidy"
        "build test-adapter"
        "build test-integration"
        "build check -Dproject=examples/ecommerce-ts/tigerweb/project.generated.zig"
        "build test-project"
        "fmt --check ."
    )
fi

tree_before=$(tree_of_worktree)
rm -f "$state/passed"
failed=0
for gate in "${gates[@]}"; do
    name=$(echo "$gate" | tr ' /=-' '____')
    log="$state/logs/$name.log"
    start=$(date +%s)
    # shellcheck disable=SC2086
    ./zig/zig $gate >"$log" 2>&1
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
