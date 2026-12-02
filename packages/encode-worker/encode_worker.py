#!/usr/bin/env python3

import argparse
import getpass
import hashlib
import http.client
import json
import os
import platform
import queue
import re
import shutil
import signal
import socket
import stat
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path


DEFAULT_HUB_URL = "http://100.104.86.7:9129"
DEFAULT_TOKEN_FILE = Path("~/.config/mana/encode-worker.token").expanduser()
DEFAULT_CONFIG_FILE = (
    Path("~/.local/state/mana/companions/encode-worker/config.json").expanduser()
)
DEFAULT_SCRATCH_DIR = Path("~/.cache/mana/encode-worker").expanduser()
MIN_FREE_BYTES = 10 * 1024**3
HEARTBEAT_INTERVAL_S = 15
LEASE_INTERVAL_S = 5
PROGRESS_INTERVAL_S = 10
ZERO_PROGRESS_TIMEOUT_S = 120
DOWNLOAD_RETRIES = 5


class WorkerError(Exception):
    pass


class LeaseLost(WorkerError):
    pass


class HubUnavailable(WorkerError):
    pass


class HubHTTPError(WorkerError):
    def __init__(self, method, path, status, body):
        self.status = status
        super().__init__(
            "{} {} returned HTTP {}{}".format(
                method, path, status, ": " + body[:160] if body else ""
            )
        )


def log(message):
    print(message, file=sys.stderr, flush=True)


def atomic_json_write(path, value):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    candidate = path.with_name(".{}.new.{}".format(path.name, os.getpid()))
    try:
        with open(candidate, "w", encoding="utf-8") as handle:
            json.dump(value, handle, sort_keys=True)
            handle.write("\n")
        os.replace(str(candidate), str(path))
        return
    finally:
        try:
            candidate.unlink()
        except FileNotFoundError:
            pass


def read_json_file(path, required=False):
    try:
        with open(path, encoding="utf-8") as handle:
            value = json.load(handle)
    except FileNotFoundError:
        if not required:
            return {}
        raise
    if not isinstance(value, dict):
        raise WorkerError("Invalid configuration: {}".format(path))
    return value


def default_worker_id():
    if os.uname().sysname == "Darwin":
        result = subprocess.run(
            ["/usr/sbin/scutil", "--get", "LocalHostName"],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            check=False,
        )
        value = result.stdout.strip()
    else:
        value = ""
    if not value:
        value = socket.gethostname().split(".", 1)[0]
    value = re.sub(r"[^a-z0-9._-]+", "-", value.lower()).strip("-._")
    if not value:
        raise WorkerError("Could not derive a clean worker ID")
    return value


def validate_worker_id(value):
    if not re.fullmatch(r"[a-z0-9](?:[a-z0-9._-]{0,61}[a-z0-9])?", value):
        raise WorkerError("worker_id must be a clean lowercase hostname")
    return value


def normalize_hub_url(value):
    parsed = urllib.parse.urlsplit(value)
    if parsed.scheme not in ("http", "https") or not parsed.netloc:
        raise WorkerError("hub_url must be an http:// or https:// URL")
    if parsed.query or parsed.fragment or parsed.username or parsed.password:
        raise WorkerError("hub_url cannot include credentials, query, or fragment")
    return value.rstrip("/")


def read_token(path):
    path = Path(path).expanduser()
    try:
        token_stat = path.stat()
    except FileNotFoundError:
        raise WorkerError(
            "Token file is missing: {}; run: mana encode-worker register".format(path)
        )
    if not stat.S_ISREG(token_stat.st_mode):
        raise WorkerError("Token path is not a regular file: {}".format(path))
    if stat.S_IMODE(token_stat.st_mode) != 0o600:
        raise WorkerError("Token file must have mode 0600: {}".format(path))
    token = path.read_text(encoding="utf-8").strip()
    if not token or "\n" in token or "\r" in token:
        raise WorkerError("Token file must contain one nonempty line")
    return token


def write_token(path, token):
    path = Path(path).expanduser()
    path.parent.mkdir(parents=True, exist_ok=True)
    os.chmod(path.parent, 0o700)
    candidate = path.with_name(".{}.new.{}".format(path.name, os.getpid()))
    descriptor = os.open(
        str(candidate), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600
    )
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            handle.write(token)
            handle.write("\n")
        os.replace(str(candidate), str(path))
        os.chmod(path, 0o600)
    finally:
        try:
            candidate.unlink()
        except FileNotFoundError:
            pass


def command_output(arguments, timeout=10):
    result = subprocess.run(
        arguments,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=timeout,
        check=False,
    )
    return result.returncode, result.stdout, result.stderr


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        while True:
            block = handle.read(1024 * 1024)
            if not block:
                return digest.hexdigest()
            digest.update(block)


class HubClient:
    def __init__(self, base_url, token=None, timeout=20):
        self.base_url = normalize_hub_url(base_url)
        self.token = token
        self.timeout = timeout
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    def _url(self, path):
        return self.base_url + path

    def request(
        self,
        method,
        path,
        payload=None,
        raw_data=None,
        headers=None,
        authenticated=True,
    ):
        request_headers = dict(headers or {})
        data = raw_data
        if payload is not None:
            data = json.dumps(payload, separators=(",", ":")).encode("utf-8")
            request_headers["Content-Type"] = "application/json"
        if authenticated:
            if not self.token:
                raise WorkerError("A worker token is required for {}".format(path))
            request_headers["Authorization"] = "Bearer {}".format(self.token)
        request = urllib.request.Request(
            self._url(path), data=data, headers=request_headers, method=method
        )
        try:
            return self.opener.open(request, timeout=self.timeout)
        except urllib.error.HTTPError as error:
            body = error.read(4096).decode("utf-8", "replace")
            raise HubHTTPError(method, path, error.code, body) from error
        except (urllib.error.URLError, http.client.HTTPException, OSError) as error:
            raise HubUnavailable(
                "{} {} failed: {}".format(method, path, type(error).__name__)
            ) from error

    def json_request(self, method, path, payload=None, authenticated=True):
        response = self.request(
            method, path, payload=payload, authenticated=authenticated
        )
        try:
            body = response.read()
            status = response.status
            if status == 204 or not body:
                return status, None
            try:
                decoded = json.loads(body.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError) as error:
                raise WorkerError("{} {} returned invalid JSON".format(method, path)) from error
            return status, decoded
        finally:
            response.close()


class WorkerState:
    def __init__(self):
        self.lock = threading.Lock()
        self.active_job_id = None
        self.active_attempt_id = None
        self.fencing_token = None
        self.process = None
        self.lease_lost = threading.Event()
        self.stop = threading.Event()

    def start_attempt(self, lease):
        with self.lock:
            self.active_job_id = lease["job_id"]
            self.active_attempt_id = lease["attempt_id"]
            self.fencing_token = lease["fencing_token"]
            self.lease_lost.clear()

    def attach_process(self, process):
        with self.lock:
            self.process = process

    def finish_attempt(self):
        with self.lock:
            self.active_job_id = None
            self.active_attempt_id = None
            self.fencing_token = None
            self.process = None
            self.lease_lost.clear()

    def active_values(self):
        with self.lock:
            return (
                self.active_job_id,
                self.active_attempt_id,
                self.fencing_token,
                self.process,
            )

    def revoke(self):
        self.lease_lost.set()
        with self.lock:
            process = self.process
        if process is not None and process.poll() is None:
            log("Lease revoked; terminating ffmpeg")
            terminate_process(process)


def terminate_process(process):
    if process.poll() is not None:
        return
    try:
        os.killpg(process.pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    try:
        process.wait(timeout=5)
        return
    except subprocess.TimeoutExpired:
        pass
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        return
    try:
        process.wait(timeout=5)
    except subprocess.TimeoutExpired:
        pass


class RuntimeProbe:
    def __init__(self, ffmpeg="ffmpeg", ffprobe="ffprobe"):
        self.ffmpeg = ffmpeg
        self.ffprobe = ffprobe
        self.encoders = self._probe_encoders()
        self.ffmpeg_version = self._probe_ffmpeg_version()
        self.arib_burn = self._probe_arib_burn()

    def _probe_encoders(self):
        wanted_hw = [
            "h264_videotoolbox",
            "hevc_videotoolbox",
            "prores_videotoolbox",
        ]
        wanted_sw = ["libx264", "libx265", "libsvtav1"]
        code, output, _ = command_output(
            [self.ffmpeg, "-hide_banner", "-encoders"], timeout=20
        )
        if code != 0:
            raise WorkerError("ffmpeg encoder probe failed")
        available = set()
        for line in output.splitlines():
            match = re.match(r"^\s*[A-Z.]{6}\s+(\S+)\s", line)
            if match:
                available.add(match.group(1))
        return {
            "hw": [encoder for encoder in wanted_hw if encoder in available],
            "sw": [encoder for encoder in wanted_sw if encoder in available],
        }

    def _probe_ffmpeg_version(self):
        code, output, _ = command_output(
            [self.ffmpeg, "-version"], timeout=10
        )
        match = re.search(r"ffmpeg version (\S+)", output)
        if code != 0 or not match:
            raise WorkerError("ffmpeg version probe failed")
        return match.group(1)

    def _probe_arib_burn(self):
        code, output, _ = command_output(
            [self.ffmpeg, "-hide_banner", "-filters"], timeout=20
        )
        if code != 0:
            return False
        return any(
            re.match(r"^\s*[.A-Z]{3}\s+libaribcaption\s", line)
            for line in output.splitlines()
        )

    def capabilities(self):
        return {
            "hw_encoders": self.encoders["hw"],
            "sw_encoders": self.encoders["sw"],
            "arib_burn": self.arib_burn,
            "presets": ["h264-compat", "hevc-10bit-archive", "av1-10bit"],
        }

    def power(self):
        code, output, _ = command_output(["/usr/bin/pmset", "-g", "batt"], timeout=10)
        if code != 0:
            return True, 100
        on_ac_power = "AC Power" in output
        match = re.search(r"\((\d+)%\)", output)
        battery_percent = int(match.group(1)) if match else 100
        return on_ac_power, battery_percent

    def thermal_throttled(self):
        code, output, _ = command_output(
            ["/usr/bin/pmset", "-g", "therm"], timeout=10
        )
        if code == 0:
            for line in output.splitlines():
                match = re.search(r"CPU_Speed_Limit\s*=\s*(\d+)", line)
                if match and int(match.group(1)) < 100:
                    return True
                if "thermal_level" in line.lower():
                    value = re.search(r"(\d+)", line)
                    if value and int(value.group(1)) > 0:
                        return True
        code, output, _ = command_output(
            ["/usr/sbin/sysctl", "-n", "machdep.xcpm.cpu_thermal_level"], timeout=10
        )
        if code == 0:
            try:
                return int(output.strip()) > 0
            except ValueError:
                pass
        return False


class EncodeWorker:
    def __init__(
        self,
        hub_url,
        token,
        worker_id,
        scratch_dir,
        allow_battery=False,
        once=False,
        runtime=None,
        heartbeat_interval=HEARTBEAT_INTERVAL_S,
        lease_interval=LEASE_INTERVAL_S,
        progress_interval=PROGRESS_INTERVAL_S,
    ):
        self.hub_url = normalize_hub_url(hub_url)
        self.client = HubClient(self.hub_url, token)
        self.worker_id = validate_worker_id(worker_id)
        self.scratch_dir = Path(scratch_dir).expanduser()
        self.allow_battery = allow_battery
        self.once = once
        self.runtime = runtime or RuntimeProbe()
        self.heartbeat_interval = heartbeat_interval
        self.lease_interval = lease_interval
        self.progress_interval = progress_interval
        self.state = WorkerState()
        self._last_eligibility = None

    def eligibility(self):
        self.scratch_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
        on_ac_power, battery_percent = self.runtime.power()
        thermal_throttled = self.runtime.thermal_throttled()
        scratch_free_bytes = shutil.disk_usage(str(self.scratch_dir)).free
        reasons = []
        if not on_ac_power and not self.allow_battery:
            reasons.append("battery_power")
        if thermal_throttled:
            reasons.append("thermal_throttled")
        if scratch_free_bytes < MIN_FREE_BYTES:
            reasons.append("insufficient_scratch")
        return {
            "eligible": not reasons,
            "ineligible_reason": ";".join(reasons),
            "on_ac_power": on_ac_power,
            "battery_percent": battery_percent,
            "scratch_free_bytes": scratch_free_bytes,
            "thermal_throttled": thermal_throttled,
        }

    def status_payload(self):
        active_job_id, active_attempt_id, fencing_token, _ = (
            self.state.active_values()
        )
        status = self.eligibility()
        status.update(
            {
                "schema_version": 1,
                "worker_id": self.worker_id,
                "platform": "darwin-arm64"
                if os.uname().sysname == "Darwin" and platform.machine() == "arm64"
                else "{}-{}".format(os.uname().sysname.lower(), platform.machine()),
                "ffmpeg_version": self.runtime.ffmpeg_version,
                "active_job_id": active_job_id,
                "active_attempt_id": active_attempt_id,
                "fencing_token": fencing_token,
                "capabilities": self.runtime.capabilities(),
            }
        )
        return status

    def _check_lease_response(self, value):
        if isinstance(value, dict) and value.get("lease_valid") is False:
            self.state.revoke()
            raise LeaseLost("Hub revoked the active lease")

    def heartbeat_once(self):
        _, response = self.client.json_request(
            "POST", "/v1/worker/heartbeat", self.status_payload()
        )
        self._check_lease_response(response)
        return response

    def send_progress(self, lease, stage, **fields):
        payload = {
            "attempt_id": lease["attempt_id"],
            "fencing_token": lease["fencing_token"],
            "stage": stage,
        }
        payload.update(fields)
        _, response = self.client.json_request(
            "POST",
            "/v1/worker/jobs/{}/progress".format(lease["job_id"]),
            payload,
        )
        self._check_lease_response(response)

    def heartbeat_loop(self):
        while not self.state.stop.wait(self.heartbeat_interval):
            if self.state.stop.is_set():
                return
            try:
                self.heartbeat_once()
            except LeaseLost:
                return
            except Exception as error:
                log("Heartbeat failed: {}".format(error))

    def request_lease(self):
        status, response = self.client.json_request(
            "POST", "/v1/worker/lease", self.status_payload()
        )
        if status == 204:
            return None
        if status != 200 or not isinstance(response, dict):
            raise WorkerError("Lease endpoint returned an invalid response")
        required = {
            "schema_version",
            "job_id",
            "attempt_id",
            "fencing_token",
            "source_size_bytes",
            "source_sha256",
            "source_ext",
            "output_container",
            "spec",
            "source_probe",
        }
        missing = sorted(required.difference(response))
        if missing:
            raise WorkerError("Lease response is missing: {}".format(", ".join(missing)))
        if response["schema_version"] != 1:
            raise WorkerError("Unsupported lease schema version")
        return response

    def download_source(self, lease, destination):
        self.send_progress(lease, "downloading", percent=0, downloaded_bytes=0)
        path = "/v1/worker/jobs/{}/source".format(lease["job_id"])
        headers = {"X-Fencing-Token": lease["fencing_token"]}
        retries = 0
        expected_size = int(lease["source_size_bytes"])
        while retries < DOWNLOAD_RETRIES:
            if self.state.lease_lost.is_set():
                raise LeaseLost("Download stopped after lease revocation")
            offset = destination.stat().st_size if destination.exists() else 0
            request_headers = dict(headers)
            if offset:
                request_headers["Range"] = "bytes={}-".format(offset)
            try:
                response = self.client.request(
                    "GET", path, headers=request_headers, raw_data=None
                )
                if response.status == 200 and offset:
                    destination.write_bytes(b"")
                    offset = 0
                elif response.status not in (200, 206):
                    response.close()
                    raise WorkerError(
                        "Source download returned HTTP {}".format(response.status)
                    )
                with open(destination, "ab") as output:
                    while True:
                        block = response.read(1024 * 1024)
                        if not block:
                            break
                        output.write(block)
                response.close()
                actual_size = destination.stat().st_size
                if actual_size > expected_size:
                    raise WorkerError(
                        "Downloaded source exceeded expected size"
                    )
                if actual_size == expected_size:
                    retries = 0
                    break
                retries += 1
                if retries >= DOWNLOAD_RETRIES:
                    break
                time.sleep(min(2**retries, 10))
            except HubHTTPError as error:
                if error.status not in (408, 429, 500, 502, 503, 504):
                    raise
                retries += 1
                if retries >= DOWNLOAD_RETRIES:
                    raise
                time.sleep(min(2**retries, 10))
            except HubUnavailable:
                retries += 1
                if retries >= DOWNLOAD_RETRIES:
                    raise
                time.sleep(min(2**retries, 10))
            except (http.client.IncompleteRead, TimeoutError):
                retries += 1
                if retries >= DOWNLOAD_RETRIES:
                    raise
                time.sleep(min(2**retries, 10))
        actual_size = destination.stat().st_size
        if actual_size != expected_size:
            raise WorkerError(
                "Downloaded source size mismatch: {} != {}".format(
                    actual_size, expected_size
                )
            )
        actual_hash = sha256_file(destination)
        if actual_hash != str(lease["source_sha256"]).lower():
            raise WorkerError("Downloaded source SHA-256 mismatch")
        self.send_progress(
            lease, "downloading", percent=100, downloaded_bytes=actual_size
        )

    def build_ffmpeg_args(self, lease, source, output_path):
        spec = lease["spec"]
        if not isinstance(spec, dict):
            raise WorkerError("Lease spec must be an object")
        preset = spec.get("preset")
        quality = spec.get("quality")
        if preset not in self.runtime.capabilities()["presets"]:
            raise WorkerError("Unsupported preset: {}".format(preset))
        if quality not in ("throughput", "balanced", "reference"):
            raise WorkerError("Unsupported quality: {}".format(quality))
        on_ac_power, _ = self.runtime.power()
        if not on_ac_power and (
            preset == "av1-10bit" or quality == "reference"
        ):
            raise WorkerError("battery_cpu_preset_refused")

        arguments = [
            self.runtime.ffmpeg,
            "-nostdin",
            "-hide_banner",
            "-y",
            "-i",
            str(source),
            "-map",
            "0:v:0",
            "-map",
            "0:a?",
        ]
        subtitles = spec.get("subtitles", "copy")
        if subtitles == "copy":
            arguments.extend(["-map", "0:s?"])
        elif subtitles != "none":
            raise WorkerError("Unsupported subtitles mode: {}".format(subtitles))

        max_width = spec.get("max_width")
        if max_width is not None:
            try:
                max_width = int(max_width)
            except (TypeError, ValueError):
                raise WorkerError("max_width must be an integer or null")
            if max_width < 2:
                raise WorkerError("max_width must be at least 2")
            arguments.extend(["-vf", "scale='min(iw,{})':-2".format(max_width)])

        if preset == "h264-compat":
            if quality == "reference":
                arguments.extend(
                    [
                        "-c:v",
                        "libx264",
                        "-preset",
                        "slow",
                        "-crf",
                        "19",
                        "-pix_fmt",
                        "yuv420p",
                    ]
                )
            else:
                arguments.extend(
                    [
                        "-c:v",
                        "h264_videotoolbox",
                        "-profile:v",
                        "high",
                        "-pix_fmt",
                        "yuv420p",
                        "-q:v",
                        "58" if quality == "throughput" else "65",
                    ]
                )
        elif preset == "hevc-10bit-archive":
            if quality == "reference":
                arguments.extend(
                    [
                        "-c:v",
                        "libx265",
                        "-preset",
                        "slow",
                        "-crf",
                        "20",
                        "-pix_fmt",
                        "yuv420p10le",
                    ]
                )
            else:
                arguments.extend(
                    [
                        "-c:v",
                        "hevc_videotoolbox",
                        "-profile:v",
                        "main10",
                        "-pix_fmt",
                        "p010le",
                        "-tag:v",
                        "hvc1",
                        "-q:v",
                        "58" if quality == "throughput" else "65",
                    ]
                )
        else:
            settings = {
                "throughput": ("8", "28"),
                "balanced": ("6", "26"),
                "reference": ("4", "23"),
            }[quality]
            arguments.extend(
                [
                    "-c:v",
                    "libsvtav1",
                    "-pix_fmt",
                    "yuv420p10le",
                    "-preset",
                    settings[0],
                    "-crf",
                    settings[1],
                ]
            )

        audio = spec.get("audio", "copy")
        if audio == "copy":
            arguments.extend(["-c:a", "copy"])
        elif audio == "aac-192k":
            arguments.extend(["-c:a", "aac", "-b:a", "192k"])
        elif audio == "flac":
            arguments.extend(["-c:a", "flac"])
        else:
            raise WorkerError("Unsupported audio mode: {}".format(audio))

        container = str(lease["output_container"]).lower()
        if subtitles == "copy":
            if container == "mp4":
                arguments.extend(["-c:s", "mov_text"])
            elif container == "mkv":
                arguments.extend(["-c:s", "copy"])
            else:
                arguments.extend(["-c:s", "copy"])
        else:
            arguments.append("-sn")
        if container == "mp4":
            arguments.extend(["-movflags", "+faststart"])
        arguments.extend(["-progress", "pipe:1", str(output_path)])
        return arguments

    def backend_for(self, arguments):
        if "hevc_videotoolbox" in arguments:
            return "hevc_videotoolbox"
        if "h264_videotoolbox" in arguments:
            return "h264_videotoolbox"
        try:
            return arguments[arguments.index("-c:v") + 1]
        except (ValueError, IndexError):
            return "unknown"

    def encode(self, lease, arguments, output_path):
        process = subprocess.Popen(
            ["/usr/bin/nice", "-n", "10"] + arguments,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            start_new_session=True,
            bufsize=1,
        )
        self.state.attach_process(process)
        stdout_queue = queue.Queue()
        stderr_lines = []

        def read_stdout():
            assert process.stdout is not None
            for line in process.stdout:
                stdout_queue.put(line)

        def read_stderr():
            assert process.stderr is not None
            for line in process.stderr:
                stderr_lines.append(line)
                if len(stderr_lines) > 200:
                    del stderr_lines[:100]

        stdout_thread = threading.Thread(target=read_stdout, daemon=True)
        stderr_thread = threading.Thread(target=read_stderr, daemon=True)
        stdout_thread.start()
        stderr_thread.start()

        backend = self.backend_for(arguments)
        duration_s = float(lease.get("source_probe", {}).get("duration_s") or 0)
        last_progress = 0.0
        last_advance = time.monotonic()
        last_size = -1
        last_out_time = -1
        pending = {}
        self.send_progress(
            lease,
            "encoding",
            percent=0,
            fps=0,
            speed="0x",
            encoded_bytes=0,
            backend=backend,
        )
        while process.poll() is None:
            if self.state.lease_lost.is_set():
                terminate_process(process)
                raise LeaseLost("Encode stopped after lease revocation")
            got_line = False
            try:
                line = stdout_queue.get(timeout=0.5)
                got_line = True
                key, separator, value = line.rstrip("\n").partition("=")
                if separator:
                    pending[key] = value
                    if key == "progress":
                        out_time = int(pending.get("out_time_us", "0") or 0)
                        if out_time > last_out_time:
                            last_out_time = out_time
                            last_advance = time.monotonic()
                        percent = (
                            min(100.0, (out_time / 1_000_000) / duration_s * 100)
                            if duration_s > 0
                            else 0.0
                        )
                        pending["percent"] = round(percent, 2)
                        if time.monotonic() - last_progress >= self.progress_interval:
                            self._report_ffmpeg_progress(
                                lease, output_path, backend, pending
                            )
                            last_progress = time.monotonic()
                        pending = {}
            except queue.Empty:
                pass

            try:
                size = output_path.stat().st_size
            except FileNotFoundError:
                size = 0
            if size > last_size:
                last_size = size
                last_advance = time.monotonic()
            if got_line:
                continue
            if time.monotonic() - last_advance >= ZERO_PROGRESS_TIMEOUT_S:
                terminate_process(process)
                raise WorkerError("watchdog_zero_progress_120s")

        stdout_thread.join(timeout=1)
        stderr_thread.join(timeout=1)
        if process.stdout is not None:
            process.stdout.close()
        if process.stderr is not None:
            process.stderr.close()
        if self.state.lease_lost.is_set():
            raise LeaseLost("Encode stopped after lease revocation")
        if process.returncode != 0:
            detail = "".join(stderr_lines).strip().splitlines()
            raise WorkerError(
                "ffmpeg exited {}: {}".format(
                    process.returncode, detail[-1] if detail else "no diagnostic"
                )
            )
        self._report_ffmpeg_progress(
            lease,
            output_path,
            backend,
            {"percent": 100, "fps": 0, "speed": pending.get("speed", "0x")},
        )

    def _report_ffmpeg_progress(self, lease, output_path, backend, values):
        try:
            encoded_bytes = output_path.stat().st_size
        except FileNotFoundError:
            encoded_bytes = 0
        self.send_progress(
            lease,
            "encoding",
            percent=values.get("percent", 0),
            fps=float(values.get("fps", 0) or 0),
            speed=values.get("speed", "0x"),
            encoded_bytes=encoded_bytes,
            backend=backend,
        )

    def verify_output(self, output_path):
        code, output, error = command_output(
            [
                self.runtime.ffprobe,
                "-v",
                "error",
                "-show_streams",
                "-show_format",
                "-of",
                "json",
                str(output_path),
            ],
            timeout=30,
        )
        if code != 0:
            raise WorkerError("ffprobe rejected encoded output: {}".format(error.strip()))
        try:
            probe = json.loads(output)
        except json.JSONDecodeError as error:
            raise WorkerError("ffprobe returned invalid JSON") from error
        if not any(stream.get("codec_type") == "video" for stream in probe["streams"]):
            raise WorkerError("Encoded output has no video stream")
        return probe

    def upload_artifact(self, lease, artifact):
        artifact_bytes = artifact.stat().st_size
        digest = sha256_file(artifact)
        headers = {
            "X-Attempt-Id": str(lease["attempt_id"]),
            "X-Fencing-Token": lease["fencing_token"],
            "X-Artifact-Sha256": digest,
            "Content-Length": str(artifact_bytes),
            "Content-Type": "application/octet-stream",
        }
        with open(artifact, "rb") as handle:
            response = self.client.request(
                "PUT",
                "/v1/worker/jobs/{}/artifact".format(lease["job_id"]),
                raw_data=handle,
                headers=headers,
            )
            try:
                body = response.read()
                if response.status not in (200, 201, 204):
                    raise WorkerError(
                        "Artifact upload returned HTTP {}".format(response.status)
                    )
            finally:
                response.close()
        return digest, artifact_bytes, body

    def complete_job(self, lease, artifact, backend, arguments, encode_duration_s):
        digest = sha256_file(artifact)
        artifact_bytes = artifact.stat().st_size
        self.upload_artifact(lease, artifact)
        _, response = self.client.json_request(
            "POST",
            "/v1/worker/jobs/{}/complete".format(lease["job_id"]),
            {
                "attempt_id": lease["attempt_id"],
                "fencing_token": lease["fencing_token"],
                "artifact_sha256": digest,
                "artifact_bytes": artifact_bytes,
                "backend": backend,
                "encode_duration_s": round(encode_duration_s, 3),
                "ffmpeg_args_redacted": arguments,
            },
        )
        self._check_lease_response(response)

    def fail_job(self, lease, reason, retriable=True):
        try:
            _, response = self.client.json_request(
                "POST",
                "/v1/worker/jobs/{}/fail".format(lease["job_id"]),
                {
                    "attempt_id": lease["attempt_id"],
                    "fencing_token": lease["fencing_token"],
                    "retriable": retriable,
                    "reason": reason,
                },
            )
            self._check_lease_response(response)
        except LeaseLost:
            pass
        except Exception as error:
            log("Failed to report job failure: {}".format(error))

    def execute_lease(self, lease):
        self.state.start_attempt(lease)
        safe_job_id = re.sub(r"[^a-zA-Z0-9_.-]", "_", str(lease["job_id"]))
        attempt_dir = self.scratch_dir / "{}-attempt-{}".format(
            safe_job_id, lease["attempt_id"]
        )
        attempt_dir.mkdir(parents=True, exist_ok=False, mode=0o700)
        try:
            source_ext = str(lease.get("source_ext", ".bin"))
            if not re.fullmatch(r"\.[A-Za-z0-9]{1,8}", source_ext):
                raise WorkerError("Invalid source_ext")
            source = attempt_dir / ("source" + source_ext)
            container = str(lease["output_container"]).lower()
            if not re.fullmatch(r"[a-z0-9]{2,8}", container):
                raise WorkerError("Invalid output_container")
            artifact = attempt_dir / ("artifact." + container)
            self.download_source(lease, source)
            arguments = self.build_ffmpeg_args(lease, source, artifact)
            backend = self.backend_for(arguments)
            started = time.monotonic()
            self.encode(lease, arguments, artifact)
            encode_duration_s = time.monotonic() - started
            self.verify_output(artifact)
            if self.state.lease_lost.is_set():
                raise LeaseLost("Lease revoked before artifact upload")
            self.complete_job(
                lease, artifact, backend, arguments, encode_duration_s
            )
            log("Completed {} attempt {}".format(lease["job_id"], lease["attempt_id"]))
        finally:
            process = self.state.active_values()[3]
            if process is not None:
                terminate_process(process)
                if process.stdout is not None:
                    process.stdout.close()
                if process.stderr is not None:
                    process.stderr.close()
            shutil.rmtree(attempt_dir, ignore_errors=True)
            self.state.finish_attempt()

    def run(self):
        heartbeat = threading.Thread(target=self.heartbeat_loop, daemon=True)
        heartbeat.start()
        backoff = self.lease_interval
        try:
            try:
                self.heartbeat_once()
            except Exception as error:
                log("Initial heartbeat failed: {}".format(error))
            while not self.state.stop.is_set():
                payload = self.status_payload()
                self._last_eligibility = payload["eligible"]
                if not payload["eligible"]:
                    self.state.stop.wait(self.lease_interval)
                    continue
                try:
                    lease = self.request_lease()
                    if lease is None:
                        self.state.stop.wait(self.lease_interval)
                        backoff = self.lease_interval
                        continue
                    try:
                        self.execute_lease(lease)
                    except LeaseLost:
                        log("Discarded lease without artifact upload")
                    except Exception as error:
                        reason = str(error)
                        log("Job failed: {}".format(reason))
                        self.fail_job(lease, reason, retriable=True)
                    if self.once:
                        return
                    backoff = self.lease_interval
                except HubUnavailable as error:
                    log("Hub unavailable: {}; retrying in {}s".format(error, backoff))
                    self.state.stop.wait(backoff)
                    backoff = min(backoff * 2, 30)
                except WorkerError as error:
                    log("Lease failed: {}".format(error))
                    self.state.stop.wait(self.lease_interval)
                    backoff = self.lease_interval
        finally:
            self.state.stop.set()
            heartbeat.join(timeout=5)


def load_config(path):
    config = read_json_file(path)
    return config if isinstance(config, dict) else {}


def register(args):
    config_path = Path(args.config_file).expanduser()
    token_path = Path(args.token_file).expanduser()
    if args.token_stdin:
        token = sys.stdin.readline().rstrip("\r\n")
    else:
        token = getpass.getpass("Paladin encode worker token: ")
    if not token or "\n" in token or "\r" in token:
        raise WorkerError("Token must be one nonempty line")
    write_token(token_path, token)
    config = {
        "hub_url": normalize_hub_url(args.hub_url),
        "worker_id": validate_worker_id(args.worker_id),
        "scratch_dir": str(Path(args.scratch_dir).expanduser()),
        "allow_battery": bool(args.allow_battery),
    }
    atomic_json_write(config_path, config)
    os.chmod(config_path, 0o600)
    client = HubClient(config["hub_url"])
    status, body = client.json_request(
        "GET", "/v1/worker/health", authenticated=False
    )
    if status != 200:
        raise WorkerError("Hub health check returned HTTP {}".format(status))
    print(
        json.dumps(
            {
                "worker_id": config["worker_id"],
                "hub_url": config["hub_url"],
                "health": body,
                "token_file": str(token_path),
            },
            sort_keys=True,
        )
    )


def resolved_run_config(args):
    config = load_config(args.config_file)
    hub_url = args.hub_url or config.get("hub_url") or DEFAULT_HUB_URL
    worker_id = args.worker_id or config.get("worker_id") or default_worker_id()
    scratch_dir = (
        args.scratch_dir
        or config.get("scratch_dir")
        or str(DEFAULT_SCRATCH_DIR)
    )
    allow_battery = (
        args.allow_battery
        if args.allow_battery is not None
        else bool(config.get("allow_battery", False))
    )
    return {
        "hub_url": normalize_hub_url(hub_url),
        "worker_id": validate_worker_id(worker_id),
        "scratch_dir": scratch_dir,
        "allow_battery": allow_battery,
    }


def build_parser():
    parser = argparse.ArgumentParser(prog="mana-encode-worker")
    subparsers = parser.add_subparsers(dest="command", required=True)

    register_parser = subparsers.add_parser("register")
    register_parser.add_argument("--hub-url", default=DEFAULT_HUB_URL)
    register_parser.add_argument("--worker-id", default=default_worker_id())
    register_parser.add_argument("--scratch-dir", default=str(DEFAULT_SCRATCH_DIR))
    register_parser.add_argument("--token-file", default=str(DEFAULT_TOKEN_FILE))
    register_parser.add_argument("--config-file", default=str(DEFAULT_CONFIG_FILE))
    register_parser.add_argument("--allow-battery", action="store_true")
    register_parser.add_argument("--token-stdin", action="store_true")
    register_parser.set_defaults(function=register)

    for name in ("run", "probe", "health"):
        command = subparsers.add_parser(name)
        command.add_argument("--hub-url")
        command.add_argument("--worker-id")
        command.add_argument("--scratch-dir")
        command.add_argument("--token-file", default=str(DEFAULT_TOKEN_FILE))
        command.add_argument("--config-file", default=str(DEFAULT_CONFIG_FILE))
        command.add_argument(
            "--allow-battery", action="store_true", dest="allow_battery", default=None
        )
        command.add_argument(
            "--ffmpeg", default=os.environ.get("MANA_FFMPEG", "ffmpeg")
        )
        command.add_argument(
            "--ffprobe", default=os.environ.get("MANA_FFPROBE", "ffprobe")
        )
        if name == "run":
            command.add_argument("--once", action="store_true")
            command.add_argument(
                "--heartbeat-interval",
                type=float,
                default=HEARTBEAT_INTERVAL_S,
            )
            command.add_argument(
                "--lease-interval", type=float, default=LEASE_INTERVAL_S
            )
            command.add_argument(
                "--progress-interval",
                type=float,
                default=PROGRESS_INTERVAL_S,
            )
    return parser


def main(argv=None):
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.command == "register":
        args.function(args)
        return 0
    config = resolved_run_config(args)
    if args.command == "health":
        client = HubClient(config["hub_url"])
        status, body = client.json_request(
            "GET", "/v1/worker/health", authenticated=False
        )
        print(json.dumps({"status": status, "body": body}, sort_keys=True))
        return 0
    runtime = RuntimeProbe(args.ffmpeg, args.ffprobe)
    if args.command == "probe":
        worker = EncodeWorker(
            config["hub_url"],
            read_token(args.token_file),
            config["worker_id"],
            config["scratch_dir"],
            config["allow_battery"],
            runtime=runtime,
        )
        print(json.dumps(worker.status_payload(), sort_keys=True))
        return 0
    worker = EncodeWorker(
        config["hub_url"],
        read_token(args.token_file),
        config["worker_id"],
        config["scratch_dir"],
        config["allow_battery"],
        once=args.once,
        runtime=runtime,
        heartbeat_interval=args.heartbeat_interval,
        lease_interval=args.lease_interval,
        progress_interval=args.progress_interval,
    )
    worker.run()
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except KeyboardInterrupt:
        raise SystemExit(130)
    except (WorkerError, OSError, ValueError) as error:
        print("encode-worker: {}".format(error), file=sys.stderr)
        raise SystemExit(1)
