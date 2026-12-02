#!/usr/bin/env python3
import argparse
import functools
import hashlib
import ipaddress
import json
import os
import re
import shutil
import socket
import subprocess
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit
GIB = 1024**3
INPUT_EXTS = {".mkv", ".mp4", ".mov", ".ts", ".m2ts", ".avi", ".webm", ".3g2", ".mpg"}
OUTPUT_EXTS = {".mkv", ".mp4", ".mov"}
DESIRED_ENCODERS = ("h264_videotoolbox", "hevc_videotoolbox", "prores_videotoolbox",
                    "libsvtav1", "libx264", "libx265")
SAFE_OPTIONS = {"-map", "-profile:v", "-pix_fmt", "-q:v", "-b:v", "-maxrate", "-bufsize",
                "-crf", "-preset", "-g", "-tag:v", "-vf", "-af", "-fps_mode", "-r", "-b:a",
                "-ac", "-ar", "-sn", "-an", "-dn", "-movflags", "-metadata", "-ss", "-t",
                "-to", "-svtav1-params", "-x265-params", "-x264-params"}
SAFE_PATTERNS = tuple(re.compile(pattern) for pattern in
                      (r"^-c:[vas](?::\d+)?$", r"^-codec:[vas](?::\d+)?$", r"^-disposition:[vas](?::\d+)?$"))
NO_VALUE_OPTIONS = {"-sn", "-an", "-dn"}
DANGEROUS = ("file:", "file=", "filename=", "fontfile=", "url=", "http:", "https:", "tcp:",
             "udp:", "pipe:", "-i", "-y", "-n", "-f", "-filter_script",
             "-filter_complex_script", "-passlogfile", "-sdp_file", "-dump_attachment", "-attach")
ENCODE_LOCK = threading.BoundedSemaphore(1)
class RequestError(Exception):
    def __init__(self, status, error):
        super().__init__(error); self.status, self.error = status, error
def validate_args(raw):
    try:
        args = json.loads("[]" if raw is None else raw)
    except (TypeError, json.JSONDecodeError) as exc:
        raise RequestError(400, "invalid_ffmpeg_args") from exc
    if not isinstance(args, list) or not all(isinstance(item, str) and item for item in args):
        raise RequestError(400, "invalid_ffmpeg_args")
    result, index = [], 0
    while index < len(args):
        flag = args[index]
        if not flag.startswith("-") or (flag not in SAFE_OPTIONS and
                                        not any(pattern.fullmatch(flag) for pattern in SAFE_PATTERNS)):
            raise RequestError(400, "invalid_ffmpeg_args")
        result.append(flag)
        if flag in NO_VALUE_OPTIONS:
            index += 1
            continue
        if index + 1 >= len(args):
            raise RequestError(400, "invalid_ffmpeg_args")
        value = args[index + 1]
        low_value = value.lower()
        if (not value or "/" in value or ".." in value
                or any(item in low_value for item in DANGEROUS)
                or flag in {"-vf", "-af"}
                and any(item in low_value for item in ("movie=", "amovie=", "subtitles=", "ass="))):
            raise RequestError(400, "invalid_ffmpeg_args")
        result.append(value)
        index += 2
    return result
def scratch_root(): return Path(os.environ.get("HERMES_ENCODE_SCRATCH", "~/.cache/mana/hermes-encode")).expanduser()
def terminate_process(process):
    process.terminate()
    try:
        process.wait(timeout=5)
    except subprocess.TimeoutExpired:
        process.kill(); process.wait()
def power_status():
    result = subprocess.run(["/usr/bin/pmset", "-g", "batt"],
                            capture_output=True, text=True, check=False)
    output = result.stdout if result.returncode == 0 else ""
    match = re.search(r"(\d+)%", output)
    return "AC Power" in output, int(match.group(1)) if match else 0
@functools.lru_cache(maxsize=1)
def ffmpeg_info():
    version_result = subprocess.run([FFMPEG, "-version"], capture_output=True, text=True, check=False)
    encoders_result = subprocess.run([FFMPEG, "-hide_banner", "-encoders"],
                                     capture_output=True, text=True, check=False)
    match = re.search(r"ffmpeg version (\S+)", version_result.stdout)
    encoders = [name for name in DESIRED_ENCODERS if re.search(rf"\b{re.escape(name)}\b", encoders_result.stdout)]
    return (match.group(1) if match else "unknown"), encoders
class Handler(BaseHTTPRequestHandler):
    protocol_version, server_version = "HTTP/1.1", "mana-hermes-encode"
    def log_message(self, fmt, *args): print(f"{self.address_string()} - {fmt % args}", flush=True)
    def reply_json(self, status, payload):
        body = json.dumps(payload, separators=(",", ":")).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass
        self.close_connection = True
    def ensure_space(self, received, expected=None):
        required = max(expected * 2 + GIB if expected is not None else 0, received * 2 + GIB, 4 * GIB)
        if shutil.disk_usage(scratch_root()).free < required: raise RequestError(507, "insufficient_scratch_space")
    def copy_body(self, destination):
        transfer = self.headers.get("Transfer-Encoding", "").lower()
        length = self.headers.get("Content-Length")
        if (transfer and transfer != "chunked") or (transfer and length): raise RequestError(400, "invalid_request_body")
        total = 0
        with destination.open("wb") as output:
            if transfer == "chunked":
                while True:
                    line = self.rfile.readline(65537)
                    if not line.endswith(b"\r\n") or len(line) > 65536: raise RequestError(400, "invalid_chunked_body")
                    try:
                        size = int(line[:-2].split(b";", 1)[0], 16)
                    except ValueError as exc: raise RequestError(400, "invalid_chunked_body") from exc
                    if size < 0: raise RequestError(400, "invalid_chunked_body")
                    if size == 0:
                        while True:
                            trailer = self.rfile.readline(65537)
                            if trailer == b"\r\n":
                                return
                            if not trailer.endswith(b"\r\n") or len(trailer) > 65536:
                                raise RequestError(400, "invalid_chunked_body")
                    self.ensure_space(total, total + size)
                    remaining = size
                    while remaining:
                        block = self.rfile.read(min(1024**2, remaining))
                        if not block:
                            raise RequestError(400, "invalid_chunked_body")
                        output.write(block)
                        total += len(block)
                        remaining -= len(block)
                    if self.rfile.read(2) != b"\r\n": raise RequestError(400, "invalid_chunked_body")
            else:
                if length is None or not length.isdecimal(): raise RequestError(411, "content_length_required")
                expected = int(length)
                self.ensure_space(0, expected)
                while total < expected:
                    block = self.rfile.read(min(1024**2, expected - total))
                    if not block:
                        raise RequestError(400, "incomplete_request_body")
                    output.write(block)
                    total += len(block)
    def client_gone(self):
        try:
            return self.connection.recv(1, socket.MSG_PEEK | socket.MSG_DONTWAIT) == b""
        except (BlockingIOError, InterruptedError):
            return False
        except OSError:
            return True
    def run_ffmpeg(self, source, output, args, stderr_path):
        command = [NICE, "-n", "10", FFMPEG, "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
                   "-i", str(source), *args, str(output)]
        with stderr_path.open("wb") as stderr:
            process = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=stderr)
            signature, changed_at = None, time.monotonic()
            while process.poll() is None:
                current = (output.exists(), output.stat().st_size if output.exists() else 0,
                           output.stat().st_mtime_ns if output.exists() else 0)
                if current != signature:
                    signature, changed_at = current, time.monotonic()
                if self.client_gone():
                    terminate_process(process)
                    raise ConnectionError("client_disconnected")
                if time.monotonic() - changed_at >= 120:
                    terminate_process(process)
                    raise RequestError(504, "ffmpeg_watchdog_timeout")
                time.sleep(0.25)
            return process.returncode
    def do_GET(self):
        if urlsplit(self.path).path not in {"/health", "/status"}: return self.reply_json(404, {"ok": False, "error": "not_found"})
        idle = ENCODE_LOCK.acquire(blocking=False)
        if idle: ENCODE_LOCK.release()
        on_ac, percent = power_status()
        version, encoders = ffmpeg_info()
        root = scratch_root()
        root.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.reply_json(200, {"ok": True, "service": "mana-hermes-encode", "idle": idle,
                              "on_ac_power": on_ac, "battery_percent": percent,
                              "scratch_free_bytes": shutil.disk_usage(root).free,
                              "ffmpeg_version": version, "encoders": encoders})
    def do_POST(self):
        if urlsplit(self.path).path != "/encode": return self.reply_json(404, {"ok": False, "error": "not_found"})
        if not ENCODE_LOCK.acquire(blocking=False):
            return self.reply_json(429, {"ok": False, "error": "busy"})
        try:
            on_ac, _ = power_status()
            allow_battery = self.headers.get("X-Allow-Battery", "0") == "1"
            args = validate_args(self.headers.get("X-FFmpeg-Args", "[]"))
            if not on_ac and (not allow_battery or {"libsvtav1", "libx265"} & set(args)):
                return self.reply_json(503, {"ok": False, "error": "on_battery_power"})
            input_ext = self.headers.get("X-Input-Ext", ".mkv").lower()
            output_ext = self.headers.get("X-Output-Ext", ".mkv").lower()
            if input_ext not in INPUT_EXTS or output_ext not in OUTPUT_EXTS:
                raise RequestError(400, "invalid_extension")
            started, root = time.monotonic(), scratch_root()
            root.mkdir(mode=0o700, parents=True, exist_ok=True)
            self.ensure_space(0)
            with tempfile.TemporaryDirectory(prefix="job-", dir=root) as work:
                source, output = Path(work) / f"input{input_ext}", Path(work) / f"output{output_ext}"
                stderr = Path(work) / "ffmpeg.stderr"
                self.copy_body(source)
                if (self.run_ffmpeg(source, output, args, stderr) != 0
                        or not output.exists() or output.stat().st_size == 0):
                    tail = stderr.read_text(errors="replace")[-4000:].replace(str(root), "<scratch>")
                    return self.reply_json(422, {"ok": False, "error": "ffmpeg_failed", "stderr": tail})
                digest = hashlib.sha256()
                with output.open("rb") as encoded:
                    while block := encoded.read(1024**2):
                        digest.update(block)
                self.send_response(200); self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(output.stat().st_size))
                self.send_header("X-Output-Sha256", digest.hexdigest())
                self.send_header("X-Encode-Duration-Seconds", f"{time.monotonic() - started:.3f}")
                self.send_header("Connection", "close")
                self.end_headers()
                try:
                    with output.open("rb") as encoded:
                        while block := encoded.read(1024**2):
                            self.wfile.write(block)
                except (BrokenPipeError, ConnectionResetError):
                    pass
                self.close_connection = True
        except RequestError as exc:
            self.reply_json(exc.status, {"ok": False, "error": exc.error})
        except ConnectionError:
            self.close_connection = True
        except (OSError, subprocess.SubprocessError) as exc:
            self.log_error("encode failure: %s", exc)
            self.reply_json(500, {"ok": False, "error": "internal_error"})
        finally:
            ENCODE_LOCK.release()
def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--bind", required=True)
    parser.add_argument("--port", type=int, default=8766)
    args = parser.parse_args()
    address = ipaddress.ip_address(args.bind)
    loopback = address.is_loopback and os.environ.get("HERMES_ENCODE_ALLOW_LOOPBACK") == "1"
    if address not in ipaddress.ip_network("100.64.0.0/10") and not loopback: parser.error("--bind must be a Tailscale IPv4 address")
    if not 1 <= args.port <= 65535: parser.error("--port must be between 1 and 65535")
    scratch_root().mkdir(mode=0o700, parents=True, exist_ok=True)
    server = ThreadingHTTPServer((args.bind, args.port), Handler)
    server.daemon_threads = True
    print(f"mana-hermes-encode listening on {args.bind}:{args.port}", flush=True)
    server.serve_forever()
FFMPEG, NICE = os.environ.get("HERMES_ENCODE_FFMPEG", shutil.which("ffmpeg") or "ffmpeg"), os.environ.get("HERMES_ENCODE_NICE", shutil.which("nice") or "nice")
if __name__ == "__main__":
    main()
