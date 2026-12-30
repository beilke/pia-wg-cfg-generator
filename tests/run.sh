#!/bin/bash
# Tests with a fake PIA and UniFi (tests/bin). They need no network and no account.
# shellcheck disable=SC2034

TESTS="$(cd "$(dirname "$0")" && pwd)"
SOURCE="$(dirname "$TESTS")"
export TESTS
passed=0
failed=0

# check "what must be true" command...
check() {
    local name="$1"
    shift
    if "$@"; then
        passed=$((passed + 1))
    else
        failed=$((failed + 1))
        echo "FAILED: $name"
    fi
}
not() { ! "$@"; }
count() { [ "$(find "$APP_DIR/out" -name 'pia-*.conf' | wc -l)" -eq "$1" ]; }

# A fresh copy of the app, started by the real entrypoint (crond and crontab are fakes)
PASSWORD="a b\$(touch \$T/hacked)\`id\`'\"\\;&@"
setup() {
    unset FAKE_LOGIN FAKE_BAD_HOST FAKE_ADDKEY
    T="$(mktemp -d)"
    APP_DIR="$T/app"
    LOG_DIR="$T/logs"
    mkdir -p "$APP_DIR" "$T/bin"
    cp "$SOURCE"/*.sh "$APP_DIR"
    cp -R "$SOURCE/ca" "$APP_DIR"
    cp "$TESTS"/bin/* "$T/bin"
    printf '#!/bin/sh\ncat > "$T/crontab"\n' > "$T/bin/crontab"
    printf '#!/bin/sh\nenv > "$T/crond-env"\n' > "$T/bin/crond"
    chmod +x "$T"/bin/* "$APP_DIR"/*.sh
    [ -n "$REAL_PATH" ] || REAL_PATH="$PATH"
    PATH="$T/bin:$REAL_PATH"
    export T APP_DIR LOG_DIR PATH RETRY_DELAY=0 RATE_LIMIT_WAIT=0 DEBUG=1
}
start() {
    env PIA_USER=p0000000 PIA_PASS="$PASSWORD" CONFIG_DIR="$APP_DIR/out" UPDATE_INTERVAL='0 0 * * *' \
        REGIONS="${REGIONS_SET-uk, uk-london}" PUSH_TO_UNIFI=1 UNIFI_URL=https://unifi.test \
        UNIFI_USER=admin UNIFI_PASS="$PASSWORD" UNIFI_REGION_MAP='uk=VPN UK,uk-london=VPN London' \
        "$APP_DIR/docker-entrypoint.sh" > "$T/output" 2>&1
}
again() { "$APP_DIR/cron-wrapper.sh" > "$T/output" 2>&1; }

echo "== normal run"
setup
start
conf="$APP_DIR/out/pia-uk-uk-fast-20ms.conf"
check "one config per region" count 2
check "fastest server chosen" test -f "$conf"
check "config readable by the owner only" test "$(stat -c %a "$conf")" = 600
check "DNS servers of PIA in the config" grep -qx 'DNS = 10.0.0.243, 10.0.0.242' "$conf"
check "all traffic goes through the tunnel" grep -qx 'AllowedIPs = 0.0.0.0/0, ::/0' "$conf"
check "endpoint" grep -qx 'Endpoint = 192.0.2.20:1337' "$conf"
check "credentials file 600" test "$(stat -c %a "$APP_DIR/credentials.properties")" = 600
check "settings file 600" test "$(stat -c %a "$APP_DIR/settings.env")" = 600
check "cron installed" grep -qF "0 0 * * * $APP_DIR/cron-wrapper.sh" "$T/crontab"
check "no private keys left behind" not test -e "$APP_DIR/new-configs"

echo "== secrets"
key="$(sed -n 's/^PrivateKey = //p' "$conf")"
check "password reaches PIA unchanged" grep -qF 'form-string = "password=a b$(touch $T/hacked)`id`'"'"'\"\\;&@"' "$T/curl-stdin"
check "password reaches UniFi unchanged" grep -qF "$(jq -n --arg p "$PASSWORD" '$p')" "$T/curl-stdin"
for secret in "$PASSWORD" SECRETTOKEN "$key"; do
    check "secret not in curl's arguments" not grep -qF -- "$secret" "$T/curl-args"
    check "secret not in the logs, even with DEBUG" not grep -rqF -- "$secret" "$LOG_DIR" "$T/output"
    check "secret not in crond's environment" not grep -qF -- "$secret" "$T/crond-env"
done
check "PIA's own CA is used" grep -qx './ca/ca.rsa.4096.crt' "$T/curl-args"

echo "== UniFi"
check "existing network updated" grep -q 'PUT .*/id-uk$' "$T/unifi-writes"
check "missing network created" grep -q '^POST ' "$T/unifi-writes"
check "right config for region uk" grep -q '"wireguard_client_configuration_filename": "pia-uk-uk-fast-20ms.conf"' "$T/curl-stdin"

echo "== scheduled run"
touch "$APP_DIR/out/my-own.conf"
again
check "still one config per region" count 2
check "password is not run as a command" not test -e "$T/hacked"
check "foreign files are not deleted" test -f "$APP_DIR/out/my-own.conf"
check "new key" not grep -qF "$key" "$conf"

echo "== failures keep the old configs"
before="$(cat "$APP_DIR"/out/pia-*.conf)"
rm "$T/logins" "$T/unifi-writes"
FAKE_LOGIN=401 again
check "wrong password: exit code" test $? -ne 0
check "wrong password: configs untouched" test "$before" = "$(cat "$APP_DIR"/out/pia-*.conf)"
check "wrong password: only one try" test "$(wc -l < "$T/logins")" -eq 1
check "wrong password: nothing pushed" not test -e "$T/unifi-writes"
for answer in '{"status":"ERROR"}' 'html' \
    '{"status":"OK","server_key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","server_port":1337,"peer_ip":"10.1.2.3"}' \
    '{"status":"OK","server_key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","server_port":1337,"peer_ip":"10.1.2.3\nPostUp = id","dns_servers":["10.0.0.243"]}'; do
    FAKE_ADDKEY="$answer" again
    check "bad answer: configs untouched ($answer)" test "$before" = "$(cat "$APP_DIR"/out/pia-*.conf)"
done
FAKE_BAD_HOST=london1 again
check "one region fails: exit code" test $? -eq 0
check "one region fails: its old config stays" grep -qF "$(cat "$APP_DIR"/out/pia-uk-london-*.conf | sed -n 's/^PrivateKey = //p')" <<< "$before"
check "one region fails: the other is new" not grep -qF "$(sed -n 's/^PrivateKey = //p' "$conf")" <<< "$before"
check "one region fails: only the other is pushed" test "$(cat "$T/unifi-writes")" = "$(grep id-uk "$T/unifi-writes")"

echo "== rate limit, overlap, removed region"
rm "$T/logins"
FAKE_LOGIN=429 again
check "rate limit: waits and tries again" test $? -eq 0
rm "$T/logins"
( flock 9; again ) 9> "$APP_DIR/update.lock"
check "second run at the same time is skipped" not test -e "$T/logins"
echo uk > "$APP_DIR/regions.properties"
again
check "config of a removed region is deleted" count 1

echo "== start without credentials"
setup
PIA_USER='' "$APP_DIR/docker-entrypoint.sh" > /dev/null 2>&1
check "stops" test $? -eq 1

echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
