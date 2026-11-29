# Hermes macOS OCR

Mana-owned native macOS SwiftPM HTTP service for Hermes. Use
`mana hermes-ocr` to install, inspect, control, and smoke-test it. It uses Apple Vision and
ImageIO, with no bearer token, external model, cloud call or additional package
install. Prepared source is not evidence of installation or runtime health.

## API

The default target is `poom-mbp2.kamori-ghost.ts.net:8765`. The binary only
accepts an IPv4 address in Tailscale's `100.64.0.0/10` range; it cannot bind
wildcard or loopback. Tailnet access control, rather than application auth, is
the security boundary. It handles one request at a time.

```sh
curl --fail --noproxy '*' \
  -H 'Content-Type: image/png' \
  --data-binary @frame.png \
  http://poom-mbp2.kamori-ghost.ts.net:8765/ocr
# {"confidence":0.91,"text":"日本語 and Latin"}

curl --noproxy '*' http://poom-mbp2.kamori-ghost.ts.net:8765/health
# {"status":"ok"}
```

`POST /ocr` accepts raw JPEG or PNG bytes. Width must be at least 640 pixels and
height must be positive, so 640×360 frames are supported. Bodies are limited to
32 MiB; decoded images are additionally bounded at 64 megapixels and 32,768
pixels on either edge. The whole uncropped frame is recognized unless a temporary
top-left-origin query rectangle is supplied:

```text
POST /ocr?region=x1,y1,x2,y2
```

The query is optional and the body remains raw image bytes. Text is ordered from
top to bottom and, within a row, left to right, then joined with newlines.
Confidence is a character-weighted mean of Vision's observed line confidence,
clamped to `0...1`; an empty result is `{"text":"","confidence":0}` and is still
successful.

Errors use JSON for explicit 400, 404, 405, 413, 415 and 500 outcomes. There is
no silent fallback to a synthetic success response.

## Build and development checks

Run these on macOS with Apple Swift 6, or build the local Nix package:

```sh
nix build .#hermes-ocr

cd packages/hermes-macos-ocr
swift build --product OCRCoreSelfTests
.build/debug/OCRCoreSelfTests
swift build -c release
OCR_SMOKE_BIND=100.69.100.23 OCR_SMOKE_PORT=18765 \
  ./scripts/macos-smoke-test.sh
```

`./scripts/test-macos.sh` runs the same Foundation-only self-test build and
executable in one command. The self-test process exits nonzero on assertion
failure and has no XCTest or external macro dependency.

The smoke tool generates a synthetic 1280×640 Japanese PNG with AppKit, starts
the exact release process on the configured tailnet endpoint, verifies both JSON
shapes, stops that PID and deletes only the package-local work directory. This
is a functional check of printed Japanese only. No anime frame was available, so
it does not validate outlined, hand-drawn or stylized-anime accuracy.

## Parent-owned installation and recovery

```sh
nix build --no-link --print-out-paths .#hermes-ocr
./scripts/install-macos.sh prepare --package /nix/store/...
./scripts/install-macos.sh install --package /nix/store/...
./scripts/install-macos.sh verify
./scripts/install-macos.sh uninstall
```

`mana hermes-ocr install` builds the local Nix flake package and creates the
imperative LaunchAgent. Home Manager can create the same LaunchAgent from the
`hermes-ocr.install` entry in `local.nix`, with login startup controlled by
`launchAtBoot`. The installer now references the immutable Nix-store binary;
it does not copy another executable under `~/Library`.

`verify` requires exactly one listener on the resolved IP/port and checks the
health response. `--bind` and `--port` can override the address and port;
`8765` is the default.

The installer writes to the current user's `~/Library/LaunchAgents` and log
directory, loads/restarts the LaunchAgent, and starts the process. It requires
no `sudo`, secret, or reboot.
`uninstall` stops and removes the LaunchAgent while retaining the Nix package,
logs, and legacy backups. If the Nix manifest still enables the component, the
next `mana rebuild` intentionally recreates the LaunchAgent.
