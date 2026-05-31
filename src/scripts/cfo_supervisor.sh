#!/bin/sh

# cp-discipline: cp from tigerbeetle@5d934474eac1c0e7bb975b9a3f23dff1b5166c55:
# src/scripts/cfo_supervisor.sh. Phase 5d of docs/plans/release.md.
# Adaptations:
#   - Project name (paths + repo dir): tigerbeetle → tiger_web.
#   - GitHub URL: tigerbeetle/tigerbeetle → hireAlanAyala/tiger_web (URL context).
#   - Flaw fix: header comment "Scripts that runs" → "Script that runs"
#     (TB has a grammar typo; trivial).
#   - Tracked addition: `export ZIG_EXE="./zig/zig"` line — some TigerWeb
#     build steps invoke ZIG_EXE-relative paths (e.g. sim test binaries
#     spawning the build via shell). TB doesn't need this because their
#     subprocess shape always re-derives zig from PATH.

# Script that runs `./zig/zig build scripts -- cfo` in a loop.
# This is intentionally written in POSIX sh, as this is a bootstrap script that needs
# to be manually `scp`ed to the target machine.

set -eu

# When the supervisor is killed or interrupted, kill all processes in the process group.
# (In particular, this will kill all descendent processes that have not changed groups.)
#
# We must unset the trap before killing, otherwise the signal will recurse and we segfault.
trap 'trap - INT TERM EXIT; kill 0' INT TERM EXIT

git --version

while true
do
    # Drop the cache every ~24 hours.
    if [ $((RANDOM % 24 )) -eq 0 ]
    then rm -rf ./tiger_web
    fi

    (
        if ! [ -d ./tiger_web ]
        then git clone https://github.com/hireAlanAyala/tiger_web tiger_web
        fi

        cd tiger_web
        git fetch
        git switch --discard-changes --detach origin/main
        ./zig/download.sh
        export ZIG_EXE="./zig/zig"
        # Run via `&`/`wait` rather than running directly, to ensure that it runs in the background,
        # but still allows signal processing, so that `kill`ing the supervisor doesn't just stall.
        # Thermal cap (this machine): default concurrency = getCpuCount() = 28 pinned every
        # core at Tjmax (100C) and throttled. 20 leaves headroom so the package settles ~85C.
        # Tune after reboot via `sensors`; raise/lower the number to taste.
        ./zig/zig build scripts -- cfo --concurrency=20 &
        wait "$!"
    ) || sleep 10 # Be resilient to cfo bugs and network errors, but avoid busy-loop retries.
done
