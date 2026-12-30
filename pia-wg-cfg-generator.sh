#!/bin/bash
set -euo pipefail

#=============================================================================
# PIA WireGuard Configuration Generator
# Generates WireGuard configs for Private Internet Access VPN
#=============================================================================

# Configuration
: "${DEBUG:=0}"
: "${MAX_RETRIES:=3}"
: "${RETRY_DELAY:=5}"
: "${PING_COUNT:=3}"
: "${PING_TIMEOUT:=5}"
: "${RATE_LIMIT_WAIT:=900}"
: "${OUTPUT_DIR:=./configs}"

CA_CERT="./ca/ca.rsa.4096.crt"
PROPERTIES_FILE="./regions.properties"
CREDENTIALS_FILE="./credentials.properties"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

# Log file
LOG_FILE="${LOG_DIR:-/logs}/generator.log"
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
touch "$LOG_FILE" 2>/dev/null || true

# Everything created from here on (configs with private keys) is for the owner only
umask 077

#=============================================================================
# Logging Functions
#=============================================================================

write_log() {
    local color="$1" msg
    msg="[$(date +'%Y-%m-%d %H:%M:%S')] $2"
    printf '%b%s%b\n' "$color" "$msg" "$NC"
    { printf '%s\n' "$msg" >> "$LOG_FILE"; } 2>/dev/null || true
}

error() { write_log "$RED" "ERROR: $*" >&2; }
warn() { write_log "$YELLOW" "WARNING: $*"; }
info() { write_log "$GREEN" "$*"; }

# Never pass a password, token, key or whole response to debug
debug() {
    if [ "$DEBUG" = "1" ]; then
        write_log "$CYAN" "DEBUG: $*" >&2
    fi
}

#=============================================================================
# Utility Functions
#=============================================================================

# Escape a value for a quoted string in a curl config file. Secrets go to curl
# through stdin (-K -): arguments can be read by every process on the machine.
curl_escape() {
    local value="${1//\\/\\\\}"
    printf '%s' "${value//\"/\\\"}"
}

# Read KEY=value from the credentials file, without spaces around the value
read_credential() {
    sed -n "s/^$1=//p" "$CREDENTIALS_FILE" | head -n 1 | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'
}

sanitize_filename() {
    echo "$1" | tr -cd '[:alnum:]._-' | tr '[:upper:]' '[:lower:]'
}

validate_region_id() {
    local region="$1"
    if [[ ! "$region" =~ ^[a-z0-9_-]+$ ]]; then
        error "Invalid region ID: $region"
        return 1
    fi
    return 0
}

#=============================================================================
# Load Credentials
#=============================================================================

load_credentials() {
    if [ ! -s "$CREDENTIALS_FILE" ]; then
        error "Credentials file not found or empty: $CREDENTIALS_FILE"
        return 1
    fi

    local perms
    perms=$(stat -c '%a' "$CREDENTIALS_FILE" 2>/dev/null || echo "unknown")
    if [ "$perms" != "600" ] && [ "$perms" != "400" ] && [ "$perms" != "unknown" ]; then
        warn "Credentials file has weak permissions: $perms (should be 600)"
    fi

    PIA_USER=$(read_credential PIA_USER)
    PIA_PASS=$(read_credential PIA_PASS)

    if [ -z "$PIA_USER" ] || [ -z "$PIA_PASS" ]; then
        error "PIA_USER or PIA_PASS is missing in $CREDENTIALS_FILE"
        return 1
    fi
}

#=============================================================================
# Authenticate with PIA
#=============================================================================

authenticate() {
    local url="https://www.privateinternetaccess.com/api/client/v2/token"
    local attempt output http_code response message
    local waited=0

    for ((attempt = 1; attempt <= MAX_RETRIES; attempt++)); do
        # The HTTP status is added as the last line of the output
        output=$(curl -s -K - -w '\n%{http_code}' --max-time 30 "$url" <<EOF
form-string = "username=$(curl_escape "$PIA_USER")"
form-string = "password=$(curl_escape "$PIA_PASS")"
EOF
        )
        http_code="${output##*$'\n'}"
        response="${output%$'\n'*}"
        message=$(jq -r '.message // empty' <<< "$response" 2>/dev/null)

        case "$http_code" in
            200)
                TOKEN=$(jq -r '.token // empty' <<< "$response" 2>/dev/null)
                if [ -n "$TOKEN" ]; then
                    return 0
                fi
                warn "PIA sign-in: no token in the answer"
                ;;
            401|403)
                # Trying again with the same password only leads to the rate limit
                error "PIA refused the user name or password (HTTP $http_code) $message"
                return 1
                ;;
            429)
                if [ "$waited" -eq 1 ]; then
                    error "PIA sign-in still rate limited after waiting"
                    return 1
                fi
                waited=1
                warn "PIA sign-in rate limited (HTTP 429), next try in ${RATE_LIMIT_WAIT}s"
                sleep "$RATE_LIMIT_WAIT"
                continue
                ;;
            *)
                warn "PIA sign-in failed (HTTP $http_code) $message"
                ;;
        esac

        if [ "$attempt" -lt "$MAX_RETRIES" ]; then
            sleep "$RETRY_DELAY"
        fi
    done

    error "PIA sign-in failed after $MAX_RETRIES attempts"
    return 1
}

#=============================================================================
# Fetch Server List
#=============================================================================

fetch_server_list() {
    local url="${PIA_SERVER_LIST_URL:-https://serverlist.piaservers.net/vpninfo/servers/v6}"
    local attempt response
    debug "Server list URL: $url"

    for ((attempt = 1; attempt <= MAX_RETRIES; attempt++)); do
        # The first line is the list, the rest is its signature
        if response=$(curl -sf --max-time 30 "$url"); then
            SERVER_LIST=$(head -n 1 <<< "$response")
            if jq -e '.regions | length > 0' <<< "$SERVER_LIST" >/dev/null 2>&1; then
                return 0
            fi
        fi
        warn "No usable server list (attempt $attempt of $MAX_RETRIES)"

        if [ "$attempt" -lt "$MAX_RETRIES" ]; then
            sleep "$RETRY_DELAY"
        fi
    done

    error "Failed to fetch the server list from $url"
    return 1
}

#=============================================================================
# Load Regions
#=============================================================================

load_regions() {
    if [ ! -f "$PROPERTIES_FILE" ] || [ ! -s "$PROPERTIES_FILE" ]; then
        error "Regions file not found or empty: $PROPERTIES_FILE"
        return 1
    fi

    REGION_IDS=()
    local line_num=0

    while IFS= read -r region || [ -n "$region" ]; do
        ((line_num++))

        [[ -z "$region" || "$region" =~ ^[[:space:]]*# ]] && continue

        region=$(echo "$region" | tr -d '[:space:]')

        if validate_region_id "$region"; then
            REGION_IDS+=("$region")
        else
            warn "Line $line_num: Skipping invalid region: $region"
        fi
    done < "$PROPERTIES_FILE"

    if [ ${#REGION_IDS[@]} -eq 0 ]; then
        error "No valid regions found in $PROPERTIES_FILE"
        return 1
    fi

    return 0
}

#=============================================================================
# Ping Server
#=============================================================================

ping_server() {
    local server="$1"
    local ping_result

    debug "Pinging $server (count: $PING_COUNT, timeout: $PING_TIMEOUT)"

    if command -v timeout >/dev/null 2>&1; then
        ping_result=$(timeout "$PING_TIMEOUT" ping -c "$PING_COUNT" -W 2 -q "$server" 2>/dev/null || echo "")
    else
        ping_result=$(ping -c "$PING_COUNT" -W 2 -q "$server" 2>/dev/null || echo "")
    fi

    if [ -z "$ping_result" ]; then
        debug "Ping failed for $server"
        echo "999999"
        return 1
    fi

    local avg_ping
    avg_ping=$(echo "$ping_result" | awk -F '/' 'END {print ($5 != "" ? $5 : "999999")}')

    if [[ "$avg_ping" =~ ^[0-9]+\.?[0-9]*$ ]]; then
        debug "Ping result for $server: ${avg_ping}ms"
        echo "$avg_ping"
        return 0
    else
        debug "Invalid ping result for $server: $avg_ping"
        echo "999999"
        return 1
    fi
}

#=============================================================================
# Find Best Server
#=============================================================================

find_best_server() {
    local region="$1"

    local wg_servers_json
    wg_servers_json=$(echo "$SERVER_LIST" | jq -c --arg reg "$region" \
        '.regions[] | select(.id == $reg) | .servers.wg // empty')

    if [ -z "$wg_servers_json" ] || [ "$wg_servers_json" = "null" ]; then
        error "No WireGuard servers found for region: $region"
        debug "Available regions: $(echo "$SERVER_LIST" | jq -r '.regions[].id' | tr '\n' ' ')"
        return 1
    fi

    local server_count
    server_count=$(echo "$wg_servers_json" | jq '. | length')

    local servers_data
    servers_data=$(echo "$wg_servers_json" | jq -r '.[] | "\(.ip)|\(.cn)"')

    if [ -z "$servers_data" ]; then
        error "Failed to parse server data for region: $region"
        return 1
    fi

    local best_server=""
    local best_ping=999999
    local best_host=""
    local tested=0

    while IFS='|' read -r ip hostname; do
        ((tested++))

        # These values end up in the configuration file
        if [[ ! "$ip" =~ ^[0-9.]+$ ]] || [[ ! "$hostname" =~ ^[A-Za-z0-9._-]+$ ]]; then
            warn "Skipping a server with an unexpected address in region $region"
            continue
        fi

        local ping_time
        ping_time=$(ping_server "$ip")

        if [ "$ping_time" != "999999" ]; then
            if (( $(echo "$ping_time < $best_ping" | bc -l 2>/dev/null || echo 0) )); then
                best_ping="$ping_time"
                best_server="$ip"
                best_host="$hostname"
                debug "New best server: $best_server ($best_ping ms)"
            fi
        else
            debug "Server $tested/$server_count unreachable: $ip ($hostname)"
        fi
    done <<< "$servers_data"

    if [ -z "$best_server" ]; then
        error "None of the $tested servers answers in region: $region"
        return 1
    fi

    BEST_SERVER="$best_server"
    BEST_HOST="$best_host"
    BEST_PING="$best_ping"

    return 0
}

#=============================================================================
# Generate WireGuard Keys
#=============================================================================

generate_wg_keys() {
    PRIVATE_KEY=$(wg genkey)
    PUBLIC_KEY=$(wg pubkey <<< "$PRIVATE_KEY")

    if [ -z "$PRIVATE_KEY" ] || [ -z "$PUBLIC_KEY" ]; then
        error "Failed to generate WireGuard keys"
        return 1
    fi
}

#=============================================================================
# Register Key with PIA
#=============================================================================

# Reads the server's answer. Every value must look right, because it is written
# to a file that wg-quick reads as root. No DNS server would mean DNS leaks.
parse_registration() {
    local response="$1"

    if [ "$(jq -r '.status // empty' <<< "$response" 2>/dev/null)" != "OK" ]; then
        return 1
    fi

    SERVER_KEY=$(jq -r '.server_key // empty' <<< "$response")
    SERVER_PORT=$(jq -r '.server_port // empty' <<< "$response")
    PEER_IP=$(jq -r '.peer_ip // empty' <<< "$response")
    DNS_SERVERS=$(jq -r '.dns_servers // [] | join(", ")' <<< "$response")

    [[ "$SERVER_KEY" =~ ^[A-Za-z0-9+/]{43}=$ ]] &&
        [[ "$SERVER_PORT" =~ ^[0-9]+$ ]] &&
        [[ "$PEER_IP" =~ ^[0-9.]+$ ]] &&
        [[ "$DNS_SERVERS" =~ ^[0-9.]+(, [0-9.]+)*$ ]]
}

register_key() {
    local host="$1"
    local server="$2"
    local pubkey="$3"
    local attempt response curl_exit

    for ((attempt = 1; attempt <= MAX_RETRIES; attempt++)); do
        # The certificate must be signed by PIA's own CA for this host name
        response=$(curl -sf -G -K - \
            --max-time 30 \
            --connect-to "$host::$server:" \
            --cacert "$CA_CERT" \
            --data-urlencode "pubkey=$pubkey" \
            "https://$host:1337/addKey" <<EOF
data-urlencode = "pt=$(curl_escape "$TOKEN")"
EOF
        )
        curl_exit=$?

        if [ $curl_exit -ne 0 ]; then
            case $curl_exit in
                7)  warn "Failed to connect to $host ($server:1337)" ;;
                28) warn "Timeout: $host ($server:1337)" ;;
                35|51|60) warn "TLS check failed: $host ($server)" ;;
                *)  warn "Key registration failed at $host ($server), curl error $curl_exit" ;;
            esac
        elif parse_registration "$response"; then
            return 0
        else
            warn "Unusable answer from $host ($server): $(jq -r '.message // .status // empty' <<< "$response" 2>/dev/null)"
        fi

        if [ "$attempt" -lt "$MAX_RETRIES" ]; then
            sleep "$RETRY_DELAY"
        fi
    done

    error "Failed to register the key at $host after $MAX_RETRIES attempts"
    return 1
}

#=============================================================================
# Generate Configuration File
#=============================================================================

generate_config() {
    local region="$1"
    local hostname="$2"
    local ping="$3"
    local server_ip="$4"

    local safe_hostname
    safe_hostname=$(sanitize_filename "$hostname")

    local ping_int
    ping_int=$(printf "%.0f" "$ping")

    local config_file="$OUTPUT_DIR/pia-${region}-${safe_hostname}-${ping_int}ms.conf"

    mkdir -p "$(dirname "$config_file")"

    local temp_file="${config_file}.tmp.$$"

    if ! cat > "$temp_file" <<EOF
# PIA WireGuard Configuration
# Region: $region
# Server: $hostname ($server_ip)
# Ping: ${ping_int}ms
# Generated: $(date -u '+%Y-%m-%d %H:%M:%S UTC')

[Interface]
PrivateKey = $PRIVATE_KEY
Address = $PEER_IP/32
DNS = $DNS_SERVERS

[Peer]
PublicKey = $SERVER_KEY
Endpoint = $server_ip:$SERVER_PORT
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 25
EOF
    then
        error "Failed to write $temp_file"
        rm -f "$temp_file"
        return 1
    fi

    # Complete file or no file
    if ! mv "$temp_file" "$config_file"; then
        error "Failed to create config file: $config_file"
        return 1
    fi
    info "$region: $hostname ($server_ip), ${ping_int}ms -> $(basename "$config_file")"
}

#=============================================================================
# Process Single Region
#=============================================================================

process_region() {
    local region="$1"

    find_best_server "$region" || return 1
    generate_wg_keys || return 1
    register_key "$BEST_HOST" "$BEST_SERVER" "$PUBLIC_KEY" || return 1
    generate_config "$region" "$BEST_HOST" "$BEST_PING" "$BEST_SERVER" || return 1
    unset PRIVATE_KEY PUBLIC_KEY SERVER_KEY
}

#=============================================================================
# Main Execution
#=============================================================================

main() {
    load_credentials || exit 1
    load_regions || exit 1
    authenticate || exit 1
    unset PIA_USER PIA_PASS
    fetch_server_list || exit 1

    local failed_regions=()
    local region
    for region in "${REGION_IDS[@]}"; do
        process_region "$region" || failed_regions+=("$region")
    done

    local total=${#REGION_IDS[@]}
    local failed=${#failed_regions[@]}
    if [ "$failed" -eq 0 ]; then
        info "Generated $total of $total regions"
    elif [ "$failed" -lt "$total" ]; then
        warn "Generated $((total - failed)) of $total regions, failed: ${failed_regions[*]}"
    else
        error "All regions failed: ${failed_regions[*]}"
        exit 1
    fi
}

main "$@"
