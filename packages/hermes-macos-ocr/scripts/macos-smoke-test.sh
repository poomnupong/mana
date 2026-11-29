#!/bin/sh
set -eu

SOURCE_ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
WORK="$SOURCE_ROOT/.ocr-smoke-work"
BIND=${OCR_SMOKE_BIND:-100.69.100.23}
PORT=${OCR_SMOKE_PORT:-18765}
PID=

cleanup() {
    status=$?
    trap - EXIT HUP INT TERM
    if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
        kill -TERM "$PID"
        wait "$PID" 2>/dev/null || true
    fi
    if [ -d "$WORK" ]; then
        case $WORK in
            "$SOURCE_ROOT"/.ocr-smoke-work) rm -rf -- "$WORK" ;;
            *) echo "Refusing unexpected cleanup path: $WORK" >&2 ;;
        esac
    fi
    exit $status
}
trap cleanup EXIT HUP INT TERM

cd "$SOURCE_ROOT"
swift build -c release --product PaladinOCR
swift build -c release --product OCRSmokeTool
if /usr/sbin/lsof -nP -iTCP@"$BIND":"$PORT" -sTCP:LISTEN >/dev/null 2>&1; then
    echo "Refusing occupied smoke endpoint $BIND:$PORT" >&2
    exit 1
fi
rm -rf -- "$WORK"
mkdir -p "$WORK"

TOOL="$SOURCE_ROOT/.build/release/OCRSmokeTool"
SERVER="$SOURCE_ROOT/.build/release/PaladinOCR"
PNG="$WORK/japanese.png"
OCR_JSON="$WORK/ocr.json"
HEALTH_JSON="$WORK/health.json"
SERVER_LOG="$WORK/server.log"

"$TOOL" generate "$PNG"
"$SERVER" --bind "$BIND" --port "$PORT" >"$SERVER_LOG" 2>&1 &
PID=$!

ready=0
attempt=0
while [ "$attempt" -lt 50 ]; do
    if curl --noproxy '*' --fail --silent --show-error --max-time 2 \
        "http://$BIND:$PORT/health" -o "$HEALTH_JSON" 2>/dev/null; then
        ready=1
        break
    fi
    if ! kill -0 "$PID" 2>/dev/null; then
        echo "OCR service exited during startup" >&2
        cat "$SERVER_LOG" >&2
        exit 1
    fi
    attempt=$((attempt + 1))
    sleep 0.1
done
[ "$ready" -eq 1 ] || { echo "OCR service did not become ready" >&2; exit 1; }

curl --noproxy '*' --fail --silent --show-error --max-time 30 \
    -H 'Content-Type: image/png' \
    --data-binary @"$PNG" \
    "http://$BIND:$PORT/ocr" \
    -o "$OCR_JSON"

"$TOOL" verify-health "$HEALTH_JSON"
"$TOOL" verify-ocr "$OCR_JSON"
printf 'GET /health -> '
cat "$HEALTH_JSON"
printf '\nPOST /ocr -> '
cat "$OCR_JSON"
printf '\n'
