#!/bin/sh
set -eu
set -f

LABEL="com.paladin.hermes-ocr"
APP_DIR="$HOME/Library/Application Support/Paladin OCR"
LAUNCH_DIR="$HOME/Library/LaunchAgents"
PLIST="$LAUNCH_DIR/$LABEL.plist"
LOG="$HOME/Library/Logs/paladin-ocr.log"
BIN="$APP_DIR/PaladinOCR"
SOURCE_ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
TAILSCALE="${MANA_TAILSCALE_CLI:-/Applications/Tailscale.app/Contents/MacOS/Tailscale}"
DEFAULT_PORT=8765

usage() {
    printf 'Usage: %s {install|verify|uninstall} [--bind TAILSCALE_IPV4] [--port PORT]\n' "$0" >&2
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
    while [ "$#" -gt 0 ]; do
        case $1 in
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
    BIND=$(resolve_tailscale_ip)
    validate_ipv4 "$BIND" || {
        echo "Refusing non-Tailscale bind address: $BIND" >&2
        exit 1
    }

    cd "$SOURCE_ROOT"
    swift build -c release --product PaladinOCR
    built="$SOURCE_ROOT/.build/release/PaladinOCR"
    [ -x "$built" ] || {
        echo "Release binary was not produced" >&2
        exit 1
    }

    mkdir -p "$APP_DIR" "$LAUNCH_DIR" "$HOME/Library/Logs"
    if [ -x "$BIN" ] && ! cmp -s "$built" "$BIN"; then
        backup="$APP_DIR/PaladinOCR.backup.$(date '+%Y%m%dT%H%M%S')"
        cp -p "$BIN" "$backup"
        echo "Preserved previous binary at $backup"
    fi
    candidate="$APP_DIR/.PaladinOCR.new.$$"
    plist_candidate="$LAUNCH_DIR/.$LABEL.plist.new.$$"
    trap 'rm -f "$candidate" "$plist_candidate"' EXIT HUP INT TERM
    cp -p "$built" "$candidate"
    chmod 0755 "$candidate"
    mv -f "$candidate" "$BIN"
    write_plist "$plist_candidate"
    /usr/bin/plutil -lint "$plist_candidate" >/dev/null
    mv -f "$plist_candidate" "$PLIST"
    trap - EXIT HUP INT TERM

    uid=$(id -u)
    launchctl bootout "gui/$uid/$LABEL" 2>/dev/null || true
    launchctl bootstrap "gui/$uid" "$PLIST"
    echo "Installed $LABEL at $BIND:$PORT"
    verify_service
}

verify_service() {
    BIND=$(resolve_tailscale_ip)
    validate_ipv4 "$BIND" || {
        echo "Refusing non-Tailscale bind address: $BIND" >&2
        exit 1
    }
    [ -x "$BIN" ] || { echo "Installed binary is missing: $BIN" >&2; exit 1; }
    [ -f "$PLIST" ] || { echo "LaunchAgent plist is missing: $PLIST" >&2; exit 1; }
    /usr/bin/plutil -lint "$PLIST" >/dev/null
    /usr/libexec/PlistBuddy -c "Print :ProgramArguments:0" "$PLIST" | grep -Fx "$BIN" >/dev/null
    /usr/libexec/PlistBuddy -c "Print :ProgramArguments:2" "$PLIST" | grep -Fx "$BIND" >/dev/null
    /usr/libexec/PlistBuddy -c "Print :ProgramArguments:4" "$PLIST" | grep -Fx "$PORT" >/dev/null

    uid=$(id -u)
    pid=
    attempt=0
    while [ "$attempt" -lt 50 ]; do
        service=$(launchctl print "gui/$uid/$LABEL" 2>/dev/null || true)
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
    launchctl bootout "gui/$uid/$LABEL" 2>/dev/null || true
    rm -f "$PLIST" "$BIN"
    echo "Uninstalled $LABEL; logs and preserved PaladinOCR.backup.* files remain"
}

[ "$#" -ge 1 ] || { usage; exit 2; }
command=$1
shift
read_options "$@"
case $command in
    install) install_service ;;
    verify) verify_service ;;
    uninstall) uninstall_service ;;
    *) usage; exit 2 ;;
esac
