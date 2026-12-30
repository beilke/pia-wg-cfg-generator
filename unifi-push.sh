#!/bin/bash
# unifi-push.sh — push freshly generated PIA WireGuard configs to UniFi VPN client networks.
#
# The UniFi controller stores WireGuard client profiles as the full .conf file
# content inside the networkconf object (wireguard_client_mode: "file").
# This script logs into the UniFi OS console, matches each generated
# pia-<region>-*.conf to its UniFi network by name, and PUTs the new config.
#
# Usage: unifi-push.sh [directory with .conf files]   (default: CONFIG_DIR)
#
# Settings (from the environment, or settings.env written by the entrypoint):
#   PUSH_TO_UNIFI     "1" to enable (anything else = no-op)
#   UNIFI_URL         e.g. https://192.168.1.1  (UniFi OS console)
#   UNIFI_USER        local admin username (not SSO)
#   UNIFI_PASS        local admin password
#   UNIFI_SITE        controller site (default: default)
#   UNIFI_REGION_MAP  comma list of <region>=<UniFi network name>, e.g.
#                     br=PIA-VPN-Brazil,uk=PIA-VPN-London
#   UNIFI_PINNED_KEY  optional: public key of the console's certificate
#                     (sha256//...). The certificate is self-signed, so without
#                     this the console's identity is not checked.
#
# Always exits 0 — a push failure must never break config generation/cron.

APP_DIR="${APP_DIR:-/app}"
if [ -f "$APP_DIR/settings.env" ]; then
  # shellcheck disable=SC1091
  . "$APP_DIR/settings.env"
fi

if [ "${PUSH_TO_UNIFI:-0}" != "1" ]; then
  exit 0
fi

LOG_FILE="${LOG_DIR:-/logs}/unifi-push.log"
CONF_DIR="${1:-${CONFIG_DIR:-/configs}}"
UNIFI_SITE="${UNIFI_SITE:-default}"

log() {
  echo "$(date '+%Y-%m-%d %H:%M:%S') - unifi-push: $1" | tee -a "$LOG_FILE"
}

for var in UNIFI_URL UNIFI_USER UNIFI_PASS UNIFI_REGION_MAP; do
  if [ -z "${!var:-}" ]; then
    log "ERROR: $var is not set — cannot push to UniFi"
    exit 0
  fi
done

# Session cookie and CSRF header, readable by the owner only
SESSION_DIR="$(mktemp -d)"
trap 'rm -rf "$SESSION_DIR"' EXIT
: > "$SESSION_DIR/headers"

# unifi_api METHOD PATH — the JSON body comes from stdin. Passwords and private
# keys must not be arguments, every process on the machine can read those.
unifi_api() {
  curl -sk --max-time 30 ${UNIFI_PINNED_KEY:+--pinnedpubkey "$UNIFI_PINNED_KEY"} \
    -b "$SESSION_DIR/cookies" -c "$SESSION_DIR/cookies" -D "$SESSION_DIR/response-headers" \
    -H 'Content-Type: application/json' -H "@$SESSION_DIR/headers" \
    -X "$1" --data-binary @- "$UNIFI_URL$2"
}

# Prints "ok" or the reason of the failure
result_of() {
  jq -r 'if .meta.rc == "ok" then "ok" else (.meta.msg // "no error message") end' 2>/dev/null <<< "$1" | grep . ||
    echo "no usable answer"
}

# ---------------------------------------------------------------------------
# 1. Login (UniFi OS: POST /api/auth/login, grab session cookie + CSRF token)
# ---------------------------------------------------------------------------
export UNIFI_USER UNIFI_PASS
jq -n '{username: env.UNIFI_USER, password: env.UNIFI_PASS}' | unifi_api POST /api/auth/login > /dev/null
curl_exit=$?
unset UNIFI_USER UNIFI_PASS

if [ $curl_exit -ne 0 ]; then
  log "ERROR: cannot reach $UNIFI_URL (curl error $curl_exit; 90 = UNIFI_PINNED_KEY does not match)"
  exit 0
fi
if ! grep -qi 'TOKEN' "$SESSION_DIR/cookies" 2>/dev/null; then
  log "ERROR: UniFi login failed (no session cookie) — check UNIFI_USER/UNIFI_PASS"
  exit 0
fi
tr -d '\r' < "$SESSION_DIR/response-headers" | grep -i '^x-csrf-token:' | head -n 1 > "$SESSION_DIR/headers"

# ---------------------------------------------------------------------------
# 2. Fetch all network configs once
# ---------------------------------------------------------------------------
api="/proxy/network/api/s/$UNIFI_SITE/rest/networkconf"
networks_json="$(unifi_api GET "$api" < /dev/null)"
result="$(result_of "$networks_json")"
if [ "$result" != "ok" ]; then
  log "ERROR: failed to fetch the networks from the controller ($result)"
  exit 0
fi

# ---------------------------------------------------------------------------
# 3. Push each region's config
# ---------------------------------------------------------------------------
pushed=0
failed=0
skipped=0

IFS=',' read -ra mappings <<< "$UNIFI_REGION_MAP"
for mapping in "${mappings[@]}"; do
  region="${mapping%%=*}"
  region="${region// /}"
  netname="${mapping#*=}"

  if [ -z "$region" ] || [ -z "$netname" ] || [ "$mapping" = "${mapping#*=}" ]; then
    log "WARNING: bad mapping entry '$mapping' — expected <region>=<network name>"
    skipped=$((skipped + 1))
    continue
  fi

  # Newest config of exactly this region (pia-uk-* would also match uk-london)
  conf_file="$(ls -t "$CONF_DIR"/pia-"$region"-*.conf 2>/dev/null | while IFS= read -r file; do
    if grep -qxF "# Region: $region" "$file"; then
      echo "$file"
      break
    fi
  done)"
  if [ -z "$conf_file" ]; then
    log "WARNING: no new config for region '$region' — '$netname' keeps its current one"
    skipped=$((skipped + 1))
    continue
  fi
  conf_name="$(basename "$conf_file")"

  net_id="$(jq -r --arg n "$netname" \
    '.data[] | select(.name == $n and .purpose == "vpn-client") | ._id' <<< "$networks_json" | head -n 1)"

  if [ -n "$net_id" ]; then
    response="$(jq -n --rawfile conf "$conf_file" --arg fn "$conf_name" \
      '{wireguard_client_configuration_file: $conf, wireguard_client_configuration_filename: $fn}' |
      unifi_api PUT "$api/$net_id")"
    action="updated"
  else
    # Network doesn't exist yet — create it
    address="$(sed -n 's/^Address = //p' "$conf_file")"
    response="$(jq -n --rawfile conf "$conf_file" --arg fn "$conf_name" \
      --arg name "$netname" --arg subnet "$address" \
      '{name: $name, purpose: "vpn-client", vpn_type: "wireguard-client",
        enabled: true, wireguard_client_mode: "file",
        wireguard_client_configuration_file: $conf,
        wireguard_client_configuration_filename: $fn,
        ip_subnet: $subnet, mss_clamp: "auto",
        interface_mtu: 1420, interface_mtu_enabled: false}' |
      unifi_api POST "$api")"
    action="created"
  fi

  result="$(result_of "$response")"
  if [ "$result" = "ok" ]; then
    pushed=$((pushed + 1))
    [ "$action" = "created" ] && log "Created vpn-client network '$netname'"
  else
    log "ERROR: '$netname' could not be $action with $conf_name ($result)"
    failed=$((failed + 1))
  fi
done

log "$pushed pushed, $failed failed, $skipped skipped"
exit 0
