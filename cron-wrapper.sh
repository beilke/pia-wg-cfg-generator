#!/bin/bash
# One update run: generate new configs, swap them in, push them to UniFi.
# The entrypoint runs it at startup and cron runs it on schedule.
# By hand: docker exec pia-wg-generator /app/cron-wrapper.sh

APP_DIR="${APP_DIR:-/app}"

# Settings saved by the entrypoint
if [ -f "$APP_DIR/settings.env" ]; then
    set -a
    # shellcheck disable=SC1091
    . "$APP_DIR/settings.env"
    set +a
fi

CONFIG_DIR="${CONFIG_DIR:-/configs}"
LOG_DIR="${LOG_DIR:-/logs}"
NEW_DIR="$APP_DIR/new-configs"

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') - $1"
}

region_of() {
    sed -n 's/^# Region: //p' "$1" | head -n 1
}

# A run can wait 15 minutes for the rate limit, so the next one may already start
exec 9> "$APP_DIR/update.lock"
if ! flock -n 9; then
    log "Another update is still running, skipping this one"
    exit 0
fi

# Keep one old file per log
for file in "$LOG_DIR"/*.log; do
    if [ -f "$file" ] && [ "$(stat -c %s "$file")" -gt 5242880 ]; then
        mv "$file" "$file.old"
    fi
done

rm -rf "$NEW_DIR"
mkdir -p "$NEW_DIR" "$CONFIG_DIR"

cd "$APP_DIR" || exit 1
# 9>&-: do not pass the lock on, a leftover child process would keep holding it
if ! OUTPUT_DIR="$NEW_DIR" ./pia-wg-cfg-generator.sh 9>&-; then
    log "ERROR: no new configs, the existing ones in $CONFIG_DIR stay as they are"
    exit 1
fi

# Swap in the new config of each region. A region that failed keeps its old one.
failed=0
for new in "$NEW_DIR"/pia-*.conf; do
    name="$(basename "$new")"
    region="$(region_of "$new")"
    if ! cp "$new" "$CONFIG_DIR/.$name.tmp" || ! mv "$CONFIG_DIR/.$name.tmp" "$CONFIG_DIR/$name"; then
        log "ERROR: could not write $CONFIG_DIR/$name"
        rm -f "$CONFIG_DIR/.$name.tmp"
        failed=1
        continue
    fi
    for old in "$CONFIG_DIR"/pia-*.conf; do
        if [ "$old" != "$CONFIG_DIR/$name" ] && [ "$(region_of "$old")" = "$region" ]; then
            rm -f "$old"
        fi
    done
done

# Remove configs of regions that are no longer in the settings
for old in "$CONFIG_DIR"/pia-*.conf; do
    [ -f "$old" ] || continue
    region="$(region_of "$old")"
    if [ -n "$region" ] && ! grep -qxF "$region" "$APP_DIR/regions.properties"; then
        rm -f "$old"
    fi
done

# Only the configs of this run: pushing an old one again would restart its tunnel for nothing
"$APP_DIR/unifi-push.sh" "$NEW_DIR"

# Private keys stay in one place only
rm -rf "$NEW_DIR"
exit "$failed"
