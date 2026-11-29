#!/bin/sh
set -eu
set -f

IMMICH_VERSION="3.4.2"
IMMICH_COMMIT="b6b4b80df113656bfa4872cab31c7319e89438a9"
MODEL_REVISION="v2"
MODEL_CLIP_REVISION="8552324565fe68d87c85067f131dfa0711576de0"
MODEL_FACE_REVISION="20f4da7f3cf5f630a46e8971b95e09faaa2e474d"
MODEL_OCR_REVISION="6af87ddd44d5a7cda911b589641965fdcfc1cd44"
LABEL="com.paladin.immich-ml"
APP_DIR="$HOME/Library/Application Support/Paladin Immich ML"
SOURCE_DIR="$APP_DIR/source-$IMMICH_COMMIT"
CACHE_DIR="$HOME/Library/Caches/Paladin Immich ML"
LAUNCH_DIR="$HOME/Library/LaunchAgents"
PLIST="$LAUNCH_DIR/$LABEL.plist"
LAUNCHER="$APP_DIR/launch-machine-learning.sh"
LOG="$HOME/Library/Logs/paladin-immich-ml.log"
TAILSCALE="${MANA_TAILSCALE_CLI:-/Applications/Tailscale.app/Contents/MacOS/Tailscale}"
DEFAULT_PORT=3003

usage() {
    printf 'Usage: %s {install|verify|uninstall} [--bind TAILSCALE_IPV4] [--port PORT]\n' "$0" >&2
}

resolve_tailscale_ip() {
    if [ -n "$BIND" ]; then
        printf '%s\n' "$BIND"
        return
    fi
    [ -x "$TAILSCALE" ] || {
        echo "Tailscale CLI not found at $TAILSCALE" >&2
        exit 1
    }
    "$TAILSCALE" ip -4 | sed -n '1p'
}

validate_tailscale_ipv4() {
    # Tailscale IPv4 addresses are allocated from 100.64.0.0/10.
    ip=$1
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
    [ "$1" -eq 100 ] && [ "$2" -ge 64 ] && [ "$2" -le 127 ]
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

require_host() {
    [ "$(uname -s)" = "Darwin" ] || {
        echo "Immich CoreML offload requires macOS" >&2
        exit 1
    }
    [ "$(uname -m)" = "arm64" ] || {
        echo "Immich CoreML offload requires Apple Silicon (arm64)" >&2
        exit 1
    }
    major=$(sw_vers -productVersion | cut -d. -f1)
    [ "$major" -ge 14 ] || {
        echo "Immich 3.4.2's locked ONNX Runtime requires macOS 14 or newer" >&2
        exit 1
    }
}

require_tools() {
    for tool in git uv curl; do
        command -v "$tool" >/dev/null 2>&1 || {
            echo "$tool is required" >&2
            exit 1
        }
    done
}

verify_coreml() {
    (
        cd "$SOURCE_DIR/machine-learning"
        .venv/bin/python -c '
import importlib.metadata
import onnxruntime

providers = onnxruntime.get_available_providers()
assert "CoreMLExecutionProvider" in providers, providers
assert importlib.metadata.version("immich-ml") == "3.4.2"
print("CoreMLExecutionProvider available")
'
    )
}

verify_source_identity() {
    [ -d "$SOURCE_DIR/.git" ] || {
        echo "Pinned Immich source is missing: $SOURCE_DIR" >&2
        return 1
    }
    [ "$(git -C "$SOURCE_DIR" rev-parse HEAD)" = "$IMMICH_COMMIT" ] || {
        echo "Existing Immich source is not the pinned commit: $SOURCE_DIR" >&2
        return 1
    }
    git -C "$SOURCE_DIR" diff --quiet &&
        git -C "$SOURCE_DIR" diff --cached --quiet || {
        echo "Pinned Immich source has tracked modifications: $SOURCE_DIR" >&2
        return 1
    }
    [ -z "$(git -C "$SOURCE_DIR" status --porcelain --untracked-files=all)" ] || {
        echo "Pinned Immich source has untracked files: $SOURCE_DIR" >&2
        return 1
    }
}

verify_source() {
    verify_source_identity
    (
        cd "$SOURCE_DIR/machine-learning"
        uv sync --frozen --extra cpu --no-dev --offline --python 3.13
    )
}

prepare_source() {
    mkdir -p "$APP_DIR" "$CACHE_DIR" "$LAUNCH_DIR" "$HOME/Library/Logs"
    if [ ! -d "$SOURCE_DIR/.git" ]; then
        candidate="$APP_DIR/.source-$IMMICH_COMMIT.$$"
        trap 'rm -rf -- "$candidate"' EXIT HUP INT TERM
        git init "$candidate" >/dev/null
        git -C "$candidate" fetch --depth=1 \
            https://github.com/immich-app/immich.git "$IMMICH_COMMIT"
        git -C "$candidate" checkout --detach FETCH_HEAD
        [ "$(git -C "$candidate" rev-parse HEAD)" = "$IMMICH_COMMIT" ] || {
            echo "Immich checkout does not match the pinned commit" >&2
            exit 1
        }
        mv "$candidate" "$SOURCE_DIR"
        trap - EXIT HUP INT TERM
    fi
    verify_source_identity
    (
        cd "$SOURCE_DIR/machine-learning"
        uv sync --frozen --extra cpu --no-dev --python 3.13
    )
    verify_coreml
    CACHE_REUSED=0
    if [ -d "$CACHE_DIR" ] && verify_models "$CACHE_DIR" >/dev/null 2>&1; then
        STAGED_CACHE="$CACHE_DIR"
        CACHE_REUSED=1
        echo "Reusing verified Immich model cache at $CACHE_DIR" >&2
    else
        STAGED_CACHE="$CACHE_DIR.new.$$"
        trap 'rm -rf -- "$STAGED_CACHE"' EXIT HUP INT TERM
        rm -rf -- "$STAGED_CACHE"
        mkdir -p "$STAGED_CACHE"
        install_models "$STAGED_CACHE"
        verify_models "$STAGED_CACHE"
        trap - EXIT HUP INT TERM
    fi
}

install_models() {
    target=$1
    (
        cd "$SOURCE_DIR/machine-learning"
        .venv/bin/python - "$target" \
            "$MODEL_CLIP_REVISION" "$MODEL_FACE_REVISION" "$MODEL_OCR_REVISION" <<'PY'
from hashlib import sha256
import json
from pathlib import Path
import sys

from huggingface_hub import snapshot_download

cache = Path(sys.argv[1])
models = (
    ("immich-app/ViT-B-32__openai", "clip", "ViT-B-32__openai",
     sys.argv[2]),
    ("immich-app/buffalo_l", "facial-recognition", "buffalo_l",
     sys.argv[3]),
    ("immich-app/PP-OCRv5_mobile", "ocr", "PP-OCRv5_mobile",
     sys.argv[4]),
)
manifest = {}
for repo, task, model, revision in models:
    root = cache / task / model / "v2"
    snapshot_download(
        repo,
        revision=revision,
        local_dir=root,
        local_dir_use_symlinks=False,
        ignore_patterns=["*.armnn", "*.rknn"],
    )
    files = {}
    for path in sorted(path for path in root.rglob("*") if path.is_file()):
        parts = path.relative_to(root).parts
        if ".cache" in parts or any(
            provider in parts for provider in ("coreml", "cpu", "openvino", "cuda", "migraphx")
        ):
            continue
        if path.name == "manifest.json":
            continue
        if path.suffix == ".lock":
            continue
        files[str(path.relative_to(root))] = sha256(path.read_bytes()).hexdigest()
    manifest[repo] = {"revision": revision, "files": files}
(cache / "models.manifest.json").write_text(
    json.dumps(manifest, indent=2, sort_keys=True) + "\n"
)
PY
    )
}

verify_models() {
    target=${1:-$CACHE_DIR}
    (
        cd "$SOURCE_DIR/machine-learning"
        .venv/bin/python - "$target" \
            "$MODEL_CLIP_REVISION" "$MODEL_FACE_REVISION" "$MODEL_OCR_REVISION" <<'PY'
from hashlib import sha256
import json
from pathlib import Path
import sys

cache = Path(sys.argv[1])
manifest_path = cache / "models.manifest.json"
manifest = json.loads(manifest_path.read_text())
expected = {
    "immich-app/ViT-B-32__openai": sys.argv[2],
    "immich-app/buffalo_l": sys.argv[3],
    "immich-app/PP-OCRv5_mobile": sys.argv[4],
}
assert set(manifest) == set(expected)
for repo, revision in expected.items():
    entry = manifest[repo]
    assert entry["revision"] == revision
    model = repo.removeprefix("immich-app/")
    task = "clip" if model.startswith("ViT-") else (
        "facial-recognition" if model == "buffalo_l" else "ocr"
    )
    root = cache / task / model / "v2"
    for relative, digest in entry["files"].items():
        path = root / relative
        assert path.is_file(), f"missing pinned model input for {repo}: {relative}"
        assert sha256(path.read_bytes()).hexdigest() == digest, (
            f"modified pinned model input for {repo}: {relative}"
        )
PY
    )
}

write_launcher() {
    candidate=$1
    cat >"$candidate" <<EOF
#!/bin/sh
# Paladin Immich ML candidate transaction
set -eu
cd "$SOURCE_DIR/machine-learning"
export IMMICH_HOST="$BIND"
export IMMICH_PORT="$PORT"
export MACHINE_LEARNING_REQUEST_THREADS="1"
export MACHINE_LEARNING_MODEL_INTRA_OP_THREADS="2"
export MACHINE_LEARNING_MODEL_REVISION="$MODEL_REVISION"
export MACHINE_LEARNING_CACHE_FOLDER="$CACHE_DIR"
export MPLCONFIGDIR="$CACHE_DIR"
export XDG_CACHE_HOME="$CACHE_DIR"
export HF_HUB_OFFLINE="1"
export TRANSFORMERS_OFFLINE="1"
# Immich prepares uncached CoreML graphs in a fresh interpreter. Python may
# fork before exec on Darwin, after Objective-C has initialized in this process.
export OBJC_DISABLE_INITIALIZE_FORK_SAFETY="YES"
exec ./.venv/bin/python -m uvicorn immich_ml.main:app \\
  --host "\$IMMICH_HOST" \\
  --port "\$IMMICH_PORT" \\
  --no-access-log \\
  --timeout-graceful-shutdown 10
EOF
    chmod 0755 "$candidate"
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
  <array><string>$LAUNCHER</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
EOF
}

install_service() {
    require_host
    require_tools
    BIND=$(resolve_tailscale_ip)
    validate_tailscale_ipv4 "$BIND" || {
        echo "Refusing non-Tailscale bind address: $BIND" >&2
        exit 1
    }
    prepare_source

    uid=$(id -u)
    launcher_candidate="$APP_DIR/.launcher.new.$$"
    plist_candidate="$LAUNCH_DIR/.$LABEL.plist.new.$$"
    prior_launcher="$APP_DIR/.launcher.previous.$$"
    prior_plist="$LAUNCH_DIR/.$LABEL.plist.previous.$$"
    prior_cache="$CACHE_DIR.previous.$$"
    prior_launcher_tmp="$APP_DIR/.launcher.previous.tmp.$$"
    prior_plist_tmp="$LAUNCH_DIR/.$LABEL.plist.previous.tmp.$$"
    had_service=0
    destructive=0
    staging_cleanup() {
        status=${1:-$?}
        trap - EXIT HUP INT TERM
        [ "$CACHE_REUSED" -eq 1 ] || rm -rf -- "$STAGED_CACHE"
        rm -f "$launcher_candidate" "$plist_candidate" \
            "$prior_launcher_tmp" "$prior_plist_tmp" \
            "$prior_launcher" "$prior_plist"
        exit "$status"
    }
    cancel_staging() {
        trap - EXIT HUP INT TERM
        staging_cleanup 130
    }
    rollback() {
        status=${1:-$?}
        trap - EXIT HUP INT TERM
        if [ "$destructive" -eq 0 ]; then
            staging_cleanup
        fi
        launchctl bootout "gui/$uid/$LABEL" >/dev/null 2>&1 || true
        if [ -e "$prior_launcher" ]; then
            mv -f "$prior_launcher" "$LAUNCHER"
        else
            rm -f "$LAUNCHER"
        fi
        if [ -e "$prior_plist" ]; then
            mv -f "$prior_plist" "$PLIST"
        else
            rm -f "$PLIST"
        fi
        if [ "$CACHE_REUSED" -eq 0 ] && [ -e "$prior_cache" ]; then
            rm -rf -- "$CACHE_DIR"
            mv "$prior_cache" "$CACHE_DIR"
        elif [ "$CACHE_REUSED" -eq 0 ] && [ -e "$CACHE_DIR/.paladin-staged" ]; then
            rm -rf -- "$CACHE_DIR"
        fi
        if [ "$had_service" -eq 1 ]; then
            launchctl bootstrap "gui/$uid" "$PLIST"
            echo "Replacement failed; restored previous LaunchAgent" >&2
        fi
        [ "$CACHE_REUSED" -eq 1 ] || rm -rf -- "$STAGED_CACHE"
        rm -rf -- "$prior_cache"
        rm -f "$launcher_candidate" "$plist_candidate" \
            "$prior_launcher_tmp" "$prior_plist_tmp" \
            "$prior_launcher" "$prior_plist"
        exit "$status"
    }
    cancel_rollback() {
        trap - EXIT HUP INT TERM
        set -- 130
        rollback 130
    }
    trap staging_cleanup EXIT
    trap cancel_staging HUP INT TERM
    write_launcher "$launcher_candidate"
    write_plist "$plist_candidate"
    /usr/bin/plutil -lint "$plist_candidate" >/dev/null
    if [ -e "$LAUNCHER" ] && [ -e "$PLIST" ]; then
        cp -p "$LAUNCHER" "$prior_launcher_tmp"
        cp -p "$PLIST" "$prior_plist_tmp"
        mv -f "$prior_launcher_tmp" "$prior_launcher"
        mv -f "$prior_plist_tmp" "$prior_plist"
    fi
    [ "$CACHE_REUSED" -eq 1 ] || touch "$STAGED_CACHE/.paladin-staged"
    if launchctl print "gui/$uid/$LABEL" >/dev/null 2>&1; then
        had_service=1
    fi
    destructive=1
    trap rollback EXIT
    trap cancel_rollback HUP INT TERM
    if [ "$had_service" -eq 1 ]; then
        launchctl bootout "gui/$uid/$LABEL"
    fi
    if [ "$CACHE_REUSED" -eq 0 ]; then
        if [ -e "$CACHE_DIR" ]; then
            mv "$CACHE_DIR" "$prior_cache"
        fi
        mv "$STAGED_CACHE" "$CACHE_DIR"
    fi
    mv -f "$launcher_candidate" "$LAUNCHER"
    mv -f "$plist_candidate" "$PLIST"
    launchctl bootstrap "gui/$uid" "$PLIST"
    if "$0" verify --bind "$BIND" --port "$PORT"; then
        :
    else
        exit 1
    fi
    trap - EXIT HUP INT TERM
    [ "$CACHE_REUSED" -eq 1 ] || rm -f "$CACHE_DIR/.paladin-staged"
    if { [ "$CACHE_REUSED" -eq 0 ] && ! rm -rf -- "$prior_cache"; } ||
        ! rm -f "$prior_launcher" "$prior_plist"; then
        echo "Installed successfully, but backup cleanup failed" >&2
        exit 1
    fi
    echo "Installed Immich ML $IMMICH_VERSION at $BIND:$PORT"
}

verify_service() {
    require_host
    BIND=$(resolve_tailscale_ip)
    validate_tailscale_ipv4 "$BIND" || {
        echo "Refusing non-Tailscale bind address: $BIND" >&2
        exit 1
    }
    [ -x "$LAUNCHER" ] || {
        echo "Installed launcher is missing: $LAUNCHER" >&2
        exit 1
    }
    [ -f "$PLIST" ] || {
        echo "LaunchAgent plist is missing: $PLIST" >&2
        exit 1
    }
    /usr/bin/plutil -lint "$PLIST" >/dev/null
    verify_source
    verify_coreml
    verify_models

    ping=
    attempt=0
    while [ "$attempt" -lt 50 ]; do
        ping=$(curl --noproxy '*' --fail --silent --max-time 2 \
            "http://$BIND:$PORT/ping" 2>/dev/null || true)
        [ "$ping" = "pong" ] && break
        attempt=$((attempt + 1))
        sleep 0.2
    done
    [ "$ping" = "pong" ] || {
        echo "Immich ML did not answer pong at $BIND:$PORT" >&2
        exit 1
    }

    uid=$(id -u)
    service=$(launchctl print "gui/$uid/$LABEL" 2>/dev/null || true)
    pid=$(printf '%s\n' "$service" | awk -F'= ' '/^[[:space:]]*pid =/{print $2; exit}')
    [ -n "$pid" ] || {
        echo "LaunchAgent has no process" >&2
        exit 1
    }
    sockets=$(/usr/sbin/lsof -Pan -p "$pid" -iTCP -sTCP:LISTEN 2>/dev/null || true)
    printf '%s\n' "$sockets" | grep -F "$BIND:$PORT (LISTEN)" >/dev/null || {
        echo "Immich ML is not bound exactly to $BIND:$PORT" >&2
        exit 1
    }
    echo "Verified Immich ML $IMMICH_VERSION: $BIND:$PORT, pid $pid"
}

uninstall_service() {
    uid=$(id -u)
    if launchctl print "gui/$uid/$LABEL" >/dev/null 2>&1; then
        launchctl bootout "gui/$uid/$LABEL"
        if launchctl print "gui/$uid/$LABEL" >/dev/null 2>&1; then
            echo "LaunchAgent remained loaded after bootout" >&2
            exit 1
        fi
    fi
    rm -f "$PLIST" "$LAUNCHER"
    echo "Uninstalled $LABEL; source, models and logs remain"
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
