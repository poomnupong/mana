import hashlib
import http.server
import importlib.util
import json
import os
import stat
import tempfile
import threading
import unittest
from pathlib import Path


MODULE_PATH = Path(__file__).resolve().parents[1] / "encode_worker.py"
SPEC = importlib.util.spec_from_file_location("encode_worker", MODULE_PATH)
WORKER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(WORKER)


class MockHub:
    def __init__(self, source, revoke_progress=False):
        self.source = source
        self.revoke_progress = revoke_progress
        self.requests = []
        self.artifacts = []
        self.completed = []
        self.failed = []
        self.truncated_source_once = True

        hub = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, unused_format, *unused_args):
                pass

            def record(self, body=b""):
                if self.path != "/v1/worker/health":
                    token = self.headers.get("Authorization")
                    if token != "Bearer test-token":
                        self.send_error(401)
                        return False
                hub.requests.append(
                    {
                        "method": self.command,
                        "path": self.path,
                        "headers": dict(self.headers),
                        "body": body,
                    }
                )
                return True

            def json_response(self, status, body):
                data = json.dumps(body).encode() if body is not None else b""
                self.send_response(status)
                if data:
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                if data:
                    self.wfile.write(data)

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(length)
                if not self.record(body):
                    return
                path = self.path
                if path == "/v1/worker/heartbeat":
                    self.json_response(200, {"lease_valid": True})
                elif path == "/v1/worker/lease":
                    self.json_response(
                        200,
                        {
                            "schema_version": 1,
                            "job_id": "job_test",
                            "attempt_id": 7,
                            "fencing_token": "fence_test",
                            "lease_ttl_s": 90,
                            "source_size_bytes": len(hub.source),
                            "source_sha256": hashlib.sha256(hub.source).hexdigest(),
                            "source_ext": ".mkv",
                            "output_container": "mkv",
                            "spec": {
                                "preset": "hevc-10bit-archive",
                                "quality": "balanced",
                                "audio": "copy",
                                "subtitles": "copy",
                                "max_width": None,
                            },
                            "source_probe": {
                                "duration_s": 2,
                                "width": 640,
                                "height": 360,
                                "pix_fmt": "yuv420p10le",
                                "color_transfer": "bt709",
                                "audio_streams": 0,
                                "subtitle_streams": 0,
                            },
                        },
                    )
                elif path.endswith("/progress"):
                    value = json.loads(body)
                    revoked = hub.revoke_progress and value["stage"] == "encoding"
                    self.json_response(200, {"lease_valid": not revoked})
                elif path.endswith("/complete"):
                    hub.completed.append(json.loads(body))
                    self.json_response(200, {"lease_valid": True})
                elif path.endswith("/fail"):
                    hub.failed.append(json.loads(body))
                    self.json_response(200, {"lease_valid": True})
                else:
                    self.send_error(404)

            def do_GET(self):
                if not self.record():
                    return
                if self.path != "/v1/worker/jobs/job_test/source":
                    self.send_error(404)
                    return
                range_header = self.headers.get("Range")
                offset = (
                    int(range_header.partition("=")[2].partition("-")[0])
                    if range_header
                    else 0
                )
                remaining = hub.source[offset:]
                if hub.truncated_source_once:
                    hub.truncated_source_once = False
                    cut = max(1, len(remaining) // 2)
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(remaining)))
                    self.end_headers()
                    self.wfile.write(remaining[:cut])
                    self.wfile.flush()
                    self.close_connection = True
                    return
                self.send_response(206 if range_header else 200)
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("Content-Length", str(len(remaining)))
                self.send_header(
                    "Content-Range",
                    "bytes {}-{}/{}".format(
                        offset, len(hub.source) - 1, len(hub.source)
                    ),
                )
                self.end_headers()
                self.wfile.write(remaining)

            def do_PUT(self):
                length = int(self.headers["Content-Length"])
                body = self.rfile.read(length)
                if not self.record(body):
                    return
                hub.artifacts.append(
                    {
                        "body": body,
                        "attempt": self.headers["X-Attempt-Id"],
                        "fence": self.headers["X-Fencing-Token"],
                        "sha256": self.headers["X-Artifact-Sha256"],
                    }
                )
                self.json_response(204, None)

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


class FakeRuntime:
    def __init__(self, root):
        self.root = Path(root)
        ffmpeg_path = self.root / "fake-ffmpeg"
        ffprobe_path = self.root / "fake-ffprobe"
        self.ffmpeg = str(ffmpeg_path)
        self.ffprobe = str(ffprobe_path)
        self.ffmpeg_version = "8.1.3"
        self.encoders = {
            "hw": [
                "h264_videotoolbox",
                "hevc_videotoolbox",
                "prores_videotoolbox",
            ],
            "sw": ["libx264", "libx265", "libsvtav1"],
        }
        self.on_ac = True
        ffmpeg_path.write_text(
            """#!/bin/sh
set -eu
output=
for argument in "$@"; do
  output=$argument
done
printf 'frame=1\\nfps=30\\nspeed=1.0x\\nout_time_us=100000\\nprogress=continue\\n'
sleep "${FAKE_FFMPEG_SLEEP:-0}"
printf 'encoded-artifact\\n' >"$output"
""",
            encoding="utf-8",
        )
        ffprobe_path.write_text(
            "#!/bin/sh\nprintf '%s\\n' '{\"streams\":[{\"codec_type\":\"video\",\"pix_fmt\":\"yuv420p10le\"}],\"format\":{}}'\n",
            encoding="utf-8",
        )
        os.chmod(ffmpeg_path, 0o755)
        os.chmod(ffprobe_path, 0o755)

    def power(self):
        return self.on_ac, 100

    def thermal_throttled(self):
        return False

    def capabilities(self):
        return {
            "hw_encoders": self.encoders["hw"],
            "sw_encoders": self.encoders["sw"],
            "arib_burn": False,
            "presets": ["h264-compat", "hevc-10bit-archive", "av1-10bit"],
        }


class EncodeWorkerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.runtime = FakeRuntime(self.root)
        self.source = b"synthetic source input\n" * 1000
        self.hub = MockHub(self.source)

    def tearDown(self):
        self.hub.close()
        self.temp.cleanup()

    def worker(self, revoke=False):
        if revoke:
            self.hub.close()
            self.hub = MockHub(self.source, revoke_progress=True)
        return WORKER.EncodeWorker(
            self.hub.url,
            "test-token",
            "poom-mbp2",
            self.root / "scratch",
            runtime=self.runtime,
            progress_interval=0,
        )

    def test_range_download_artifact_and_complete_protocol(self):
        worker = self.worker()
        lease = worker.request_lease()
        worker.execute_lease(lease)
        source_requests = [
            item
            for item in self.hub.requests
            if item["path"].endswith("/source")
        ]
        self.assertEqual(2, len(source_requests))
        self.assertNotIn("Range", source_requests[0]["headers"])
        self.assertTrue(source_requests[1]["headers"]["Range"].startswith("bytes="))
        self.assertEqual("encoded-artifact\n".encode(), self.hub.artifacts[0]["body"])
        self.assertEqual("7", self.hub.artifacts[0]["attempt"])
        self.assertEqual("fence_test", self.hub.artifacts[0]["fence"])
        self.assertEqual(
            hashlib.sha256(self.hub.artifacts[0]["body"]).hexdigest(),
            self.hub.artifacts[0]["sha256"],
        )
        self.assertEqual(1, len(self.hub.completed))
        self.assertFalse(list((self.root / "scratch").iterdir()))
        self.assertTrue(
            all(
                request["headers"].get("Authorization") == "Bearer test-token"
                for request in self.hub.requests
                if request["path"] != "/v1/worker/health"
            )
        )

    def test_progress_fencing_kills_process_and_never_uploads(self):
        os.environ["FAKE_FFMPEG_SLEEP"] = "5"
        worker = self.worker(revoke=True)
        lease = worker.request_lease()
        with self.assertRaises(WORKER.LeaseLost):
            worker.execute_lease(lease)
        self.assertEqual([], self.hub.artifacts)
        self.assertEqual([], self.hub.completed)
        self.assertFalse(list((self.root / "scratch").iterdir()))
        del os.environ["FAKE_FFMPEG_SLEEP"]

    def test_battery_refuses_reference_and_cpu_presets(self):
        worker = self.worker()
        worker.runtime.on_ac = False
        lease = worker.request_lease()
        lease["spec"]["quality"] = "reference"
        with self.assertRaisesRegex(WORKER.WorkerError, "battery_cpu_preset_refused"):
            worker.build_ffmpeg_args(
                lease, Path("/tmp/source.mkv"), Path("/tmp/output.mkv")
            )
        lease["spec"]["quality"] = "balanced"
        lease["spec"]["preset"] = "av1-10bit"
        with self.assertRaisesRegex(WORKER.WorkerError, "battery_cpu_preset_refused"):
            worker.build_ffmpeg_args(
                lease, Path("/tmp/source.mkv"), Path("/tmp/output.mkv")
            )

    def test_default_eligibility_follows_power_thermal_and_scratch_policy(self):
        worker = self.worker()
        self.assertTrue(worker.eligibility()["eligible"])
        worker.runtime.on_ac = False
        self.assertEqual(
            "battery_power", worker.eligibility()["ineligible_reason"]
        )
        battery_worker = WORKER.EncodeWorker(
            self.hub.url,
            "test-token",
            "poom-mbp2",
            self.root / "battery-scratch",
            allow_battery=True,
            runtime=self.runtime,
        )
        battery_worker.runtime.on_ac = False
        self.assertTrue(battery_worker.eligibility()["eligible"])

    def test_token_registration_requires_private_regular_file(self):
        token = self.root / "encode-worker.token"
        WORKER.write_token(token, "secret")
        self.assertEqual("secret", WORKER.read_token(token))
        self.assertEqual(0o600, stat.S_IMODE(token.stat().st_mode))
        token.chmod(0o640)
        with self.assertRaisesRegex(WORKER.WorkerError, "mode 0600"):
            WORKER.read_token(token)


if __name__ == "__main__":
    unittest.main()
