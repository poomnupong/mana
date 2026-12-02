#!/bin/sh
set -eu
set -f

LABEL="org.nix-community.home.mana-encode-worker"
LAUNCH_DIR="$HOME/Library/LaunchAgents"
PLIST="$LAUNCH_DIR/$LABEL.plist"
STATE_DIR="$HOME/.local/state/mana/companions/encode-worker"
CONFIG="$STATE_DIR/config.json"
TOKEN="$HOME/.config/mana/encode-worker.token"
LOG="$HOME/Library/Logs/mana-encode-worker.log"

usage() {
    printf 'Usage: %s {prepare|install|verify|uninstall} [--package NIX_STORE_PATH]\n' "$0" >&2
}

read_options() {
    PACKAGE=
    while [ "$#" -gt 0 ]; do
        case $1 in
            --package)
                [ "$#" -ge 2 ] || { usage; exit 2; }
                PACKAGE=$2
                shift 2
                ;;
            *)
                usage
                exit 2
                ;;
        esac
    done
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
    BIN="$PACKAGE/bin/mana-encode-worker"
    [ -x "$BIN" ] || {
        echo "Encode worker package is missing $BIN" >&2
        exit 1
    }
}

verify_registration() {
    [ -f "$TOKEN" ] || {
        echo "Encode worker token is missing; run: mana encode-worker register" >&2
        exit 1
    }
    mode=$(/usr/bin/stat -f '%Lp' "$TOKEN")
    [ "$mode" = 600 ] || {
        echo "Encode worker token mode must be 0600: $TOKEN" >&2
        exit 1
    }
    [ -r "$CONFIG" ] || {
        echo "Encode worker config is missing; run: mana encode-worker register" >&2
        exit 1
    }
    /usr/bin/python3 -c '
import json, sys
config = json.load(open(sys.argv[1], encoding="utf-8"))
assert config.get("hub_url", "").startswith(("http://", "https://"))
assert config.get("worker_id")
assert config.get("scratch_dir")
' "$CONFIG"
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
    <string>run</string>
    <string>--token-file</string><string>$TOKEN</string>
    <string>--config-file</string><string>$CONFIG</string>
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
    verify_registration
    mkdir -p "$LAUNCH_DIR" "$HOME/Library/Logs" "$STATE_DIR" \
        "$HOME/.cache/mana/encode-worker"
    chmod 700 "$STATE_DIR" "$HOME/.cache/mana/encode-worker"
    candidate="$LAUNCH_DIR/.$LABEL.plist.new.$$"
    trap 'rm -f "$candidate"' EXIT HUP INT TERM
    write_plist "$candidate"
    /usr/bin/plutil -lint "$candidate" >/dev/null
    mv -f "$candidate" "$PLIST"
    trap - EXIT HUP INT TERM

    uid=$(id -u)
    if launchctl print "gui/$uid/$LABEL" >/dev/null 2>&1; then
        launchctl bootout "gui/$uid/$LABEL"
    fi
    launchctl bootstrap "gui/$uid" "$PLIST"
    echo "Installed $LABEL"
    verify_service
}

verify_service() {
    prepare_package
    verify_registration
    [ -e "$PLIST" ] || {
        echo "LaunchAgent plist is missing" >&2
        exit 1
    }
    /usr/bin/plutil -lint "$PLIST" >/dev/null
    program=$(/usr/libexec/PlistBuddy -c "Print :ProgramArguments:0" "$PLIST")
    [ -x "$program" ] || {
        echo "Installed worker program is missing: $program" >&2
        exit 1
    }
    uid=$(id -u)
    domain="gui/$uid/$LABEL"
    attempt=0
    pid=
    while [ "$attempt" -lt 50 ]; do
        service=$(launchctl print "$domain" 2>/dev/null || true)
        pid=$(printf '%s\n' "$service" | awk -F'= ' '/^[[:space:]]*pid =/{print $2; exit}')
        [ -n "$pid" ] && break
        attempt=$((attempt + 1))
        sleep 0.1
    done
    [ -n "$pid" ] || {
        echo "Encode worker LaunchAgent has no process" >&2
        exit 1
    }
    echo "Verified $LABEL: pid $pid"
}

uninstall_service() {
    uid=$(id -u)
    if launchctl print "gui/$uid/$LABEL" >/dev/null 2>&1; then
        launchctl bootout "gui/$uid/$LABEL"
    fi
    rm -f "$PLIST"
    echo "Uninstalled $LABEL; token, config, scratch and logs remain"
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
