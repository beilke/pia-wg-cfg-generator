#!/bin/sh
set -e

APP_DIR="${APP_DIR:-/app}"
LOG_DIR="${LOG_DIR:-/logs}"
CONFIG_DIR="${CONFIG_DIR:-/configs}"
mkdir -p "$CONFIG_DIR" "$LOG_DIR"

log() {
    printf '%s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" | tee -a "$LOG_DIR/entrypoint.log"
}

error_exit() {
    log "ERROR: $1"
    exit 1
}

# Print NAME='value', safe to read back with "." whatever the value contains
setting() {
    printf "%s='%s'\n" "$1" "$(printf '%s' "$2" | sed "s/'/'\\\\''/g")"
}

# Fetch the credentials from Vault, if it is set up
if [ -n "$VAULT_ADDR" ] && [ -n "$VAULT_TOKEN" ]; then
    if [ -f /vault-shared/scripts/vault-init-container.sh ]; then
        . /vault-shared/scripts/vault-init-container.sh || error_exit "Failed to source the Vault init script"
        fetch_and_export 'secret/data/pia/general' 'PIA_PASS' 'pia_pass' ||
            error_exit "Failed to fetch PIA_PASS from Vault"
        # Falls back to PIA_USER from the environment
        fetch_and_export_optional 'secret/data/pia/general' 'PIA_USER' 'pia_user' || true

        # Missing UniFi credentials must not stop the config generation
        if [ "${PUSH_TO_UNIFI:-0}" = "1" ]; then
            fetch_and_export_optional 'secret/data/mcp-infrastructure/unifi' 'UNIFI_USER' 'username' || true
            fetch_and_export_optional 'secret/data/mcp-infrastructure/unifi' 'UNIFI_PASS' 'password' || true
        fi
    else
        log "WARNING: Vault is configured but its init script is not mounted, using the environment variables"
    fi
fi

case "$PIA_USER" in
    ""|your_pia_username|p1234567) error_exit "PIA_USER is not set" ;;
esac
case "$PIA_PASS" in
    ""|your_pia_password|your-pia-password) error_exit "PIA_PASS is not set" ;;
esac

# The update runs read these files. Both hold passwords: owner only.
(
    umask 077
    printf 'PIA_USER=%s\nPIA_PASS=%s\n' "$PIA_USER" "$PIA_PASS" > "$APP_DIR/credentials.properties"
    {
        setting CONFIG_DIR "$CONFIG_DIR"
        setting LOG_DIR "$LOG_DIR"
        setting DEBUG "${DEBUG:-0}"
        setting PIA_SERVER_LIST_URL "$PIA_SERVER_LIST_URL"
        setting PUSH_TO_UNIFI "${PUSH_TO_UNIFI:-0}"
        setting UNIFI_URL "$UNIFI_URL"
        setting UNIFI_SITE "${UNIFI_SITE:-default}"
        setting UNIFI_REGION_MAP "$UNIFI_REGION_MAP"
        setting UNIFI_PINNED_KEY "$UNIFI_PINNED_KEY"
        setting UNIFI_USER "$UNIFI_USER"
        setting UNIFI_PASS "$UNIFI_PASS"
    } > "$APP_DIR/settings.env"
)
chmod 600 "$APP_DIR/credentials.properties" "$APP_DIR/settings.env"
unset PIA_USER PIA_PASS UNIFI_USER UNIFI_PASS VAULT_TOKEN

echo "$REGIONS" | tr ',' '\n' | tr -d ' ' > "$APP_DIR/regions.properties"
log "Regions: $REGIONS, schedule: $UPDATE_INTERVAL"

# A failure here (rate limit, no network) is no reason to stop: cron tries again
"$APP_DIR/cron-wrapper.sh" || log "WARNING: first update failed, next try on schedule"

echo "$UPDATE_INTERVAL $APP_DIR/cron-wrapper.sh >> $LOG_DIR/cron-output.log 2>&1" | crontab -

# For the health check
touch "$APP_DIR/startup_complete"

exec crond -f -l 2
