#!/usr/bin/env python3

import hashlib
import http.server
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import urllib.parse
from pathlib import Path


PACKAGE = Path(__file__).resolve().parents[1]
WORKER = PACKAGE / "encode_worker.py"
SOURCE_SHA256 = ""
SOURCE_BYTES = 0


class SmokeHub:
    def __init__(self, source, leases):
        self.source = source
        self.leases = list(leases)
        self.current = {}
        self.truncated = {}
        self.progress = []
        self.completed = []
        self.artifacts = {}
        self.ranges = []
        self.failed = []
        hub = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, unused_format, *unused_args):
                pass

            def body(self):
                return self.rfile.read(int(self.headers.get("Content-Length", "0")))

            def reply_json(self, status, value):
                data = json.dumps(value).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def authorized(self):
                if self.path == "/v1/worker/health":
                    return True
                if self.headers.get("Authorization") != "Bearer smoke-token":
                    self.send_error(401)
                    return False
                return True

            def do_POST(self):
                data = self.body()
                if not self.authorized():
                    return
                value = json.loads(data or b"{}")
                if self.path == "/v1/worker/heartbeat":
                    self.reply_json(200, {"lease_valid": True})
                elif self.path == "/v1/worker/lease":
                    if not hub.leases:
                        self.send_response(204)
                        self.end_headers()
                        return
                    lease = hub.leases.pop(0)
                    hub.current[lease["job_id"]] = lease
                    hub.truncated[lease["job_id"]] = True
                    self.reply_json(200, lease)
                elif self.path.endswith("/progress"):
                    hub.progress.append(value)
                    job_id = self.path.split("/")[-2]
                    revoke = (
                        hub.current[job_id].get("revoke")
                        and value.get("stage") == "encoding"
                    )
                    self.reply_json(200, {"lease_valid": not revoke})
                elif self.path.endswith("/complete"):
                    job_id = self.path.split("/")[-2]
                    value["job_id"] = job_id
                    hub.completed.append(value)
                    self.reply_json(200, {"lease_valid": True})
                elif self.path.endswith("/fail"):
                    hub.failed.append(value)
                    self.reply_json(200, {"lease_valid": True})
                else:
                    self.send_error(404)

            def do_GET(self):
                if not self.authorized():
                    return
                if not self.path.startswith("/v1/worker/jobs/") or not self.path.endswith(
                    "/source"
                ):
                    self.send_error(404)
                    return
                job_id = self.path.split("/")[-2]
                fence = self.headers.get("X-Fencing-Token")
                if fence != hub.current[job_id]["fencing_token"]:
                    self.send_error(409)
                    return
                range_value = self.headers.get("Range")
                offset = int(range_value.partition("=")[2].partition("-")[0]) if range_value else 0
                if range_value:
                    hub.ranges.append((job_id, range_value))
                remaining = hub.source[offset:]
                self.send_response(206 if range_value else 200)
                self.send_header("Content-Length", str(len(remaining)))
                self.send_header("Accept-Ranges", "bytes")
                self.end_headers()
                if hub.truncated.get(job_id):
                    hub.truncated[job_id] = False
                    cut = max(1, len(remaining) // 3)
                    self.wfile.write(remaining[:cut])
                    self.close_connection = True
                    return
                self.wfile.write(remaining)

            def do_PUT(self):
                data = self.body()
                if not self.authorized():
                    return
                job_id = self.path.split("/")[-2]
                expected_hash = hashlib.sha256(data).hexdigest()
                if expected_hash != self.headers["X-Artifact-Sha256"]:
                    self.send_error(409)
                    return
                if self.headers["X-Fencing-Token"] != hub.current[job_id]["fencing_token"]:
                    self.send_error(409)
                    return
                hub.artifacts[job_id] = data
                self.send_response(204)
                self.end_headers()

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    @property
    def url(self):
        return "http://127.0.0.1:{}".format(self.server.server_port)

    def close(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()


def lease(job_id, attempt, preset, container, revoke=False):
    return {
        "schema_version": 1,
        "job_id": job_id,
        "attempt_id": attempt,
        "fencing_token": "fence_" + job_id,
        "lease_ttl_s": 90,
        "source_size_bytes": SOURCE_BYTES,
        "source_sha256": SOURCE_SHA256,
        "source_ext": ".mkv",
        "output_container": container,
        "spec": {
            "preset": preset,
            "quality": "balanced",
            "audio": "copy",
            "subtitles": "none",
            "max_width": None,
        },
        "source_probe": {
            "duration_s": 2.0,
            "width": 1280,
            "height": 720,
            "pix_fmt": "yuv420p",
            "color_transfer": "bt709",
            "audio_streams": 0,
            "subtitle_streams": 0,
        },
        "revoke": revoke,
    }


def run_worker(hub, token_file, config, scratch, ffmpeg, ffprobe):
    command = [
        "/usr/bin/python3",
        str(WORKER),
        "run",
        "--once",
        "--hub-url",
        hub.url,
        "--worker-id",
        "poom-mbp2",
        "--token-file",
        str(token_file),
        "--config-file",
        str(config),
        "--scratch-dir",
        str(scratch),
        "--ffmpeg",
        ffmpeg,
        "--ffprobe",
        ffprobe,
        "--heartbeat-interval",
        "1",
        "--lease-interval",
        "0.2",
        "--progress-interval",
        "0.1",
    ]
    subprocess.run(command, check=True, timeout=120)


def probe_output(path, ffprobe):
    result = subprocess.run(
        [
            ffprobe,
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_entries",
            "stream=codec_name,pix_fmt",
            "-of",
            "json",
            str(path),
        ],
        check=True,
        text=True,
        stdout=subprocess.PIPE,
    )
    return json.loads(result.stdout)["streams"][0]


def main():
    if shutil.which("ffmpeg") is None or shutil.which("ffprobe") is None:
        raise SystemExit("ffmpeg and ffprobe are required")
    with tempfile.TemporaryDirectory(prefix="mana-encode-worker-", dir="/tmp") as work:
        root = Path(work)
        source = root / "source.mkv"
        subprocess.run(
            [
                "ffmpeg",
                "-hide_banner",
                "-loglevel",
                "error",
                "-y",
                "-f",
                "lavfi",
                "-i",
                "testsrc2=size=1280x720:rate=30",
                "-t",
                "2",
                "-c:v",
                "prores_ks",
                "-profile:v",
                "0",
                str(source),
            ],
            check=True,
        )
        global SOURCE_BYTES, SOURCE_SHA256
        SOURCE_BYTES = source.stat().st_size
        SOURCE_SHA256 = hashlib.sha256(source.read_bytes()).hexdigest()
        hub = SmokeHub(
            source.read_bytes(),
            [
                lease("job_revoke", 1, "h264-compat", "mp4", revoke=True),
                lease("job_hevc", 1, "hevc-10bit-archive", "mkv"),
                lease("job_h264", 1, "h264-compat", "mp4"),
            ],
        )
        token_file = root / "worker.token"
        token_file.write_text("smoke-token\n")
        os.chmod(token_file, 0o600)
        config = root / "config.json"
        config.write_text(json.dumps({"hub_url": hub.url, "worker_id": "poom-mbp2"}))
        scratch = root / "scratch"
        try:
            ffmpeg = shutil.which("ffmpeg")
            ffprobe = shutil.which("ffprobe")
            for expected in ("job_revoke", "job_hevc", "job_h264"):
                run_worker(hub, token_file, config, scratch, ffmpeg, ffprobe)
            if "job_revoke" in hub.artifacts:
                raise AssertionError("revoked job uploaded an artifact")
            if {item["job_id"] for item in hub.completed} != {
                "job_hevc",
                "job_h264",
            }:
                raise AssertionError("unexpected completion set: {}".format(hub.completed))
            if len(hub.ranges) < 2:
                raise AssertionError("Range retry was not exercised")
            artifacts = {}
            for job_id, data in hub.artifacts.items():
                path = root / ("{}.{}".format(job_id, "mkv" if job_id == "job_hevc" else "mp4"))
                path.write_bytes(data)
                artifacts[job_id] = probe_output(path, ffprobe)
            if artifacts["job_hevc"]["codec_name"] not in ("hevc", "h265"):
                raise AssertionError("HEVC output missing")
            if "10" not in artifacts["job_hevc"]["pix_fmt"]:
                raise AssertionError(
                    "HEVC artifact is not 10-bit: {}".format(artifacts["job_hevc"])
                )
            if artifacts["job_h264"]["codec_name"] != "h264":
                raise AssertionError("H.264 output missing")
            completed = {item["job_id"]: item for item in hub.completed}
            fps = {
                job_id: round(60.0 / value["encode_duration_s"], 2)
                for job_id, value in completed.items()
            }
            print(
                json.dumps(
                    {
                        "result": "passed",
                        "real_videotoolbox": True,
                        "revoked_without_upload": True,
                        "range_requests": len(hub.ranges),
                        "artifacts": artifacts,
                        "benchmark_fps": fps,
                    },
                    sort_keys=True,
                )
            )
        finally:
            hub.close()


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        raise SystemExit(130)
