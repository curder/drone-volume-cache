#!/bin/bash
set -e

CACHE_ROOT="${CACHE_ROOT:-/cache}"
RSYNC_OPTS="${RSYNC_OPTS:--aHA}"
CACHE_LOCK_TIMEOUT="${CACHE_LOCK_TIMEOUT:-120}"
CACHE_LOCK_STALE_SECONDS="${CACHE_LOCK_STALE_SECONDS:-1800}"
CACHE_RESIDUE_MAX_AGE="${CACHE_RESIDUE_MAX_AGE:-86400}"
COMPLETE_MARKER=".cache-complete"

# Validate and normalise a positive integer option. Invalid input warns and
# falls back to the default instead of breaking later integer comparisons.
# 10# strips leading zeros so values like 08 are not read as octal.
normalize_positive_int() {
    local name="$1" value="$2" fallback="$3"

    if ! [[ "$value" =~ ^[0-9]+$ ]]; then
        echo "Invalid $name '$value', falling back to $fallback!" >&2
        printf '%s' "$fallback"
        return 0
    fi
    value=$((10#$value))
    if [ "$value" -lt 1 ]; then
        echo "Invalid $name '$value', falling back to $fallback!" >&2
        printf '%s' "$fallback"
        return 0
    fi
    printf '%s' "$value"
}

CACHE_LOCK_TIMEOUT=$(normalize_positive_int CACHE_LOCK_TIMEOUT "$CACHE_LOCK_TIMEOUT" 120)
CACHE_LOCK_STALE_SECONDS=$(normalize_positive_int CACHE_LOCK_STALE_SECONDS "$CACHE_LOCK_STALE_SECONDS" 1800)
CACHE_RESIDUE_MAX_AGE=$(normalize_positive_int CACHE_RESIDUE_MAX_AGE "$CACHE_RESIDUE_MAX_AGE" 86400)

# Trim trailing slashes from CACHE_ROOT so joining it with CACHE_PATH never
# yields a double slash. A root of "/" is kept as is.
while [[ "$CACHE_ROOT" == */ && "$CACHE_ROOT" != "/" ]]; do
    CACHE_ROOT="${CACHE_ROOT%/}"
done

# Normalise a cache path into a relative key: collapse duplicate slashes and
# strip leading/trailing ones. A trailing slash would make CACHE_DIR end in "/",
# placing the .tmp/.old sibling directories inside the cache itself and breaking
# the atomic swap with "Invalid argument".
normalize_cache_path() {
    local path
    path=$(printf '%s' "$1" | tr -s '/')
    path="${path#/}"
    path="${path%/}"
    printf '%s' "$path"
}

if [ -z "$PLUGIN_MOUNT" ]; then
    echo "Specify folders to cache in the mount property! Plugin won't do anything!"
    exit 0
fi

if [[ $DRONE_COMMIT_MESSAGE == *"[NO CACHE]"* ]]; then
    echo "Found [NO CACHE] in commit message, skipping cache restore and rebuild!"
    exit 0
fi

# A blank DRONE_JOB_NUMBER (a pipeline can define it yet leave it empty) would
# collapse the default key to owner/repo and make every branch share one cache.
# Fall back to the branch, then to a literal default.
CACHE_KEY_PART="${DRONE_JOB_NUMBER:-${DRONE_BRANCH:-default}}"
CACHE_PATH="$DRONE_REPO_OWNER/$DRONE_REPO_NAME/$CACHE_KEY_PART"
if [[ -n "$PLUGIN_CACHE_KEY" ]]; then
    function join_by { local IFS="$1"; shift; echo "$*"; }
    IFS=','; read -ra CACHE_PATH_VARS <<< "$PLUGIN_CACHE_KEY"
    CACHE_PATH_VALUES=()
    for env_var in "${CACHE_PATH_VARS[@]}"; do
        env_var_value="${!env_var}"

        if [[ -z "$env_var_value" ]]; then
            echo "Warning! Environment variable '${env_var}' does not contain a value, it will be ignored!"
        else
            CACHE_PATH_VALUES+=("${env_var_value}")
        fi
    done
    CACHE_PATH=$(join_by / "${CACHE_PATH_VALUES[@]}")
fi

if [[ -e ".cache_key" ]]; then
    echo "Found a .cache_key file to be used as the cache path!"
    CACHE_PATH=$(cut -c-"$(getconf NAME_MAX /)" .cache_key | head -n 1)

    if [[ -n "$PLUGIN_CACHE_KEY_DISABLE_SANITIZE" && "$PLUGIN_CACHE_KEY_DISABLE_SANITIZE" == "true" ]]; then
        echo "Warning! .cache_key will be used as-is. Sanitization is your responsibility to make it filename friendly!"
    else
        CACHE_PATH=$(echo "$CACHE_PATH" | md5sum | cut -d ' ' -f 1)
    fi
fi

CACHE_PATH=$(normalize_cache_path "$CACHE_PATH")
if [[ -z "$CACHE_PATH" ]]; then
    echo "Warning! Cache path is empty after normalisation, falling back to 'default'!"
    CACHE_PATH="default"
fi

CACHE_DIR="$CACHE_ROOT/$CACHE_PATH"

# Lock and temporary directory are only set once we own them, so the EXIT trap
# can release/clean up exactly what this run created and nothing else.
LOCK_DIR=""
TMP_DIR=""
COMMITTED=0
LOCK_BUILD=""
LOCK_TOKEN=""

cleanup() {
    local rc=$?
    trap - EXIT
    if [ -n "$TMP_DIR" ] && [ "$COMMITTED" -ne 1 ]; then
        # Never leave a half written cache build behind.
        rm -rf "$TMP_DIR" 2>/dev/null || true
    fi
    if [ -n "$LOCK_DIR" ]; then
        release_lock
    fi
    exit "$rc"
}
trap cleanup EXIT

# Release our lock, but only while we still own it. A slow build may have had its
# lock reclaimed as stale and re-acquired by someone else. Containers share a PID
# namespace only by accident, so pid alone is not proof of ownership: build
# number, pid and a per-run token must all match the lease we wrote.
release_lock() {
    local f_build f_pid f_token
    local lease_build lease_pid lease_token

    [ -n "$LOCK_DIR" ] || return 0
    # IFS is ',' at this point from the PLUGIN_MOUNT parsing above; reset it so
    # the space separated lease fields split correctly.
    if [ -f "$LOCK_DIR/lease" ] && IFS=' ' read -r _ f_build f_pid f_token < "$LOCK_DIR/lease"; then
        lease_build="${f_build#build=}"
        lease_pid="${f_pid#pid=}"
        lease_token="${f_token#token=}"
        if [ "$lease_build" != "$LOCK_BUILD" ] || \
           [ "$lease_pid" != "$$" ] || \
           [ "$lease_token" != "$LOCK_TOKEN" ]; then
            echo "Cache lock '$LOCK_DIR' is owned by another build (build=$lease_build pid=$lease_pid), leaving it alone!"
            return 0
        fi
    else
        echo "Cache lock '$LOCK_DIR' has no readable lease, leaving it for stale reclaim!"
        return 0
    fi
    # Parent directories are intentionally kept: removing them races with
    # waiters that only recreate the immediate parent once.
    rm -rf "$LOCK_DIR" 2>/dev/null || true
}

# Portable file mtime in epoch seconds (GNU/busybox stat, then BSD stat).
file_mtime() {
    local value
    if value=$(stat -c %Y "$1" 2>/dev/null); then
        echo "$value"
    elif value=$(stat -f %m "$1" 2>/dev/null); then
        echo "$value"
    else
        return 1
    fi
}

# Remove temp/backup directories left by builds that were killed before their
# EXIT trap could run. Only entries older than CACHE_RESIDUE_MAX_AGE are touched
# so a concurrently running build is never deleted.
cleanup_residue() {
    local parent base now entry mtime

    parent=$(dirname "$CACHE_DIR")
    base=$(basename "$CACHE_DIR")
    [ -d "$parent" ] || return 0

    now=$(date +%s)
    for entry in "$parent/$base.tmp."* "$parent/$base.old."*; do
        [ -e "$entry" ] || continue
        mtime=$(file_mtime "$entry") || continue
        if [ $((now - mtime)) -ge "$CACHE_RESIDUE_MAX_AGE" ]; then
            echo "Removing stale cache residue '$entry'!"
            rm -rf "$entry" 2>/dev/null || true
        fi
    done
}

# mkdir based spin lock scoped to the cache path. Returns non zero on timeout so
# the caller can fail open instead of blocking the deployment. A lock directory
# that has not been touched for CACHE_LOCK_STALE_SECONDS is considered orphaned
# (for example a build that was SIGKILLed) and is reclaimed.
acquire_lock() {
    local lock_dir="$CACHE_ROOT/.locks/$CACHE_PATH.lock"
    local lock_parent
    local waited=0
    local now mtime stale_dir

    lock_parent=$(dirname "$lock_dir")
    while true; do
        # The parent may have been removed by an older version or another
        # cleanup; recreate it every round so waiters never get stuck.
        if ! mkdir -p "$lock_parent"; then
            echo "Could not create cache lock directory '$lock_parent', skipping cache operation!"
            return 1
        fi
        if mkdir "$lock_dir" 2>/dev/null; then
            break
        fi

        if now=$(date +%s) && mtime=$(file_mtime "$lock_dir"); then
            if [ $((now - mtime)) -ge "$CACHE_LOCK_STALE_SECONDS" ]; then
                # Reclaim by renaming: only the process whose mv succeeds owns
                # the removal, so two waiters cannot both delete and recreate.
                stale_dir="$lock_dir.stale.$$.${RANDOM}"
                if mv "$lock_dir" "$stale_dir" 2>/dev/null; then
                    echo "Removing stale cache lock '$lock_dir' (unchanged for $((now - mtime))s)!"
                    rm -rf "$stale_dir" 2>/dev/null || true
                fi
                continue
            fi
        fi

        if [ "$waited" -ge "$CACHE_LOCK_TIMEOUT" ]; then
            echo "Could not acquire cache lock '$lock_dir' within ${CACHE_LOCK_TIMEOUT}s, skipping cache operation to avoid blocking the build!"
            return 1
        fi
        sleep 1
        waited=$((waited + 1))
    done

    LOCK_DIR="$lock_dir"
    LOCK_BUILD="${DRONE_BUILD_NUMBER:-unknown}"
    LOCK_TOKEN="$(date +%s)-$$-${RANDOM}-${RANDOM}"
    # Lease file records who holds the lock; its mtime drives stale detection and
    # its fields let the owner prove ownership before releasing.
    printf 'acquired=%s build=%s pid=%s token=%s\n' \
        "$(date +%s)" "$LOCK_BUILD" "$$" "$LOCK_TOKEN" > "$lock_dir/lease" 2>/dev/null || true
    return 0
}

# Copy one configured source into the given destination root.
# Returns non zero when rsync fails so set -e aborts the rebuild.
sync_source_to() {
    local source="$1"
    local dest_root="$2"
    local source_dir

    if [ -d "$source" ]; then
        echo "Rebuilding cache for folder $source..."
        mkdir -p "$dest_root/$source"
        # RSYNC_OPTS is intentionally word-split to allow multiple options.
        # shellcheck disable=SC2086
        rsync $RSYNC_OPTS --delete "$source/" "$dest_root/$source"
    elif [ -f "$source" ]; then
        echo "Rebuilding cache for file $source..."
        source_dir=$(dirname "$source")
        mkdir -p "$dest_root/$source_dir"
        # shellcheck disable=SC2086
        rsync $RSYNC_OPTS --delete "$source" "$dest_root/$source_dir/"
    else
        echo "$source does not exist, removing from cached folder..."
        rm -rf "${dest_root:?}/${source:?}"
    fi
}

IFS=','; read -ra SOURCES <<< "$PLUGIN_MOUNT"
if [[ -n "$PLUGIN_REBUILD" && "$PLUGIN_REBUILD" == "true" ]]; then
    acquire_lock || exit 0
    cleanup_residue

    # Build into a temporary directory first and swap it in only once every
    # source has been copied, so a failed or interrupted rebuild can never
    # corrupt the cache that is already on disk.
    TMP_DIR="$CACHE_DIR.tmp.${DRONE_BUILD_NUMBER:-0}.$$"
    rm -rf "$TMP_DIR"
    mkdir -p "$TMP_DIR"

    for source in "${SOURCES[@]}"; do
        sync_source_to "$source" "$TMP_DIR"
    done

    printf 'completed at %s by build %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${DRONE_BUILD_NUMBER:-unknown}" > "$TMP_DIR/$COMPLETE_MARKER"

    OLD_DIR="$CACHE_DIR.old.$$"
    if [ -e "$CACHE_DIR" ]; then
        rm -rf "$OLD_DIR"
        mv "$CACHE_DIR" "$OLD_DIR"
    fi
    if ! mv "$TMP_DIR" "$CACHE_DIR"; then
        echo "Failed to move rebuilt cache into place, restoring previous cache!"
        if [ -e "$OLD_DIR" ]; then
            mv "$OLD_DIR" "$CACHE_DIR" || true
        fi
        exit 1
    fi
    COMMITTED=1
    TMP_DIR=""
    rm -rf "$OLD_DIR" 2>/dev/null || true
    echo "Cache rebuild complete for $CACHE_PATH."
elif [[ -n "$PLUGIN_RESTORE" && "$PLUGIN_RESTORE" == "true" ]]; then
    acquire_lock || exit 0
    cleanup_residue

    # Clear existing cache if asked in commit message
    if [[ $DRONE_COMMIT_MESSAGE == *"[CLEAR CACHE]"* ]]; then
        if [ -d "$CACHE_DIR" ]; then
            echo "Found [CLEAR CACHE] in commit message, clearing cache..."
            rm -rf "$CACHE_DIR"
            exit 0
        fi
    fi
    # Remove files older than TTL
    # String comparison on purpose: TTL may be invalid input and must not abort
    # the build before the numeric check below reports it.
    # shellcheck disable=SC2071
    if [[ -n "$PLUGIN_TTL" && "$PLUGIN_TTL" > "0" ]]; then
        if [[ $PLUGIN_TTL =~ ^[0-9]+$ ]]; then
            if [ -d "$CACHE_DIR" ]; then
              echo "Removing files and (empty) folders older than $PLUGIN_TTL days..."
              find "$CACHE_DIR" -type f -ctime +"$PLUGIN_TTL" -delete
              find "$CACHE_DIR" -type d -ctime +"$PLUGIN_TTL" -empty -delete
            fi
        else
            echo "Invalid value for ttl, please enter a positive integer. Plugin will ignore ttl."
        fi
    fi

    # A cache is only valid when its rebuild finished and wrote the marker.
    # Caches created before this plugin version (or half copied ones) have no
    # marker and are treated as empty, which means one cold build after upgrade.
    if [ ! -f "$CACHE_DIR/$COMPLETE_MARKER" ]; then
        echo "No complete cache at $CACHE_DIR (missing $COMPLETE_MARKER), treating as empty cache!"
        exit 0
    fi

    # Restore from cache
    for source in "${SOURCES[@]}"; do
        if [ -d "$CACHE_DIR/$source" ]; then
            echo "Restoring cache for folder $source..."
            mkdir -p "$source"
            # shellcheck disable=SC2086
            rsync $RSYNC_OPTS --delete "$CACHE_DIR/$source/" "$source"
        elif [ -f "$CACHE_DIR/$source" ]; then
            echo "Restoring cache for file $source..."
            source_dir=$(dirname "$source")
            mkdir -p "$source_dir"
            # shellcheck disable=SC2086
            rsync $RSYNC_OPTS --delete "$CACHE_DIR/$source" "$source_dir/"
        else
            echo "No cache for $source"
        fi
    done
else
    echo "No restore or rebuild flag specified, plugin won't do anything!"
fi
