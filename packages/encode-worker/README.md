# Mana encode worker

`mana encode-worker` is Mana's outbound-only Paladin v1 worker. The LaunchAgent
reads its bearer token from
`~/.config/mana/encode-worker.token` (mode `0600`) and registration settings from
`~/.local/state/mana/companions/encode-worker/config.json`.

Register interactively:

```bash
mana encode-worker register
```

Automation may pipe one token line to
`mana encode-worker register --token-stdin`. `--hub-url` and `--worker-id` apply
at registration time. Registration accepts only `http://` or `https://`
endpoints and derives the worker ID from the Mac hostname by default.

The worker dynamically advertises installed VideoToolbox and software encoders,
reports power, thermal and scratch state, leases one job at a time, downloads by
HTTP Range, verifies source and artifact SHA-256 values, and always removes its
per-attempt scratch directory. A heartbeat or progress response revoking the
fencing token terminates `ffmpeg` before artifact upload.

The worker requires AC power unless registered with `--allow-battery`. Battery
operation can lease VideoToolbox jobs but rejects AV1 and reference CPU presets.

Development checks:

```bash
python3 -m unittest discover -s packages/encode-worker/tests -p 'test_*.py'
packages/encode-worker/scripts/macos-smoke-test.py
```

The smoke test creates a two-second synthetic source, runs an in-process mock
v1 hub under `/tmp`, exercises a Range retry and lease revocation, and verifies
real `h264_videotoolbox` plus 10-bit `hevc_videotoolbox` artifacts. It does not
touch live Mana services or a real Paladin hub.
