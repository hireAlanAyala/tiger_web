#!/usr/bin/env bash
# Git pre-commit hook: refuse a commit whose files did not pass the
# gates (src/scripts/gates.sh), so that committing after a red gate is
# not a matter of remembering.
#
# The commit is accepted when every file it holds is, byte for byte,
# the file the gates last passed on. Files that differ from what was
# tested and are not in the commit must be listed, one path a line, in
# .git/tiger-gates/exempt: work of someone else's that the gates do not
# build, left out of the commit. Anything else differing means the
# gates tested a tree the commit is not.
#
# A tree that passed only the documentation gate (gates.sh --docs) is
# accepted for a commit that changes only Markdown files.
set -u
cd "$(git rev-parse --show-toplevel)"
# The git directory, asked of git: in a linked worktree `.git` is a file
# that names it.
git_dir=$(git rev-parse --git-dir)
state=$git_dir/tiger-gates

refuse() {
    echo "pre-commit: refused: $1" >&2
    echo "pre-commit: run bash src/scripts/gates.sh, then commit" >&2
    exit 1
}

[ -f "$state/passed" ] || refuse "no gate run has passed on the current files"
read -r mode tested <"$state/passed"
# The index git is committing (a temporary one for `git commit -- paths`).
committed=$(git write-tree)

exempt=()
[ -f "$state/exempt" ] && mapfile -t exempt <"$state/exempt"
while IFS= read -r path; do
    [ -z "$path" ] && continue
    in_commit=$(git ls-tree "$committed" -- "$path" | awk '{print $3}')
    in_head=$(git ls-tree HEAD -- "$path" 2>/dev/null | awk '{print $3}')
    if [ "$in_commit" != "$in_head" ]; then
        refuse "$path is committed as it was not tested"
    fi
    listed=0
    for skip in "${exempt[@]}"; do [ "$skip" = "$path" ] && listed=1; done
    [ $listed -eq 1 ] || refuse "$path was tested with changes the commit leaves out"
done < <(git diff --name-only "$committed" "$tested")

if [ "$mode" = docs ]; then
    while IFS= read -r path; do
        case "$path" in
            *.md) ;;
            *) refuse "only the documentation gate passed, and $path is not documentation" ;;
        esac
    done < <(git diff --name-only HEAD "$committed")
fi
exit 0
