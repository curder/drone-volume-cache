#!/bin/bash
# shellcheck disable=SC2030,SC2031  # PATH changes inside ( ... ) are intentional
# Local regression tests for cacher.sh.
#
# Runs against the real rsync of this machine. On macOS the bundled rsync is
# openrsync and does not support -A (ACLs), so tests pass RSYNC_OPTS=-aH.
# Usage: bash tests/test_cacher.sh
set -u

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CACHER="$HERE/../cacher.sh"
REAL_RSYNC=$(command -v rsync)
BASE=$(mktemp -d)
trap 'rm -rf "$BASE"' EXIT

PASS=0
FAIL=0
ok()   { printf 'ok   - %s\n' "$1"; PASS=$((PASS + 1)); }
bad()  { printf 'FAIL - %s\n' "$1"; FAIL=$((FAIL + 1)); }
check() { # check <description> <command...>
    local description="$1"; shift
    if "$@" >/dev/null 2>&1; then ok "$description"; else bad "$description"; fi
}

# Create an isolated project + cache root for one case.
new_case() {
    PROJ="$BASE/$1/proj"
    CACHE="$BASE/$1/cache"
    mkdir -p "$PROJ" "$CACHE"
}

# Run cacher.sh with the given rebuild/restore flags and mount config.
# DRONE_JOB_NUMBER/DRONE_BRANCH are pass-through when set (use - instead of :-
# so an explicitly empty job number reaches the script).
run_cacher() {
    local rebuild="$1" restore="$2" mount="$3"
    ( cd "$PROJ" &&
      env \
        DRONE_REPO_OWNER=foo \
        DRONE_REPO_NAME=bar \
        DRONE_JOB_NUMBER="${DRONE_JOB_NUMBER-1}" \
        DRONE_BRANCH="${DRONE_BRANCH:-}" \
        DRONE_BUILD_NUMBER="${DRONE_BUILD_NUMBER:-1}" \
        DRONE_COMMIT_MESSAGE="${DRONE_COMMIT_MESSAGE:-}" \
        CACHE_ROOT="$CACHE" \
        RSYNC_OPTS="${RSYNC_OPTS:--aH}" \
        CACHE_LOCK_TIMEOUT="${CACHE_LOCK_TIMEOUT:-5}" \
        CACHE_LOCK_STALE_SECONDS="${CACHE_LOCK_STALE_SECONDS:-1800}" \
        CACHE_RESIDUE_MAX_AGE="${CACHE_RESIDUE_MAX_AGE:-86400}" \
        PLUGIN_MOUNT="$mount" \
        PLUGIN_REBUILD="$rebuild" \
        PLUGIN_RESTORE="$restore" \
        PLUGIN_TTL="${PLUGIN_TTL:-}" \
        PLUGIN_CACHE_KEY="${PLUGIN_CACHE_KEY:-}" \
        PLUGIN_CACHE_KEY_DISABLE_SANITIZE="${PLUGIN_CACHE_KEY_DISABLE_SANITIZE:-}" \
        bash "$CACHER" )
}

# Same as run_cacher but execs cacher.sh, so the PID of a background
# `( cd "$PROJ" && start_cacher ... ) &` is the cacher.sh process itself and can
# be SIGKILLed to simulate an aborted build.
start_cacher() {
    local rebuild="$1" restore="$2" mount="$3"
    exec env \
        DRONE_REPO_OWNER=foo \
        DRONE_REPO_NAME=bar \
        DRONE_JOB_NUMBER="${DRONE_JOB_NUMBER-1}" \
        DRONE_BRANCH="${DRONE_BRANCH:-}" \
        DRONE_BUILD_NUMBER="${DRONE_BUILD_NUMBER:-1}" \
        DRONE_COMMIT_MESSAGE="${DRONE_COMMIT_MESSAGE:-}" \
        CACHE_ROOT="$CACHE" \
        RSYNC_OPTS="${RSYNC_OPTS:--aH}" \
        CACHE_LOCK_TIMEOUT="${CACHE_LOCK_TIMEOUT:-5}" \
        CACHE_LOCK_STALE_SECONDS="${CACHE_LOCK_STALE_SECONDS:-1800}" \
        CACHE_RESIDUE_MAX_AGE="${CACHE_RESIDUE_MAX_AGE:-86400}" \
        PLUGIN_MOUNT="$mount" \
        PLUGIN_REBUILD="$rebuild" \
        PLUGIN_RESTORE="$restore" \
        PLUGIN_TTL="${PLUGIN_TTL:-}" \
        PLUGIN_CACHE_KEY="${PLUGIN_CACHE_KEY:-}" \
        PLUGIN_CACHE_KEY_DISABLE_SANITIZE="${PLUGIN_CACHE_KEY_DISABLE_SANITIZE:-}" \
        bash "$CACHER"
}

# Wait until the per-key lock directory exists, up to ~5 seconds.
wait_for_lock() {
    local lock="$CACHE/.locks/foo/bar/1.lock"
    local i=0
    while [ "$i" -lt 50 ]; do
        if [ -d "$lock" ]; then
            return 0
        fi
        sleep 0.1
        i=$((i + 1))
    done
    return 1
}

# A fake rsync placed first in PATH. Fails when any argument mentions "bad",
# otherwise defers to the real rsync. Used to simulate a mid-rebuild failure.
make_failing_rsync() {
    local dir="$BASE/$1/bin"
    mkdir -p "$dir"
    cat > "$dir/rsync" <<EOF
#!/bin/bash
for arg in "\$@"; do
    case "\$arg" in
        *bad*) echo "injected rsync failure" >&2; exit 1 ;;
    esac
done
exec "$REAL_RSYNC" "\$@"
EOF
    chmod +x "$dir/rsync"
    printf '%s' "$dir"
}

# A fake rsync that is slow, so two runs overlap on the lock.
make_slow_rsync() {
    local dir="$BASE/$1/bin"
    mkdir -p "$dir"
    cat > "$dir/rsync" <<EOF
#!/bin/bash
sleep 1
exec "$REAL_RSYNC" "\$@"
EOF
    chmod +x "$dir/rsync"
    printf '%s' "$dir"
}

# A fake rsync that blocks, so a build can be SIGKILLed while holding the lock.
make_hanging_rsync() {
    local dir="$BASE/$1/bin"
    mkdir -p "$dir"
    cat > "$dir/rsync" <<'EOF'
#!/bin/bash
sleep 2
exit 1
EOF
    chmod +x "$dir/rsync"
    printf '%s' "$dir"
}

# ---------------------------------------------------------------------------
echo "# a. zero byte files survive rebuild and restore"
new_case a
mkdir -p "$PROJ/node_modules/nuxt/dist/app/types"
: > "$PROJ/node_modules/nuxt/dist/app/types/augments.js"
echo "module.exports = {}" > "$PROJ/node_modules/index.js"

run_cacher true "" "./node_modules" >/dev/null
check "rebuild writes .cache-complete" test -f "$CACHE/foo/bar/1/.cache-complete"
check "rebuild keeps zero byte file" test -f "$CACHE/foo/bar/1/node_modules/nuxt/dist/app/types/augments.js"
check "cached zero byte file is empty" test ! -s "$CACHE/foo/bar/1/node_modules/nuxt/dist/app/types/augments.js"

rm -rf "$PROJ/node_modules"
run_cacher "" true "./node_modules" >/dev/null
check "restore recreates zero byte file" test -f "$PROJ/node_modules/nuxt/dist/app/types/augments.js"
check "restored zero byte file is empty" test ! -s "$PROJ/node_modules/nuxt/dist/app/types/augments.js"
check "restore recreates other files" test -f "$PROJ/node_modules/index.js"

# ---------------------------------------------------------------------------
echo "# b. failed rebuild keeps the previous cache and cleans its temp dir"
new_case b
mkdir -p "$PROJ/good"
echo "old" > "$PROJ/good/old.txt"
run_cacher true "" "./good" >/dev/null
check "baseline cache exists" test -f "$CACHE/foo/bar/1/good/old.txt"

echo "new" > "$PROJ/good/new.txt"
mkdir -p "$PROJ/bad"
echo "bad" > "$PROJ/bad/file.txt"
FAKE_BIN=$(make_failing_rsync b)

if ( export PATH="$FAKE_BIN:$PATH"; run_cacher true "" "./good,./bad" >/dev/null 2>&1 ); then
    RC=0
else
    RC=$?
fi
check "failed rebuild exits non zero" test "$RC" -ne 0
check "previous cache content survives" test -f "$CACHE/foo/bar/1/good/old.txt"
check "previous cache marker survives" test -f "$CACHE/foo/bar/1/.cache-complete"
check "new content did not leak into old cache" test ! -f "$CACHE/foo/bar/1/good/new.txt"
check "temporary build dir was cleaned up" \
    bash -c "! ls -d '$CACHE/foo/bar/'*.tmp.* 2>/dev/null | grep -q ."

# ---------------------------------------------------------------------------
echo "# c. a cache without the completion marker is treated as empty"
new_case c
mkdir -p "$CACHE/foo/bar/1/node_modules"
echo "stale" > "$CACHE/foo/bar/1/node_modules/stale.js"
mkdir -p "$PROJ/node_modules"

run_cacher "" true "./node_modules" >/dev/null
check "restore without marker does not run" test ! -f "$PROJ/node_modules/stale.js"

# ---------------------------------------------------------------------------
echo "# d. concurrent runs on the same key do not corrupt the cache"
new_case d
mkdir -p "$PROJ/node_modules"
echo "one"   > "$PROJ/node_modules/f1.js"
echo "two"   > "$PROJ/node_modules/f2.js"
echo "three" > "$PROJ/node_modules/f3.js"
SLOW_BIN=$(make_slow_rsync d)

(
    export PATH="$SLOW_BIN:$PATH"
    DRONE_BUILD_NUMBER=1 run_cacher true "" "./node_modules" >/dev/null
) &
P1=$!
(
    export PATH="$SLOW_BIN:$PATH"
    DRONE_BUILD_NUMBER=2 run_cacher true "" "./node_modules" >/dev/null
) &
P2=$!
wait "$P1"; R1=$?
wait "$P2"; R2=$?

check "first concurrent rebuild succeeded" test "$R1" -eq 0
check "second concurrent rebuild succeeded" test "$R2" -eq 0
check "cache is complete after concurrency" test -f "$CACHE/foo/bar/1/.cache-complete"
check "cache content is intact after concurrency" test -f "$CACHE/foo/bar/1/node_modules/f3.js"
check "no temp or backup dirs left behind" \
    bash -c "! ls -d '$CACHE/foo/bar/'*.tmp.* '$CACHE/foo/bar/'*.old.* 2>/dev/null | grep -q ."

# ---------------------------------------------------------------------------
echo "# e. existing behaviours are unchanged"
# [NO CACHE]
new_case e1
mkdir -p "$PROJ/node_modules"
echo "one" > "$PROJ/node_modules/f1.js"
DRONE_COMMIT_MESSAGE="[NO CACHE] do not cache" run_cacher true "" "./node_modules" >/dev/null
check "[NO CACHE] skips rebuild" test ! -d "$CACHE/foo/bar/1"

# [CLEAR CACHE]
new_case e2
mkdir -p "$PROJ/node_modules"
echo "one" > "$PROJ/node_modules/f1.js"
run_cacher true "" "./node_modules" >/dev/null
check "cache exists before clear" test -d "$CACHE/foo/bar/1"
DRONE_COMMIT_MESSAGE="[CLEAR CACHE] wipe it" run_cacher "" true "./node_modules" >/dev/null
check "[CLEAR CACHE] removes the cache folder" test ! -d "$CACHE/foo/bar/1"

# TTL: fresh files must be kept
new_case e3
mkdir -p "$PROJ/node_modules"
echo "one" > "$PROJ/node_modules/f1.js"
run_cacher true "" "./node_modules" >/dev/null
PLUGIN_TTL=7 run_cacher "" true "./node_modules" >/dev/null
check "TTL keeps fresh files" test -f "$PROJ/node_modules/f1.js"

# TTL: invalid value is ignored, restore still works
new_case e4
mkdir -p "$PROJ/node_modules"
echo "one" > "$PROJ/node_modules/f1.js"
run_cacher true "" "./node_modules" >/dev/null
PLUGIN_TTL="nope" run_cacher "" true "./node_modules" >/dev/null
check "invalid TTL does not break restore" test -f "$PROJ/node_modules/f1.js"

# cache_key
new_case e5
mkdir -p "$PROJ/node_modules"
echo "one" > "$PROJ/node_modules/f1.js"
( cd "$PROJ" &&
  env DRONE_REPO_OWNER=foo DRONE_REPO_NAME=bar DRONE_JOB_NUMBER=1 DRONE_BRANCH=master \
      DRONE_BUILD_NUMBER=1 CACHE_ROOT="$CACHE" RSYNC_OPTS="-aH" CACHE_LOCK_TIMEOUT=5 \
      PLUGIN_MOUNT="./node_modules" PLUGIN_REBUILD=true PLUGIN_RESTORE= \
      PLUGIN_CACHE_KEY="DRONE_REPO_OWNER,DRONE_REPO_NAME,DRONE_BRANCH" \
      bash "$CACHER" >/dev/null )
check "cache_key controls the cache path" test -f "$CACHE/foo/bar/master/.cache-complete"

# ---------------------------------------------------------------------------
echo "# f1. a SIGKILLed build leaves a lock that is reclaimed when stale"
new_case f1
mkdir -p "$PROJ/node_modules"
echo "one" > "$PROJ/node_modules/f1.js"
HANG_BIN=$(make_hanging_rsync f1)

ORIG_PATH="$PATH"
export PATH="$HANG_BIN:$PATH"
( cd "$PROJ" && start_cacher true "" "./node_modules" ) >/dev/null 2>&1 &
CACHE_PID=$!
export PATH="$ORIG_PATH"
if wait_for_lock; then ok "killed build took the lock"; else bad "killed build took the lock"; fi
kill -9 "$CACHE_PID" 2>/dev/null
wait "$CACHE_PID" 2>/dev/null
check "lock is left behind after SIGKILL" test -d "$CACHE/.locks/foo/bar/1.lock"

sleep 2
export CACHE_LOCK_STALE_SECONDS=1
run_cacher true "" "./node_modules" >/dev/null
unset CACHE_LOCK_STALE_SECONDS
check "stale lock is reclaimed and rebuild succeeds" test -f "$CACHE/foo/bar/1/.cache-complete"
check "stale lock directory is gone" test ! -d "$CACHE/.locks/foo/bar/1.lock"

# ---------------------------------------------------------------------------
echo "# f2. a waiter acquires the lock as soon as the holder releases it"
new_case f2
mkdir -p "$PROJ/node_modules"
echo "one" > "$PROJ/node_modules/f1.js"
SLOW_BIN=$(make_slow_rsync f2)

export PATH="$SLOW_BIN:$PATH"
( cd "$PROJ" && start_cacher true "" "./node_modules" ) >/dev/null 2>&1 &
HOLDER=$!
if wait_for_lock; then ok "holder took the lock"; else bad "holder took the lock"; fi

export CACHE_LOCK_TIMEOUT=10
run_cacher true "" "./node_modules" >/dev/null 2>&1
WAITER_RC=$?
unset CACHE_LOCK_TIMEOUT
export PATH="$ORIG_PATH"

wait "$HOLDER" 2>/dev/null
check "waiter acquired the lock and completed" test "$WAITER_RC" -eq 0
check "cache is complete after serialized builds" test -f "$CACHE/foo/bar/1/.cache-complete"

# ---------------------------------------------------------------------------
echo "# f3. a non numeric lock timeout does not hang"
new_case f3
mkdir -p "$PROJ/node_modules"
echo "one" > "$PROJ/node_modules/f1.js"
mkdir -p "$CACHE/.locks/foo/bar/1.lock"
touch -t 202001010000 "$CACHE/.locks/foo/bar/1.lock"

export CACHE_LOCK_TIMEOUT=abc
export CACHE_LOCK_STALE_SECONDS=1
OUT=$(run_cacher true "" "./node_modules" 2>&1)
unset CACHE_LOCK_TIMEOUT CACHE_LOCK_STALE_SECONDS
# shellcheck disable=SC2016
check "invalid timeout prints a warning" \
    bash -c 'printf "%s" "$1" | grep -q "Invalid CACHE_LOCK_TIMEOUT"' _ "$OUT"
check "invalid timeout still finishes and rebuilds" test -f "$CACHE/foo/bar/1/.cache-complete"

# ---------------------------------------------------------------------------
echo "# f4. stale temp/backup dirs from killed builds are cleaned up"
new_case f4
mkdir -p "$PROJ/node_modules"
echo "one" > "$PROJ/node_modules/f1.js"
mkdir -p "$CACHE/foo/bar/1.tmp.999.123" "$CACHE/foo/bar/1.old.456"
touch -t 202001010000 "$CACHE/foo/bar/1.tmp.999.123" "$CACHE/foo/bar/1.old.456"

export CACHE_RESIDUE_MAX_AGE=1
run_cacher true "" "./node_modules" >/dev/null
unset CACHE_RESIDUE_MAX_AGE
check "stale temp dir is removed" test ! -d "$CACHE/foo/bar/1.tmp.999.123"
check "stale backup dir is removed" test ! -d "$CACHE/foo/bar/1.old.456"
check "rebuild still succeeds after residue cleanup" test -f "$CACHE/foo/bar/1/.cache-complete"

# ---------------------------------------------------------------------------
echo "# g1. release only removes a lock whose lease matches this run"
new_case g1
mkdir -p "$PROJ/node_modules"
echo "one" > "$PROJ/node_modules/f1.js"
HANG_BIN=$(make_hanging_rsync g1)

ORIG_PATH="$PATH"
export PATH="$HANG_BIN:$PATH"
( cd "$PROJ" && start_cacher true "" "./node_modules" ) >/dev/null 2>&1 &
CACHE_PID=$!
export PATH="$ORIG_PATH"
if wait_for_lock; then ok "holder took the lock"; else bad "holder took the lock"; fi
# Same pid as the holder but a different build/token, as if the lock had already
# been reclaimed and re-acquired by another container with the same pid.
printf 'acquired=1 build=other pid=%s token=other\n' "$CACHE_PID" > "$CACHE/.locks/foo/bar/1.lock/lease"
wait "$CACHE_PID" 2>/dev/null
check "release keeps a lock whose lease does not match" test -d "$CACHE/.locks/foo/bar/1.lock"

# ---------------------------------------------------------------------------
echo "# g2. concurrent stale reclaim leaves exactly one lock owner"
new_case g2
mkdir -p "$PROJ/node_modules"
echo "one" > "$PROJ/node_modules/f1.js"
mkdir -p "$CACHE/.locks/foo/bar/1.lock"
touch -t 202001010000 "$CACHE/.locks/foo/bar/1.lock"

export CACHE_LOCK_STALE_SECONDS=1
export CACHE_LOCK_TIMEOUT=10
run_cacher true "" "./node_modules" >/dev/null 2>&1 &
W1=$!
run_cacher true "" "./node_modules" >/dev/null 2>&1 &
W2=$!
wait "$W1"; G2R1=$?
wait "$W2"; G2R2=$?
unset CACHE_LOCK_STALE_SECONDS CACHE_LOCK_TIMEOUT
check "first concurrent reclaimer completed" test "$G2R1" -eq 0
check "second concurrent reclaimer completed" test "$G2R2" -eq 0
check "cache is complete after concurrent reclaim" test -f "$CACHE/foo/bar/1/.cache-complete"
check "no stale lock dirs left behind" \
    bash -c "! ls -d '$CACHE/.locks/foo/bar/'*.stale.* 2>/dev/null | grep -q ."

# ---------------------------------------------------------------------------
echo "# g3. a leading-zero timeout is not read as octal"
new_case g3
mkdir -p "$PROJ/node_modules"
echo "one" > "$PROJ/node_modules/f1.js"
mkdir -p "$CACHE/.locks/foo/bar/1.lock"
touch -t 202001010000 "$CACHE/.locks/foo/bar/1.lock"

export CACHE_LOCK_TIMEOUT=08
export CACHE_LOCK_STALE_SECONDS=1
G3_OUT=$(run_cacher true "" "./node_modules" 2>&1)
unset CACHE_LOCK_TIMEOUT CACHE_LOCK_STALE_SECONDS
check "leading-zero timeout completes" test -f "$CACHE/foo/bar/1/.cache-complete"
# shellcheck disable=SC2016
check "leading-zero timeout has no octal error" \
    bash -c '! printf "%s" "$1" | grep -qi "value too great"' _ "$G3_OUT"

# ---------------------------------------------------------------------------
echo "# h1. a blank DRONE_JOB_NUMBER still rebuilds and restores"
new_case h1
mkdir -p "$PROJ/node_modules"
echo "one" > "$PROJ/node_modules/f1.js"
H1_OUT=$(DRONE_JOB_NUMBER="" run_cacher true "" "./node_modules" 2>&1)
H1_RC=$?
check "blank job number rebuild succeeds" test "$H1_RC" -eq 0
check "blank job number rebuild has no Invalid argument" \
    bash -c '! printf "%s" "$1" | grep -q "Invalid argument"' _ "$H1_OUT"
check "blank job number falls back to the default key" \
    test -f "$CACHE/foo/bar/default/.cache-complete"
check "blank job number does not cache at the owner/repo root" \
    test ! -e "$CACHE/foo/bar/.cache-complete"
check "blank job number keeps files" test -f "$CACHE/foo/bar/default/node_modules/f1.js"

rm -rf "$PROJ/node_modules"
DRONE_JOB_NUMBER="" run_cacher "" true "./node_modules" >/dev/null
check "blank job number restore succeeds" test -f "$PROJ/node_modules/f1.js"

# ---------------------------------------------------------------------------
echo "# h2. a blank DRONE_JOB_NUMBER falls back to the branch"
new_case h2
mkdir -p "$PROJ/node_modules"
echo "one" > "$PROJ/node_modules/f1.js"
DRONE_JOB_NUMBER="" DRONE_BRANCH="feature-x" run_cacher true "" "./node_modules" >/dev/null
check "blank job number uses the branch as key" \
    test -f "$CACHE/foo/bar/feature-x/.cache-complete"

# ---------------------------------------------------------------------------
echo "# h3. leading/trailing and duplicate slashes in the cache key are normalised"
new_case h3
mkdir -p "$PROJ/node_modules"
echo "one" > "$PROJ/node_modules/f1.js"
printf '/lead//mid/trail/\n' > "$PROJ/.cache_key"
H3_OUT=$(PLUGIN_CACHE_KEY_DISABLE_SANITIZE=true run_cacher true "" "./node_modules" 2>&1)
H3_RC=$?
check "slashy cache key rebuild succeeds" test "$H3_RC" -eq 0
check "slashy cache key rebuild has no Invalid argument" \
    bash -c '! printf "%s" "$1" | grep -q "Invalid argument"' _ "$H3_OUT"
check "slashy cache key is trimmed and collapsed" \
    test -f "$CACHE/lead/mid/trail/.cache-complete"
check "slashy cache key keeps files" test -f "$CACHE/lead/mid/trail/node_modules/f1.js"
check "slashy cache key leaves no temp/backup residue" \
    bash -c "! ls -d '$CACHE/lead/mid/'*.tmp.* '$CACHE/lead/mid/'*.old.* 2>/dev/null | grep -q ."

rm -rf "$PROJ/node_modules"
PLUGIN_CACHE_KEY_DISABLE_SANITIZE=true run_cacher "" true "./node_modules" >/dev/null
check "slashy cache key restore succeeds" test -f "$PROJ/node_modules/f1.js"

# ---------------------------------------------------------------------------
echo
echo "passed: $PASS, failed: $FAIL"
if [ "$FAIL" -ne 0 ]; then
    exit 1
fi
