# Immich macOS machine learning

This Mana-owned companion installs the upstream Immich machine-learning service
on an Apple-Silicon Mac for Paladin's offload path. `mana immich-ml` is the
supported control surface. It is source-pinned to the exact
Immich server version deployed by this repository:

- Immich `3.4.2`
- upstream commit `b6b4b80df113656bfa4872cab31c7319e89438a9`
- upstream `machine-learning/uv.lock`
- managed CPython 3.13
- upstream ONNX Runtime `cpu` extra, whose macOS arm64 wheel includes
  `CoreMLExecutionProvider`

The installer fails unless the host is macOS 14+ on `arm64`, and unless uv's
locked environment reports `CoreMLExecutionProvider`. It does not substitute a
custom model runtime. Immich 3.4.2 remains the source of the CoreML provider
options, model names, and locked `immich-model` revision.

## Install and verify

Run from this directory after installing Git and uv on `poom-mbp2`:

```sh
./scripts/install-macos.sh install
./scripts/macos-smoke-test.sh
```

`install` checks the exact upstream commit, runs `uv sync --frozen --extra cpu`,
and adopts an existing cache only when its immutable model manifest and file
digests verify. Otherwise it downloads the three configured model repositories at immutable Hugging Face
`v2` commit revisions, checks a per-file model-cache manifest, the CoreML
provider and package version in a clean staging directory, then atomically
swaps the live cache and creates a user LaunchAgent at
`~/Library/LaunchAgents/com.paladin.immich-ml.plist`. A failed replacement
restores the previous LaunchAgent and model cache as one transaction. The
service binds only
the Mac's Tailscale IPv4 address on port 3003. The current Paladin candidate is
configured for `100.69.100.23:3003`; pass `--bind` only if that address changes
in Tailscale and the corresponding guarded Paladin rule is updated separately.

```sh
./scripts/install-macos.sh verify
./scripts/install-macos.sh uninstall
```

Use the Mana interface from the repository root:

```sh
mana immich-ml install
mana immich-ml sync-models
mana immich-ml status
mana immich-ml smoke-test
```

`verify` checks the tracked source revision and a frozen offline uv environment,
the immutable model inputs, the CoreML provider, the exact listener, and
upstream `GET /ping -> pong`. The LaunchAgent sets Hugging Face and Transformers
to offline mode, so missing inputs fail rather than downloading mutable `main`
weights. The native Immich `MACHINE_LEARNING_MODEL_REVISION=v2` setting also
keeps OCR on its regular ONNX Hugging Face model path instead of the legacy
RapidOCR downloader. Missing or corrupt OCR inputs therefore fail offline
rather than falling through to a separate mutable external download. Prepared
CoreML graphs created during inference are allowed as
generated cache data and are not treated as pinned inputs. The smoke script
additionally performs native CLIP, face and OCR `/predict` calls on a generated
image. `uninstall` fails explicitly if an existing LaunchAgent cannot be
unloaded; once removed, it retains the pinned source, model cache, and logs for
recovery or diagnosis. No API key is configured.

The installed service intentionally has no application authentication.
Tailscale admission and the Paladin peer policy are the ingress boundary:
MBP2's tailnet ACLs must permit Paladin and deny unapproved peers to port 3003.
The installer cannot mutate or prove an account-wide tailnet policy, so release
must verify that prerequisite separately. It also does not modify the native
Immich prediction timeout behavior; availability checks detect `/ping` failure,
and a transport failure makes upstream try localhost, but an indefinitely
stalled accepted TCP request is not locally bounded.

The macOS launcher uses a single direct upstream Uvicorn ASGI process. Gunicorn
is deliberately not used on this host: Immich 3.4.2's Gunicorn worker fork and
its later graph-preparation `subprocess.run` can execute after CoreML has
initialized Objective-C frameworks, which macOS aborts with `SIGABRT` and an
empty HTTP reply. One upstream request thread remains so slow CoreML work cannot
block `/ping`. `OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES` is set because Immich
intentionally launches a fresh interpreter for uncached graph preparation;
this scoped Darwin compatibility setting permits the fork-to-immediate-exec
path without disabling Uvicorn concurrency.
The smoke test also requires the LaunchAgent PID to remain unchanged across
CLIP, face and OCR inference, so worker respawn cannot masquerade as success.
Run it with a known face photo:

```sh
IMMICH_ML_SMOKE_FACE_IMAGE="$HOME/portrait.jpg" ./scripts/macos-smoke-test.sh
```

The smoke test rejects empty face results and requires the OCR result to contain
the generated `PALADIN` marker.

Paladin's Immich server probes this endpoint first and automatically falls back
to its local `http://localhost:3003` ML service when MBP2 is unavailable or
unhealthy. The host firewall permits only this source-address and destination
port path; Immich retains no general container egress.

## Release boundary

These scripts prepare and verify a Mac-local installation. Committing them does
not install or start the service. MBP2 installation and any subsequent Paladin
activation require their separately approved live operation. The initial
service installation is not expected to interrupt existing Paladin services;
local ML fallback remains available throughout.
