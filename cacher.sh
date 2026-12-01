#!/bin/bash
set -e

CACHE_ROOT="${CACHE_ROOT:-/cache}"
RSYNC_OPTS="${RSYNC_OPTS:--aHA}"
CACHE_LOCK_TIMEOUT="${CACHE_LOCK_TIMEOUT:-120}"
COMPLETE_MARKER=".cache-complete"

if [ -z "$PLUGIN_MOUNT" ]; then
    echo "Specify folders to cache in the mount property! Plugin won't do anything!"
    exit 0
fi

if [[ $DRONE_COMMIT_MESSAGE == *"[NO CACHE]"* ]]; then
    echo "Found [NO CACHE] in commit message, skipping cache restore and rebuild!"
    exit 0
fi

CACHE_PATH="$DRONE_REPO_OWNER/$DRONE_REPO_NAME/$DRONE_JOB_NUMBER"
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

CACHE_DIR="$CACHE_ROOT/$CACHE_PATH"

# Lock and temporary directory are only set once we own them, so the EXIT trap
# can release/clean up exactly what this run created and nothing else.
LOCK_DIR=""
TMP_DIR=""
COMMITTED=0

cleanup() {
    local rc=$?
    trap - EXIT
    if [ -n "$TMP_DIR" ] && [ "$COMMITTED" -ne 1 ]; then
        # Never leave a half written cache build behind.
        rm -rf "$TMP_DIR" 2>/dev/null || true
    fi
    if [ -n "$LOCK_DIR" ]; then
        rm -rf "$LOCK_DIR" 2>/dev/null || true
        # Drop now empty parent directories; rmdir only removes empty ones.
        rmdir -p "$(dirname "$LOCK_DIR")" 2>/dev/null || true
    fi
    exit "$rc"
}
trap cleanup EXIT

# mkdir based spin lock scoped to the cache path. Returns non zero on timeout so
# the caller can fail open instead of blocking the deployment.
acquire_lock() {
    local lock_dir="$CACHE_ROOT/.locks/$CACHE_PATH.lock"
    local waited=0

    if ! mkdir -p "$(dirname "$lock_dir")"; then
        echo "Could not create cache lock directory '$lock_dir', skipping cache operation!"
        return 1
    fi
    while ! mkdir "$lock_dir" 2>/dev/null; do
        if [ "$waited" -ge "$CACHE_LOCK_TIMEOUT" ]; then
            echo "Could not acquire cache lock '$lock_dir' within ${CACHE_LOCK_TIMEOUT}s, skipping cache operation to avoid blocking the build!"
            return 1
        fi
        sleep 1
        waited=$((waited + 1))
    done
    LOCK_DIR="$lock_dir"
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
