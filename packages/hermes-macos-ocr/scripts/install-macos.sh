#!/bin/sh
set -eu
set -f

LABEL="org.nix-community.home.mana-hermes-ocr"
LEGACY_LABEL="com.paladin.hermes-ocr"
APP_DIR="$HOME/Library/Application Support/Paladin OCR"
LAUNCH_DIR="$HOME/Library/LaunchAgents"
PLIST="$LAUNCH_DIR/$LABEL.plist"
LEGACY_PLIST="$LAUNCH_DIR/$LEGACY_LABEL.plist"
LOG="$HOME/Library/Logs/paladin-ocr.log"
LEGACY_BIN="$APP_DIR/PaladinOCR"
TAILSCALE="${MANA_TAILSCALE_CLI:-/Applications/Tailscale.app/Contents/MacOS/Tailscale}"
DEFAULT_PORT=8765

usage() {
    printf 'Usage: %s {prepare|install|verify|uninstall} [--package NIX_STORE_PATH] [--bind TAILSCALE_IPV4] [--port PORT]\n' "$0" >&2
}

resolve_tailscale_ip() {
    if [ -n "${BIND:-}" ]; then
        printf '%s\n' "$BIND"
        return
    fi
    if [ ! -x "$TAILSCALE" ]; then
        echo "Tailscale CLI not found at $TAILSCALE" >&2
        exit 1
    fi
    "$TAILSCALE" ip -4 | sed -n '1p'
}

validate_ipv4() {
    ip=$1
    first=
    second=
    old_ifs=$IFS
    IFS=.
    set -- $ip
    IFS=$old_ifs
    [ "$#" -eq 4 ] || return 1
    for octet do
        case $octet in
            ''|*[!0-9]*) return 1 ;;
        esac
        [ "$octet" -le 255 ] || return 1
    done
    first=$1
    second=$2
    [ "$first" -eq 100 ] && [ "$second" -ge 64 ] && [ "$second" -le 127 ]
}

read_options() {
    BIND=
    PORT=$DEFAULT_PORT
    PACKAGE=
    while [ "$#" -gt 0 ]; do
        case $1 in
            --package)
                [ "$#" -ge 2 ] || { usage; exit 2; }
                PACKAGE=$2
                shift 2
                ;;
            --bind)
                [ "$#" -ge 2 ] || { usage; exit 2; }
                BIND=$2
                shift 2
                ;;
            --port)
                [ "$#" -ge 2 ] || { usage; exit 2; }
                PORT=$2
                shift 2
                ;;
            *)
                usage
                exit 2
                ;;
        esac
    done
    case $PORT in
        ''|*[!0-9]*) echo "port must be decimal" >&2; exit 2 ;;
    esac
    [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || {
        echo "port must be between 1 and 65535" >&2
        exit 2
    }
}

prepare_package() {
    [ -n "$PACKAGE" ] || {
        echo "--package is required" >&2
        exit 2
    }
    case "$PACKAGE" in
        /nix/store/*) ;;
        *) echo "Package must be a Nix store path: $PACKAGE" >&2; exit 2 ;;
    esac
    BIN="$PACKAGE/bin/PaladinOCR"
    [ -x "$BIN" ] || {
        echo "Hermes OCR package is missing $BIN" >&2
        exit 1
    }
}

write_plist() {
    destination=$1
    cat >"$destination" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$BIN</string>
    <string>--bind</string><string>$BIND</string>
    <string>--port</string><string>$PORT</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
EOF
}

install_service() {
    prepare_package
    BIND=$(resolve_tailscale_ip)
    validate_ipv4 "$BIND" || {
        echo "Refusing non-Tailscale bind address: $BIND" >&2
        exit 1
    }

    mkdir -p "$LAUNCH_DIR" "$HOME/Library/Logs"
    plist_candidate="$LAUNCH_DIR/.$LABEL.plist.new.$$"
    trap 'rm -f "$plist_candidate"' EXIT HUP INT TERM
    write_plist "$plist_candidate"
    /usr/bin/plutil -lint "$plist_candidate" >/dev/null
    mv -f "$plist_candidate" "$PLIST"
    trap - EXIT HUP INT TERM

    uid=$(id -u)
    for label in "$LABEL" "$LEGACY_LABEL"; do
        if launchctl print "gui/$uid/$label" >/dev/null 2>&1; then
            launchctl bootout "gui/$uid/$label"
        fi
    done
    launchctl bootstrap "gui/$uid" "$PLIST"
    echo "Installed $LABEL at $BIND:$PORT"
    verify_service
    rm -f "$LEGACY_PLIST"
}

verify_service() {
    BIND=$(resolve_tailscale_ip)
    validate_ipv4 "$BIND" || {
        echo "Refusing non-Tailscale bind address: $BIND" >&2
        exit 1
    }
    active_plist=$PLIST
    [ -e "$active_plist" ] || active_plist=$LEGACY_PLIST
    [ -e "$active_plist" ] || { echo "LaunchAgent plist is missing" >&2; exit 1; }
    /usr/bin/plutil -lint "$active_plist" >/dev/null
    program=$(/usr/libexec/PlistBuddy -c "Print :ProgramArguments:0" "$active_plist")
    [ -x "$program" ] || { echo "Installed program is missing: $program" >&2; exit 1; }

    uid=$(id -u)
    domain="gui/$uid/$LABEL"
    launchctl print "$domain" >/dev/null 2>&1 || domain="gui/$uid/$LEGACY_LABEL"
    pid=
    attempt=0
    while [ "$attempt" -lt 50 ]; do
        service=$(launchctl print "$domain" 2>/dev/null || true)
        pid=$(printf '%s\n' "$service" | awk -F'= ' '/^[[:space:]]*pid =/{print $2; exit}')
        [ -n "$pid" ] && break
        attempt=$((attempt + 1))
        sleep 0.1
    done
    [ -n "$pid" ] || { echo "LaunchAgent has no process" >&2; exit 1; }
    sockets=$(/usr/sbin/lsof -Pan -p "$pid" -iTCP -sTCP:LISTEN 2>/dev/null || true)
    listener_count=$(printf '%s\n' "$sockets" | grep -c ' (LISTEN)$' || true)
    [ "$listener_count" -eq 1 ] || {
        echo "Expected exactly one TCP listener, found $listener_count" >&2
        exit 1
    }
    printf '%s\n' "$sockets" | grep -F "$BIND:$PORT (LISTEN)" >/dev/null || {
        echo "Process is not bound exactly to $BIND:$PORT" >&2
        exit 1
    }

    health=
    attempt=0
    while [ "$attempt" -lt 25 ]; do
        health=$(curl --noproxy '*' --fail --silent --max-time 2 \
            "http://$BIND:$PORT/health" 2>/dev/null || true)
        [ "$health" = '{"status":"ok"}' ] && break
        attempt=$((attempt + 1))
        sleep 0.2
    done
    [ "$health" = '{"status":"ok"}' ] || {
        echo "Unexpected health response: $health" >&2
        exit 1
    }
    echo "Verified $LABEL: $BIND:$PORT, pid $pid, health $health"
}

uninstall_service() {
    uid=$(id -u)
    for label in "$LABEL" "$LEGACY_LABEL"; do
        if launchctl print "gui/$uid/$label" >/dev/null 2>&1; then
            launchctl bootout "gui/$uid/$label"
        fi
    done
    rm -f "$PLIST" "$LEGACY_PLIST" "$LEGACY_BIN"
    echo "Uninstalled $LABEL; the Nix package, logs and preserved PaladinOCR.backup.* files remain"
}

[ "$#" -ge 1 ] || { usage; exit 2; }
command=$1
shift
read_options "$@"
case $command in
    prepare) prepare_package ;;
    install) install_service ;;
    verify) verify_service ;;
    uninstall) uninstall_service ;;
    *) usage; exit 2 ;;
esac
