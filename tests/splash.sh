#!/bin/bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/mana-splash-tests.XXXXXX")"
trap 'rm -rf "$SANDBOX"' EXIT
export HOME="$SANDBOX/home"
mkdir -p "$HOME/.local/state/mana/apps" \
    "$HOME/.local/share/mana/splash/qwen4/model" \
    "$HOME/.local/share/mana/splash/qwen4/draft" \
    "$HOME/.omlx" "$SANDBOX/bin"

cat > "$HOME/.omlx/settings.json" <<'JSON'
{"auth":{"api_key":"fixture-splash-key"}}
JSON
chmod 600 "$HOME/.omlx/settings.json"
cat > "$HOME/.local/state/mana/apps/splash.json" <<'JSON'
{"install":true,"launchAtBoot":true,"maxContext":262144,"maxMemory":"48G"}
JSON

cat > "$SANDBOX/tailscale" <<'SH'
#!/bin/sh
case "$1 $2" in
    'status --json')
        printf '{"Self":{"DNSName":"example-host.example.ts.net.","HostName":"example-host","TailscaleIPs":["%s","fd7a:115c:a1e0::cafe:17"]},"MagicDNSSuffix":"example.ts.net"}\n' \
            "${MANA_TEST_TAILSCALE_IP:-100.64.0.23}"
        ;;
    *) exit 2 ;;
esac
SH
cat > "$SANDBOX/bin/lsof" <<'SH'
#!/bin/sh
if [ "${MANA_TEST_LISTENER:-0}" = 1 ]; then
    printf '%s\n' "${MANA_TEST_LISTENER_PID:-999}"
fi
exit 0
SH
cat > "$SANDBOX/bin/launchctl" <<'SH'
#!/bin/sh
case "$1" in
    bootstrap|kickstart)
        if [ "${MANA_TEST_START_FAIL:-0}" = 1 ]; then
            printf 'mock launch failure\n' >&2
            exit 4
        fi
        [ -z "${MANA_TEST_LAUNCH_STATE:-}" ] || touch "$MANA_TEST_LAUNCH_STATE"
        exit 0
        ;;
    bootout)
        if [ "${MANA_TEST_BOOTOUT_FAIL:-0}" = 1 ]; then
            printf 'mock bootout failure\n' >&2
            exit 3
        fi
        [ -z "${MANA_TEST_LAUNCH_STATE:-}" ] || rm -f "$MANA_TEST_LAUNCH_STATE"
        exit 0
        ;;
esac
if [ -n "${MANA_TEST_LAUNCH_STATE:-}" ] && [ -e "$MANA_TEST_LAUNCH_STATE" ]; then
    printf '    pid = %s\n' "${MANA_TEST_MANAGED_PID:-999}"
    exit 0
fi
if [ "${MANA_TEST_STATELESS_PRINT:-0}" = 1 ] \
        && [ "${MANA_TEST_MANAGED_PID:-0}" != 0 ]; then
    printf '    pid = %s\n' "$MANA_TEST_MANAGED_PID"
    exit 0
fi
exit 1
SH
cat > "$SANDBOX/bin/curl" <<'SH'
#!/bin/sh
input="$(cat)"
case "$input" in *'Authorization: Bearer fixture-splash-key'*) ;; *) exit 21 ;; esac
case " $* " in
    *' http://100.64.0.23:8000/v1/models '*) ;;
    *) exit 22 ;;
esac
case " $* " in
    *'Host: example-host.example.ts.net'*) ;;
    *) exit 23 ;;
esac
printf '200'
SH
cat > "$SANDBOX/splash" <<'SH'
#!/bin/sh
[ "$#" -ge 1 ] && [ "$1" = serve ] || exit 10
[ "$SPLASH_API_KEY" = fixture-splash-key ] || exit 11
for argument in "$@"; do
    [ "$argument" != --api-key ] || exit 12
done
joined=" $* "
for fragment in \
    ' --host 100.64.0.23 ' \
    ' --allowed-host example-host ' \
    ' --allowed-host example-host.example.ts.net ' \
    ' --served-model-name Qwen4-35B-A3B-oQ6e-mtp ' \
    ' --announce-served-name ' \
    ' --max-context 262144 ' \
    ' --max-memory 48G ' \
    ' --offline ' \
    ' --kv-format int8 ' \
    ' --cached-states exact ' \
    ' --max-concurrent-requests 1 '; do
    case "$joined" in *"$fragment"*) ;; *) exit 13 ;; esac
done
for argument in "$@"; do
    [ "$argument" != --no-webui ] || exit 14
done
case " $* " in
    *' --sampling-default '*|*' --reasoning-effort '*|*' --default-reasoning-effort '*) exit 15 ;;
esac
printf 'PASS Splash fixture launch uses env auth and Tailscale-only flags\n'
SH
chmod +x "$SANDBOX/tailscale" "$SANDBOX/bin/lsof" \
    "$SANDBOX/bin/launchctl" "$SANDBOX/bin/curl" "$SANDBOX/splash"

export PATH="$SANDBOX/bin:$PATH"
export MANA_TAILSCALE_CLI="$SANDBOX/tailscale"
export MANA_SPLASH_BIN="$SANDBOX/splash"
mkdir -p "$HOME/Library/LaunchAgents"
touch "$HOME/Library/LaunchAgents/org.nix-community.home.mana-splash.plist"

"$REPO_DIR/libexec/mana/splash" serve

endpoint_output="$("$REPO_DIR/libexec/mana/splash" endpoint 2>"$SANDBOX/endpoint-config")"
[ "$endpoint_output" = 'http://example-host.example.ts.net:8000/' ]
grep -q 'bind=100.64.0.23 allowed-host=example-host,example-host.example.ts.net' "$SANDBOX/endpoint-config"
printf 'PASS Splash endpoint derives exact native MagicDNS configuration\n'

if "$REPO_DIR/libexec/mana/splash" status >"$SANDBOX/output" 2>&1; then
    printf 'FAIL Splash status accepted no listener\n' >&2
    exit 1
fi
grep -q 'nothing is listening on :8000' "$SANDBOX/output"
printf 'PASS Splash status reports no listener under errexit\n'

MANA_TEST_LISTENER=1 MANA_TEST_MANAGED_PID=999 MANA_TEST_STATELESS_PRINT=1 \
    "$REPO_DIR/libexec/mana/splash" status >"$SANDBOX/output"
grep -q 'HTTP 200' "$SANDBOX/output"
if MANA_TEST_LISTENER=1 MANA_TEST_MANAGED_PID=888 MANA_TEST_STATELESS_PRINT=1 \
        "$REPO_DIR/libexec/mana/splash" status >"$SANDBOX/output" 2>&1; then
    printf 'FAIL Splash accepted a manually owned listener\n' >&2
    exit 1
fi
grep -q 'not owned by the Splash LaunchAgent' "$SANDBOX/output"
printf 'PASS Splash status requires LaunchAgent listener ownership\n'

launch_state="$SANDBOX/launch-state"
if MANA_TEST_LAUNCH_STATE="$launch_state" MANA_TEST_LISTENER=1 \
        MANA_TEST_MANAGED_PID=888 MANA_SPLASH_START_WAIT=1 MANA_SPLASH_START_SLEEP=0 \
        "$REPO_DIR/libexec/mana/splash" start >"$SANDBOX/output" 2>&1; then
    printf 'FAIL Splash start accepted a foreign listener\n' >&2
    exit 1
fi
grep -q 'not owned by the Splash LaunchAgent' "$SANDBOX/output"
grep -q 'did not become owned and authenticated-healthy' "$SANDBOX/output"
rm -f "$launch_state"
printf 'PASS Splash start verifies owned authenticated health\n'

if MANA_TEST_START_FAIL=1 "$REPO_DIR/libexec/mana/splash" start \
        >"$SANDBOX/output" 2>&1; then
    printf 'FAIL Splash hid launchctl startup failure\n' >&2
    exit 1
fi
grep -q 'mock launch failure' "$SANDBOX/output"
printf 'PASS Splash start surfaces launchctl failure\n'

MANA_TEST_LISTENER=1 MANA_TEST_LAUNCH_STATE="$launch_state" \
MANA_TEST_MANAGED_PID=999 MANA_SPLASH_START_WAIT=1 MANA_SPLASH_START_SLEEP=0 \
    "$REPO_DIR/libexec/mana/splash" start >"$SANDBOX/output"
grep -q 'Splash LaunchAgent is healthy' "$SANDBOX/output"
rm -f "$launch_state"
printf 'PASS Splash start waits for successful managed health\n'

touch "$launch_state"
MANA_TEST_LAUNCH_STATE="$launch_state" \
    "$REPO_DIR/libexec/mana/splash" stop >"$SANDBOX/output"
grep -q 'Splash LaunchAgent stopped' "$SANDBOX/output"
[ ! -e "$launch_state" ]
"$REPO_DIR/libexec/mana/splash" stop >"$SANDBOX/output"
grep -q 'already stopped' "$SANDBOX/output"
printf 'PASS Splash stop verifies state and remains idempotent\n'

touch "$launch_state"
if MANA_TEST_LAUNCH_STATE="$launch_state" MANA_TEST_BOOTOUT_FAIL=1 \
        "$REPO_DIR/libexec/mana/splash" stop >"$SANDBOX/output" 2>&1; then
    printf 'FAIL Splash hid a launchctl bootout failure\n' >&2
    exit 1
fi
grep -q 'Failed to stop Splash LaunchAgent: mock bootout failure' "$SANDBOX/output"
printf 'PASS Splash stop reports unexpected launchctl failures\n'

printf '%s\n' '{"auth":{}}' > "$HOME/.omlx/settings.json"
if "$REPO_DIR/libexec/mana/splash" serve >"$SANDBOX/output" 2>&1; then
    printf 'FAIL Splash started without authentication\n' >&2
    exit 1
fi
grep -q 'nonempty oMLX auth.api_key' "$SANDBOX/output"
printf 'PASS Splash refuses missing environment auth\n'
printf '%s\n' '{"auth":{"api_key":"fixture-splash-key"}}' > "$HOME/.omlx/settings.json"

export MANA_TEST_LISTENER=1
if "$REPO_DIR/libexec/mana/splash" serve >"$SANDBOX/output" 2>&1; then
    printf 'FAIL Splash started with an existing listener\n' >&2
    exit 1
fi
grep -q 'refusing to start a second inference backend' "$SANDBOX/output"
printf 'PASS Splash refuses a port 8000 conflict\n'
unset MANA_TEST_LISTENER

export MANA_TEST_TAILSCALE_IP=127.0.0.1
if "$REPO_DIR/libexec/mana/splash" serve >"$SANDBOX/output" 2>&1; then
    printf 'FAIL Splash started outside the Tailscale range\n' >&2
    exit 1
fi
grep -q 'non-100.64.0.0/10 address' "$SANDBOX/output"
printf 'PASS Splash refuses an unsafe bind\n'
