#!/bin/sh
set -eu

SOURCE_ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
WORK="$SOURCE_ROOT/.encode-smoke-work"
PORT=${ENCODE_SMOKE_PORT:-18766}
PID=

cleanup() {
    status=$?
    trap - EXIT HUP INT TERM
    if [ -n "${JOB:-}" ] && kill -0 "$JOB" 2>/dev/null; then
        kill -TERM "$JOB"
        wait "$JOB" 2>/dev/null || true
    fi
    if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
        kill -TERM "$PID"
        wait "$PID" 2>/dev/null || true
    fi
    if [ -d "$WORK" ]; then
        case $WORK in
            "$SOURCE_ROOT"/.encode-smoke-work) rm -rf -- "$WORK" ;;
            *) echo "Refusing unexpected cleanup path: $WORK" >&2 ;;
        esac
    fi
    exit "$status"
}
trap cleanup EXIT HUP INT TERM

cd "$SOURCE_ROOT"
python3 -m unittest discover -s tests -p 'test_*.py'
rm -rf -- "$WORK"
mkdir -p "$WORK/scratch"
if [ "$PORT" -eq 0 ]; then
    PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
fi
if lsof -nP -iTCP@"127.0.0.1":"$PORT" -sTCP:LISTEN >/dev/null 2>&1; then
    echo "Refusing occupied smoke endpoint 127.0.0.1:$PORT" >&2
    exit 1
fi

SAMPLE="$WORK/sample.mp4"
ffmpeg -hide_banner -loglevel error -y \
    -f lavfi -i testsrc2=size=1920x1080:rate=30 -t 12 -pix_fmt yuv420p \
    -c:v h264_videotoolbox -b:v 8M "$SAMPLE"

HERMES_ENCODE_ALLOW_LOOPBACK=1 \
HERMES_ENCODE_SCRATCH="$WORK/scratch" \
    python3 "$SOURCE_ROOT/hermes_encode.py" --bind 127.0.0.1 --port "$PORT" \
    >"$WORK/server.log" 2>&1 &
PID=$!

ready=0
attempt=0
while [ "$attempt" -lt 100 ]; do
    if curl --noproxy '*' -fsS --max-time 2 "http://127.0.0.1:$PORT/health" >"$WORK/health.json" 2>/dev/null; then
        ready=1; break
    fi
    kill -0 "$PID" 2>/dev/null || { cat "$WORK/server.log" >&2; exit 1; }
    attempt=$((attempt + 1)); sleep 0.05
done
[ "$ready" -eq 1 ] || { echo "Encode service did not become ready" >&2; cat "$WORK/server.log" >&2; exit 1; }
jq -e '.ok == true and .service == "mana-hermes-encode" and (.encoders | index("hevc_videotoolbox")) != null' \
    "$WORK/health.json" >/dev/null

reject_code=$(curl --noproxy '*' -sS -o "$WORK/reject.json" -w '%{http_code}' \
    -H 'X-Input-Ext: ../../mp4' \
    -H 'X-FFmpeg-Args: []' \
    --data-binary @"$SAMPLE" "http://127.0.0.1:$PORT/encode")
[ "$reject_code" -eq 400 ]
jq -e '.ok == false and .error == "invalid_extension"' "$WORK/reject.json" >/dev/null

reject_code=$(curl --noproxy '*' -sS -o "$WORK/injection-reject.json" -w '%{http_code}' \
    -H 'X-Input-Ext: .mp4' \
    -H 'X-FFmpeg-Args: ["-i","/etc/passwd"]' \
    --data-binary @"$SAMPLE" "http://127.0.0.1:$PORT/encode")
[ "$reject_code" -eq 400 ]
jq -e '.ok == false and .error == "invalid_ffmpeg_args"' "$WORK/injection-reject.json" >/dev/null

reject_code=$(curl --noproxy '*' -sS -o "$WORK/filter-reject.json" -w '%{http_code}' \
    -H 'X-FFmpeg-Args: ["-vf","movie=/tmp/input.mp4"]' \
    --data-binary @"$SAMPLE" "http://127.0.0.1:$PORT/encode")
[ "$reject_code" -eq 400 ]

HEVC_ARGS='["-map","0:v:0","-c:v","hevc_videotoolbox","-profile:v","main10","-pix_fmt","p010le","-q:v","65","-tag:v","hvc1","-an"]'
(
    cat "$SAMPLE" | curl --noproxy '*' -fsS --max-time 90 \
        -H 'Transfer-Encoding: chunked' -H 'X-Input-Ext: .mp4' \
        -H "X-FFmpeg-Args: $HEVC_ARGS" --data-binary @- \
        "http://127.0.0.1:$PORT/encode" -o "$WORK/hevc.mkv"
) >"$WORK/hevc-curl.log" 2>&1 &
JOB=$!
busy_code=
attempt=0
while kill -0 "$JOB" 2>/dev/null && [ "$attempt" -lt 500 ]; do
    if curl --noproxy '*' -fsS "http://127.0.0.1:$PORT/status" 2>/dev/null | jq -e '.idle == false' >/dev/null; then
        busy_code=$(curl --noproxy '*' -sS -o "$WORK/busy.json" -w '%{http_code}' \
            -H "X-FFmpeg-Args: $HEVC_ARGS" --data-binary busy \
            "http://127.0.0.1:$PORT/encode")
        break
    fi
    attempt=$((attempt + 1)); sleep 0.01
done
[ "$busy_code" -eq 429 ] || { echo "Concurrent request was not rejected as busy" >&2; cat "$WORK/server.log" >&2; exit 1; }
jq -e '.ok == false and .error == "busy"' "$WORK/busy.json" >/dev/null
wait "$JOB"
JOB=

[ "$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of default=nw=1:nk=1 "$WORK/hevc.mkv")" = hevc ]
[ "$(ffprobe -v error -select_streams v:0 -show_entries stream=pix_fmt -of default=nw=1:nk=1 "$WORK/hevc.mkv")" = yuv420p10le ]

H264_ARGS='["-map","0:v:0","-c:v","h264_videotoolbox","-b:v","8M","-pix_fmt","yuv420p","-an"]'
curl --noproxy '*' -fsS --max-time 90 \
    -H 'X-Input-Ext: .mp4' -H 'X-Output-Ext: .mp4' \
    -H "X-FFmpeg-Args: $H264_ARGS" --data-binary @"$SAMPLE" \
    "http://127.0.0.1:$PORT/encode" -o "$WORK/h264.mp4"
[ "$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of default=nw=1:nk=1 "$WORK/h264.mp4")" = h264 ]

printf 'PASS real VideoToolbox smoke: hevc_videotoolbox p010le + h264_videotoolbox, 429 busy, 400 injection rejection\n'
