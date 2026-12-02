# Hermes macOS encode

Mana-owned, stateless macOS FFmpeg appliance for Hermes. It is installed and
controlled with `mana hermes-encode`, binds only to the host's Tailscale IPv4
address on port 8766, and never installs or starts a live service during source
preparation.

## API

`GET /health` and `GET /status` report service, power, scratch and codec state.
`POST /encode` accepts raw video bytes and synchronously streams the encoded
output. Requests use `X-Input-Ext`, `X-Output-Ext`, a JSON-array
`X-FFmpeg-Args` header and optional `X-Allow-Battery: 1`.

The argument parser accepts only codec, stream-map, filter, timing, quality and
metadata options. Inputs and network/file protocols are never accepted. A
process-wide semaphore admits one encode at a time; other requests receive 429.
Temporary input and output files are isolated under
`~/.cache/mana/hermes-encode` and removed after every request.

```sh
curl -fsS --noproxy '*' \
  -H 'X-Input-Ext: .mp4' \
  -H 'X-Output-Ext: .mkv' \
  -H 'X-FFmpeg-Args: ["-map","0:v:0","-c:v","hevc_videotoolbox","-pix_fmt","p010le","-q:v","65","-tag:v","hvc1","-an"]' \
  --data-binary @input.mp4 \
  http://poom-mbp2.kamori-ghost.ts.net:8766/encode -o output.mkv
```

## Validation

```sh
nix build .#hermes-encode
python3 -m unittest discover -s packages/hermes-macos-encode/tests -p 'test_*.py'
mana hermes-encode smoke-test
```

The smoke test starts a separate loopback process on an ephemeral port, so it
never restarts the managed LaunchAgent. It performs real `hevc_videotoolbox`
10-bit and `h264_videotoolbox` encodes on the M-series Mac, checks injected
flags/path traversal, verifies 429 busy rejection and removes only its
package-local test workspace.
