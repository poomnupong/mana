import importlib.util
import io
from pathlib import Path
import tempfile
import unittest


MODULE_PATH = Path(__file__).parents[1] / "hermes_encode.py"
SPEC = importlib.util.spec_from_file_location("hermes_encode", MODULE_PATH)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class FFmpegArgsTests(unittest.TestCase):
    def test_accepts_codec_filter_map_and_metadata_args(self):
        args = ["-map", "0:v:0", "-map", "0:a?", "-map", "0:s?", "-c:v",
                "hevc_videotoolbox", "-profile:v", "main10", "-pix_fmt", "p010le",
                "-q:v", "65", "-tag:v", "hvc1", "-c:a", "copy", "-c:s", "copy",
                "-vf", "scale=1280:-2,format=yuv420p", "-metadata", "title=test", "-an"]
        import json
        self.assertEqual(MODULE.validate_args(json.dumps(args)), args)

    def test_rejects_file_network_path_and_filter_sources(self):
        rejected = [
            ["input.mp4"], ["-i", "input.mp4"], ["-y"], ["-c:v", "file:input"],
            ["-c:v", "http:example"], ["-vf", "movie=/tmp/input.mp4"],
            ["-af", "amovie=pipe:0"], ["-metadata", "../title"],
            ["-filter_complex_script", "script.txt"], ["-vf", "subtitles=input.ass"],
            ["-vf", "lut3d=file=secret.cube"], ["-vf", "drawtext=fontfile=secret.ttf"],
            ["-c:v"], ["-unknown", "x"], [42],
        ]
        import json
        for args in rejected:
            with self.subTest(args=args), self.assertRaises(MODULE.RequestError):
                MODULE.validate_args(json.dumps(args))

    def test_rejects_non_array_json(self):
        for raw in ("", "not-json", "{}", "null", '["-vf",null]'):
            with self.subTest(raw=raw), self.assertRaises(MODULE.RequestError):
                MODULE.validate_args(raw)


class BodyReaderTests(unittest.TestCase):
    def make_handler(self, body, length=None, transfer=None):
        handler = MODULE.Handler.__new__(MODULE.Handler)
        handler.rfile = io.BytesIO(body)
        handler.headers = {}
        if length is not None:
            handler.headers["Content-Length"] = str(length)
        if transfer is not None:
            handler.headers["Transfer-Encoding"] = transfer
        handler.ensure_space = lambda received, expected=None: None
        return handler

    def test_reads_content_length_body(self):
        handler = self.make_handler(b"video bytes", length=11)
        with tempfile.TemporaryDirectory() as work:
            destination = Path(work) / "input.mp4"
            handler.copy_body(destination)
            self.assertEqual(destination.read_bytes(), b"video bytes")

    def test_reads_chunked_body_and_trailers(self):
        handler = self.make_handler(b"5\r\nvideo\r\n6\r\n bytes\r\n0\r\nX-Test: ok\r\n\r\n",
                                    transfer="chunked")
        with tempfile.TemporaryDirectory() as work:
            destination = Path(work) / "input.mkv"
            handler.copy_body(destination)
            self.assertEqual(destination.read_bytes(), b"video bytes")

    def test_rejects_incomplete_chunked_body(self):
        for body in (b"5\r\nbad", b"-1\r\nx\r\n0\r\n\r\n"):
            handler = self.make_handler(body, transfer="chunked")
            with tempfile.TemporaryDirectory() as work, self.assertRaises(MODULE.RequestError):
                handler.copy_body(Path(work) / "input.mkv")


if __name__ == "__main__":
    unittest.main()
