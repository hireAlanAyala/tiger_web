#!/usr/bin/env bash
# The checks of rule H, the shared-memory hand-off of the request region
# (src/framework/shm_layout.zig), that are not Zig tests (the Zig sides
# on threads under ThreadSanitizer are one: src/handoff_tsan_test.zig,
# in unit-test). CI's handoff job runs them, and test-arm64 runs
# `ruleh native disasm` on aarch64.
#
# Usage: bash src/scripts/handoff_checks.sh <check>...
#   models   the two state-space models (docs/internal/models/handoff),
#            every interleaving of one slot: their output must be the
#            committed .txt, byte for byte (they are deterministic), the
#            rule's rows must count nothing unsafe, and each control's
#            rows must count something
#   ruleh    ruleh.c, the rule as C11 threads: natively and under
#            ThreadSanitizer, 0 bad and 0 run twice and no race; its two
#            controls (a reclaim at the cancellation, `done` stored
#            relaxed) must each be reported as a race by ThreadSanitizer
#   native   the native poll's own hand-off (packages/ts/native/
#            shm_handoff.h) on threads, natively and under
#            ThreadSanitizer: no race, 0 bad, no request id run twice;
#            its two controls (a reclaim at the cancellation must be
#            stopped by the finish's check; `done` loaded relaxed by the
#            server must be reported as a race); then its map of the
#            region, where a store into a request area must fault and
#            mprotect must not lift it (Linux, macOS)
#   litmus   the three litmus tests under herd7's RC11 model: each
#            outcome forbidden and no data race; each control fails in
#            the one way it can (control_take_once: its outcome is
#            reachable; control_done_relaxed: RC11 flags its race, the
#            outcome being unreachable anyway). herd7 is $HERD7 or on the
#            PATH, its library $HERD7_LIBDIR
#   disasm   aarch64: every sequentially consistent load of the words is
#            `ldar` and every store `stlr`, counted exactly per function,
#            in the Zig process side, the Zig server side and the C poll
#            (cross-compiled with zig, read with $OBJDUMP, objdump by
#            default): a load dropped, added or weakened changes a count
#
# CC is the C compiler (cc by default); TSAN needs one with
# -fsanitize=thread (gcc or clang). On aarch64 Linux with 33 bits or
# more of mmap randomness ThreadSanitizer cannot start: CI lowers
# vm.mmap_rnd_bits to 28 before this runs.
set -eu
cd "$(git rev-parse --show-toplevel)"

models=docs/internal/models/handoff
native=packages/ts/native
cc=${CC:-cc}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() {
    echo "handoff_checks: $*" >&2
    exit 1
}

# The rows of `$1` that match `$2` count 0 of each counter named in `$3`
# (a regular expression of names): the rule's rows, which must be safe.
counters_zero() {
    awk -v rows="$2" -v names="^($3)=" '
        $0 ~ rows {
            matched++
            line = $0
            sub(/\(.*\)/, "", line)
            n = split(line, field, " ")
            for (i = 1; i <= n; i++) {
                if (field[i] !~ names) continue
                split(field[i], pair, "=")
                if (pair[2] != 0) { print "  unsafe: " $0; bad = 1 }
            }
        }
        END { if (matched == 0) { print "  no rows match " rows; exit 1 } exit bad }
    ' "$1"
}

# The rows of `$1` that match `$2`, together, count more than 0 of the
# counters named in `$3`: a control, which must be seen to fail.
counters_some() {
    awk -v rows="$2" -v names="^($3)=" '
        $0 ~ rows {
            matched++
            line = $0
            sub(/\(.*\)/, "", line)
            n = split(line, field, " ")
            for (i = 1; i <= n; i++) {
                if (field[i] !~ names) continue
                split(field[i], pair, "=")
                total += pair[2]
            }
        }
        END { if (matched == 0 || total == 0) exit 1 }
    ' "$1"
}

check_models() {
    for model in rule_t_model handoff_model; do
        echo "--- $model.py"
        (cd "$models" && python3 "$model.py") > "$work/$model.txt"
        diff -u "$models/$model.txt" "$work/$model.txt" ||
            fail "$model.py's output is not the committed $model.txt"
    done
    local unsafe="twice|wrong_process|torn|late_store|refused|spoiled|dead|deadlock"
    # Rule H as written (scheme H) and with the mapping process the
    # supervisor's child (child=direct): nothing unsafe, and the server
    # can always finish.
    counters_zero "$work/handoff_model.txt" '[[:space:]](H|child=direct)[[:space:]]' "$unsafe" ||
        fail "handoff_model.py: rule H's rows count something unsafe"
    for control in H-novalidate H-revoke H-wrap child=wrapper; do
        counters_some "$work/handoff_model.txt" "[[:space:]]$control[[:space:]]" "$unsafe" ||
            fail "handoff_model.py: the control $control counts nothing unsafe: the model cannot fail"
    done
    # Rule T at its best (rev4) runs nothing twice and stores nothing
    # late; its third draft (rev3) is its control. (Where nothing reaps,
    # rule T leaves the server waiting: dead is counted, and allowed.)
    local rule_t="twice|late_store|guard_fired|odd_seen_by_empty"
    counters_zero "$work/rule_t_model.txt" '[[:space:]]rev4[[:space:]]' "$rule_t" ||
        fail "rule_t_model.py: rev4's rows count something unsafe"
    counters_some "$work/rule_t_model.txt" '[[:space:]]rev3[[:space:]]' "$rule_t|dead" ||
        fail "rule_t_model.py: the control rev3 counts nothing: the model cannot fail"
    echo "models: the rule's rows safe, every control fails"
}

# The summary line of a ruleh-like run: `bad=0` and `twice=0`.
summary_clean() {
    grep -q ' twice=0 ' "$1" && grep -q ' bad=0$' "$1"
}

races() {
    grep -c 'WARNING: ThreadSanitizer: data race' "$1" || true
}

check_ruleh() {
    "$cc" -O2 -pthread -o "$work/ruleh" "$models/ruleh.c"
    "$cc" -O1 -g -fsanitize=thread -pthread -o "$work/ruleh_tsan" "$models/ruleh.c"
    "$cc" -O1 -g -fsanitize=thread -pthread -o "$work/ruleh_relaxed_tsan" \
        "$models/ruleh_relaxed_done.c"
    for mode in H worker; do
        echo "--- ruleh $mode, native, 200,000 rounds"
        "$work/ruleh" "$mode" 200000 | tee "$work/native_$mode"
        summary_clean "$work/native_$mode" || fail "ruleh $mode: a bad answer or a CALL run twice"
        echo "--- ruleh $mode, ThreadSanitizer, 20,000 rounds"
        "$work/ruleh_tsan" "$mode" 20000 > "$work/tsan_$mode" 2> "$work/tsan_$mode.err" ||
            fail "ruleh $mode under ThreadSanitizer: $(races "$work/tsan_$mode.err") races"
        cat "$work/tsan_$mode"
        summary_clean "$work/tsan_$mode" || fail "ruleh $mode under ThreadSanitizer: bad"
    done
    # The controls break the rule, and must be seen to: ThreadSanitizer
    # reports the race each one makes. An abort or a time limit is not
    # that, and does not count.
    echo "--- ruleh revoke (control), native: informative"
    timeout 60 "$work/ruleh" revoke 200000 || true
    echo "--- ruleh revoke (control), ThreadSanitizer: a race must be reported"
    timeout 120 "$work/ruleh_tsan" revoke 20000 > /dev/null 2> "$work/tsan_revoke.err" || true
    echo "races: $(races "$work/tsan_revoke.err")"
    [ "$(races "$work/tsan_revoke.err")" -gt 0 ] ||
        fail "the revoke control showed no race under ThreadSanitizer: the check cannot fail"
    echo "--- ruleh_relaxed_done (control), ThreadSanitizer: a race must be reported"
    timeout 120 "$work/ruleh_relaxed_tsan" H 20000 > /dev/null 2> "$work/tsan_relaxed.err" || true
    echo "races: $(races "$work/tsan_relaxed.err")"
    [ "$(races "$work/tsan_relaxed.err")" -gt 0 ] ||
        fail "the relaxed-done control showed no race under ThreadSanitizer: the check cannot fail"
}

check_native() {
    local harness=$native/test/handoff_tsan.c
    "$cc" -O2 -Wall -Wextra -Werror -pthread -I "$native" -o "$work/handoff" "$harness"
    "$cc" -O1 -g -fsanitize=thread -pthread -I "$native" -o "$work/handoff_tsan" "$harness"
    "$cc" -O2 -pthread -DCONTROL_REVOKE -I "$native" -o "$work/handoff_revoke" "$harness"
    "$cc" -O1 -g -fsanitize=thread -pthread -DCONTROL_RELAXED_DONE -I "$native" \
        -o "$work/handoff_relaxed" "$harness"
    echo "--- shm_handoff.h on threads, native, 200,000 rounds"
    "$work/handoff" 200000 || fail "the native poll's hand-off: a bad answer or a CALL run twice"
    echo "--- shm_handoff.h on threads, ThreadSanitizer, 20,000 rounds"
    "$work/handoff_tsan" 20000 2> "$work/handoff_tsan.err" ||
        fail "the native poll's hand-off under ThreadSanitizer: $(races "$work/handoff_tsan.err") races"
    # The controls: each must fail, and in the one way it can.
    echo "--- a reclaim at the cancellation (control): the finish's check must stop it"
    timeout 120 "$work/handoff_revoke" 200000 > /dev/null 2> "$work/handoff_revoke.err" || true
    grep -q 'FATAL: shm: a slot taken from this process before it finished' \
        "$work/handoff_revoke.err" ||
        fail "the revoke control was not stopped by handoff_finish's check: the check cannot fail"
    echo "--- done loaded relaxed by the server (control): a race must be reported"
    timeout 120 "$work/handoff_relaxed" 20000 > /dev/null 2> "$work/handoff_relaxed.err" || true
    echo "races: $(races "$work/handoff_relaxed.err")"
    [ "$(races "$work/handoff_relaxed.err")" -gt 0 ] ||
        fail "the relaxed-done control showed no race under ThreadSanitizer: the check cannot fail"
    echo "--- the region's map: request areas read-only"
    "$cc" -O1 -g -Wall -Wextra -Werror -I "$native" -o "$work/readonly" \
        "$native/test/handoff_readonly.c"
    "$work/readonly"
}

check_litmus() {
    local herd=${HERD7:-herd7}
    local libdir=()
    if [ -n "${HERD7_LIBDIR:-}" ]; then libdir=(-set-libdir "$HERD7_LIBDIR"); fi
    command -v "$herd" > /dev/null || fail "herd7 not found (HERD7=$herd)"
    for test in handoff_take handoff_area handoff_turn; do
        echo "--- $test.litmus"
        "$herd" "${libdir[@]}" -model rc11.cat "$models/$test.litmus" > "$work/$test.herd"
        cat "$work/$test.herd"
        grep -q "^Observation $test Never " "$work/$test.herd" ||
            fail "$test: a forbidden outcome is reachable under RC11"
        if grep -q '^Flag' "$work/$test.herd"; then fail "$test: RC11 flags a data race"; fi
    done
    # Each control fails the check in the one way it can.
    echo "--- control_take_once.litmus (control): its outcome must be reachable"
    "$herd" "${libdir[@]}" -model rc11.cat "$models/control_take_once.litmus" > "$work/take.herd"
    cat "$work/take.herd"
    grep -q '^Observation control_take_once Sometimes ' "$work/take.herd" ||
        fail "the control control_take_once's outcome is unreachable: the outcome check cannot fail"
    echo "--- control_done_relaxed.litmus (control): its race must be flagged"
    "$herd" "${libdir[@]}" -model rc11.cat "$models/control_done_relaxed.litmus" > "$work/relaxed.herd"
    cat "$work/relaxed.herd"
    grep -q '^Observation control_done_relaxed Never ' "$work/relaxed.herd" ||
        fail "control_done_relaxed: its outcome is reachable, so it does not test the race check alone"
    grep -q '^Flag' "$work/relaxed.herd" ||
        fail "the control control_done_relaxed's race is not flagged: the race check cannot fail"
}

# The body of the function `$2` in the disassembly `$1`: its name
# exactly, or (`$3` set) the first function whose name matches the
# regular expression `$2`, for a symbol the compiler numbers.
disasm_body() {
    if [ -n "${3:-}" ]; then
        awk -v pattern="^[0-9a-f]+ <$2>:$" '!found && $0 ~ pattern { found = 1; next } /^$/ { if (found) exit } found' "$1"
    else
        awk -v name="<$2>:" '$2 == name { found = 1; next } /^$/ { if (found) exit } found' "$1"
    fi
}

# In the disassembly `$1`, the function `$2` (and, `$5` set, the
# function `$5` too, where the compiler made `$2` a jump to it; `$6`
# set, `$2` is a pattern) has exactly `$3` ldar and `$4` stlr, and no
# `ldapr` (acquire alone, not sequentially consistent) or `dmb`.
disasm_count() {
    local body
    body=$(disasm_body "$1" "$2" "${6:-}")
    [ -n "$body" ] || fail "disasm: no function $2"
    if [ -n "${5:-}" ]; then body="$body
$(disasm_body "$1" "$5")"; fi
    local ldar stlr
    ldar=$(printf '%s\n' "$body" | grep -cE '[[:space:]]ldar[[:space:]]' || true)
    stlr=$(printf '%s\n' "$body" | grep -cE '[[:space:]]stlr[[:space:]]' || true)
    echo "  $2${5:+ (and $5)}: ldar=$ldar stlr=$stlr"
    [ "$ldar" -eq "$3" ] || fail "disasm: $2 has $ldar ldar, $3 expected"
    [ "$stlr" -eq "$4" ] || fail "disasm: $2 has $stlr stlr, $4 expected"
    if printf '%s\n' "$body" | grep -qE '[[:space:]](ldapr|dmb)[[:space:]]'; then
        fail "disasm: $2 has ldapr or dmb: not the sequentially consistent lowering"
    fi
}

check_disasm() {
    local objdump=${OBJDUMP:-objdump}
    echo "--- Zig, aarch64"
    ./zig/zig build-obj -target aarch64-linux-gnu -O ReleaseSafe --dep stdx \
        -Mroot=src/handoff_disasm.zig -Mstdx=src/framework/stdx/stdx.zig \
        -femit-bin="$work/zig.o"
    "$objdump" -d --no-show-raw-insn "$work/zig.o" > "$work/zig.dis"
    disasm_count "$work/zig.dis" probe_load 1 0
    disasm_count "$work/zig.dis" probe_store 0 1
    # call_take: assignment, owner, assignment, cancel. Its refusals
    # finish out of line (`finished`): assignment, owner, done, then
    # done's store; as call_finish_nothing and call_answer do.
    disasm_count "$work/zig.dis" process_take 4 0
    disasm_count "$work/zig.dis" 'framework\.shm_process\.finished.*' 3 1 "" pattern
    disasm_count "$work/zig.dis" process_finish 3 1
    disasm_count "$work/zig.dis" process_answer 3 1
    # publish: owner, then assignment, and no load (the server trusts
    # its own record of a free slot).
    disasm_count "$work/zig.dis" server_publish 0 2
    # check_response: done (the reclaim's store is a function of its
    # own); release: cancel (a slot whose process ended is reclaimed,
    # by a jump to reclaim).
    disasm_count "$work/zig.dis" server_check 1 0
    disasm_count "$work/zig.dis" 'framework\.shm_bus\..*\.reclaim' 0 1 "" pattern
    disasm_count "$work/zig.dis" server_release 0 1
    echo "--- C, aarch64"
    for optimize in -O2 -O3; do
        ./zig/zig cc -target aarch64-linux-gnu "$optimize" -c -I "$native" \
            -o "$work/c.o" "$native/test/handoff_disasm.c"
        "$objdump" -d --no-show-raw-insn "$work/c.o" > "$work/c.dis"
        disasm_count "$work/c.dis" probe_load 1 0
        disasm_count "$work/c.dis" probe_store 0 1
        # handoff_take: assignment, owner, assignment, cancel; its
        # refusals call handoff_finish: assignment, owner, done, then
        # done's store.
        disasm_count "$work/c.dis" c_take 4 0 handoff_take
        disasm_count "$work/c.dis" c_finish 3 1 handoff_finish
    done
}

[ $# -gt 0 ] || fail "which checks? models ruleh native litmus disasm"
for check in "$@"; do
    case "$check" in
        models) check_models ;;
        ruleh) check_ruleh ;;
        native) check_native ;;
        litmus) check_litmus ;;
        disasm) check_disasm ;;
        *) fail "unknown check $check" ;;
    esac
done
echo "handoff_checks: $* passed"
