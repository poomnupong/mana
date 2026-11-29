#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
BIND=${IMMICH_ML_SMOKE_BIND:-}
PORT=${IMMICH_ML_SMOKE_PORT:-3003}
FACE_IMAGE=${IMMICH_ML_SMOKE_FACE_IMAGE:-}

if [ -n "$BIND" ]; then
    verification=$("$SCRIPT_DIR/install-macos.sh" verify \
        --bind "$BIND" --port "$PORT")
else
    verification=$("$SCRIPT_DIR/install-macos.sh" verify --port "$PORT")
    BIND=$(/Applications/Tailscale.app/Contents/MacOS/Tailscale ip -4 |
        sed -n '1p')
fi

printf '%s\n' "$verification" |
    grep -F "CoreMLExecutionProvider available" >/dev/null || {
    echo "CoreMLExecutionProvider was not verified" >&2
    exit 1
}
[ -n "$BIND" ] || {
    echo "Could not resolve verified endpoint" >&2
    exit 1
}
response=$(curl --noproxy '*' --fail --silent --show-error --max-time 5 \
    "http://$BIND:$PORT/ping")
[ "$response" = "pong" ] || {
    echo "Unexpected /ping response: $response" >&2
    exit 1
}

work="$HOME/Library/Caches/Paladin Immich ML/.smoke.$$"
trap 'rm -rf -- "$work"' EXIT HUP INT TERM
mkdir -p "$work"
[ -n "$FACE_IMAGE" ] && [ -f "$FACE_IMAGE" ] || {
    echo "Set IMMICH_ML_SMOKE_FACE_IMAGE to a known-positive portrait fixture" >&2
    exit 1
}
uid=$(id -u)
pid_before=$(launchctl print "gui/$uid/com.paladin.immich-ml" |
    awk -F'= ' '/^[[:space:]]*pid =/{print $2; exit}')
[ -n "$pid_before" ] || {
    echo "LaunchAgent process was not running before inference" >&2
    exit 1
}
"$HOME/Library/Application Support/Paladin Immich ML/source-b6b4b80df113656bfa4872cab31c7319e89438a9/machine-learning/.venv/bin/python" \
    - "$work/frame.png" <<'PY'
from PIL import Image, ImageDraw, ImageFont
import sys

image = Image.new("RGB", (640, 360), "white")
font = ImageFont.truetype(
    "/System/Library/Fonts/Supplemental/Arial Bold.ttf", 96
)
draw = ImageDraw.Draw(image)
box = draw.textbbox((0, 0), "PALADIN", font=font)
position = ((image.width - (box[2] - box[0])) // 2,
            (image.height - (box[3] - box[1])) // 2 - box[1])
draw.text(position, "PALADIN", font=font, fill="black")
image.save(sys.argv[1])
PY

check_predict() {
    name=$1
    entries=$2
    image=$3
    result="$work/$name.json"
    curl --noproxy '*' --fail --silent --show-error --max-time 300 \
        -F "entries=$entries" -F "image=@$image" \
        "http://$BIND:$PORT/predict" -o "$result"
    [ -s "$result" ] || {
        echo "$name returned an empty result" >&2
        exit 1
    }
}

check_predict clip \
    '{"clip":{"visual":{"modelName":"ViT-B-32__openai"}}}' \
    "$work/frame.png"
check_predict face \
    '{"facial-recognition":{"detection":{"modelName":"buffalo_l","options":{"minScore":0.7}},"recognition":{"modelName":"buffalo_l"}}}' \
    "$FACE_IMAGE"
check_predict ocr \
    '{"ocr":{"detection":{"modelName":"PP-OCRv5_mobile","options":{"minScore":0.5,"maxResolution":736}},"recognition":{"modelName":"PP-OCRv5_mobile","options":{"minScore":0.8}}}}' \
    "$work/frame.png"

"$HOME/Library/Application Support/Paladin Immich ML/source-b6b4b80df113656bfa4872cab31c7319e89438a9/machine-learning/.venv/bin/python" \
    - "$work/face.json" "$work/ocr.json" <<'PY'
import json
import sys

face = json.loads(open(sys.argv[1]).read())["facial-recognition"]
assert face and face[0].get("embedding"), face
ocr = json.loads(open(sys.argv[2]).read())["ocr"]
assert "PALADIN" in " ".join(ocr.get("text", [])).upper(), ocr
PY

pid_after=$(launchctl print "gui/$uid/com.paladin.immich-ml" |
    awk -F'= ' '/^[[:space:]]*pid =/{print $2; exit}')
[ "$pid_after" = "$pid_before" ] || {
    echo "ML worker was respawned during inference: $pid_before -> $pid_after" >&2
    exit 1
}

printf '%s\n' "$verification"
echo "Smoke test passed: CoreML provider, CLIP, face and OCR inference, GET /ping"
