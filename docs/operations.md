# Operations

## Diagnose Before Repair

```bash
mana services
mana doctor
mana doctor --fix
```

`doctor --fix` warns and asks for confirmation before it may install/restart
oMLX and native companions, remove legacy Nix/Brew services, terminate a
conflicting listener on port 8000, or restart Hermes. Use `--fix --yes` only when
that disruption is acceptable. It reruns
report-only checks afterward and exits nonzero if issues remain. It never purges
models, named volumes, or host files.

Runtime-wide actions are separate:

```bash
mana services status container
mana services logs container
mana services restart container
```

Runtime restart affects all Apple containers, not just Hermes. It snapshots the
running IDs before stopping and restores those IDs after startup. Previously
stopped containers stay stopped. Services installed outside Mana are visible but
remain the responsibility of their own installation recipes.

## Native macOS Companions

Mana owns three host-native, user-scoped LaunchAgents. All bind only to the Mac's
Tailscale IPv4 address and have no application authentication:

- `mana hermes-ocr` controls Apple Vision OCR at `:8765`.
- `mana hermes-encode` controls stateless FFmpeg/VideoToolbox encoding at `:8766`.
- `mana immich-ml` controls pinned Immich 3.4.2 CoreML inference at `:3003`.

```bash
mana services status hermes-ocr
mana services restart immich-ml
mana hermes-ocr status
mana hermes-ocr smoke-test
mana hermes-encode status
mana hermes-encode smoke-test
mana immich-ml sync-models
mana immich-ml status
mana immich-ml logs
```

All three services are opt-in in `local.nix`, using independent `install` and
`launchAtBoot` switches. `mana bootstrap`, `mana rebuild`, and `mana update`
reconcile only manifest-enabled services after the Nix toolchain is active.
With `install = true` and `launchAtBoot = false`, Home Manager installs the
package and LaunchAgent configuration but Mana does not start it at login.
`mana services start <name>` starts it for the current login session.

If Tailscale is installed but not logged in, Nix configuration can still
build, but service reconciliation is deferred. Log in to
Tailscale and run `mana doctor --fix`; the doctor reports the missing address
instead of publishing a loopback, wildcard, or stale bind.

Hermes OCR is a local flake package built from
[the tracked Swift package](../packages/hermes-macos-ocr). Immich is a local
Darwin override of nixpkgs' machine-learning package at pinned upstream commit
`b6b4b80df113656bfa4872cab31c7319e89438a9`, with Nix-packaged ONNX Runtime,
Pillow 13, Pillow JXL, and immutable Hugging Face revisions from
[the package installer](../packages/immich-macos-ml/scripts/install-macos.sh).
The installer verifies `CoreMLExecutionProvider` and atomically replaces the
model cache. A compatible existing cache with a valid
`models.manifest.json` is adopted in place, preserving downloaded weights and
generated CoreML graphs. Fresh installations download the three pinned models
once. Runtime packages remain immutable in the Nix store.

Hermes encode is the small, stateless Python package at
[packages/hermes-macos-encode](../packages/hermes-macos-encode). It admits one
streaming encode at a time, allows only a narrow FFmpeg argument set, reserves
scratch space, and removes request files after each response. Battery operation
requires explicit authorization and never uses `libsvtav1` or `libx265`.

These LaunchAgents run under the desktop user's authority. Tailscale admission
and account ACLs are the network boundary. Mana verifies a 100.64.0.0/10 bind,
but it cannot prove an account-wide Tailscale policy. `mana immich-ml smoke-test`
uses the managed endpoint and requires
`IMMICH_ML_SMOKE_FACE_IMAGE`; `mana hermes-ocr smoke-test` uses an isolated
18765 listener and does not restart the live OCR LaunchAgent.
`mana hermes-encode smoke-test` uses an ephemeral loopback listener, real M-series
VideoToolbox encodes, injection rejection and a concurrent-request busy check;
the live 8766 LaunchAgent is untouched.

For a VM startup error before Hermes executes:

```bash
container logs --boot hermes-agent
container system logs --last 5m
```

A `configureDns` error can have causes other than DNS server selection. For example,
an accompanying ext4 inode error and I/O failure writing `resolv.conf` indicate a
damaged disposable root filesystem. Preserve it before replacing the container;
do not delete `hermes-data` or change DNS settings merely to hide that symptom.

## Splash

Mana can own Splash 1.8.0 as a Home Manager LaunchAgent when
`apps.splash.install = true`. `launchAtBoot = true` makes it restart at login;
the package is a foreground CLI, while launchd owns supervision.

The launcher preserves the existing
`~/.local/share/mana/splash/qwen4/{model,draft}` model and draft directories,
serves `local/qwen4` as `Qwen4-35B-A3B-oQ6e-mtp`, and binds only to the
machine's current 100.64.0.0/10 Tailscale IPv4 address. It derives the exact
short self hostname and MagicDNS FQDN from `tailscale status --json` and allows
only those values in the HTTP `Host` header. It reads the existing nonempty
`.auth.api_key` from `~/.omlx/settings.json` into the `SPLASH_API_KEY`
environment at runtime; the key is not passed in argv, written to the
LaunchAgent, or replaced by Splash lifecycle operations.

An existing downstream provider may advertise the selected
`Qwen4-35B-A3B-oQ6e-mtp` alias with `context_window` and `context_length` equal
to the provisional 262,144-token server limit. That exact alias matches this
candidate. The provider may also advertise other provider-specific model
aliases, but this single Splash process loads only the existing Qwen4 oQ6e
model/draft pair. Those other aliases do **not** work through Splash, and the
server has no oMLX-style selectable model inventory or automatic alias routing.
Changing a downstream provider alias would be a separate source-and-activation
task and is not made by this Mana candidate.

The owner-selected provisional defaults are 262,144 tokens (256K), a 48 GiB
Metal budget, one request, INT8 KV, exact cached states, offline loading, and no
disk cache. This remains experimental: a 256K context limit must leave memory
and compute headroom for generated output, tooling, macOS, Hermes, and other
applications; it is not a promise that a prompt may consume all 262,144 input
tokens. Mana does not force temperature or reasoning effort, so clients retain
their ordinary defaults. Existing local 512K presets and model files remain
untouched.

One 478K Hermes request used 232.2s cold and 0.086s cached TTFT with 94.5/85.5
tok/s, nominal thermal readings, 26% free memory, and 247 MiB swap, but its
1,200-entry summary of 11,000 actual entries was wrong. A separate 30,433-token
direct comparison sampled Splash at 11.46s cold/0.059s cached TTFT and 89.5/88.1
tok/s versus oMLX balanced at 11.53s cold (plus 5.06s load)/0.30s cached TTFT
and 66.7/67.9 tok/s. These are single samples, not general benchmarks, and do
not validate 512K correctness, reliability, or headroom. oMLX PLE file-cache
remains a CLI-only setting and is not reconstructed in Mana.

On the same 30,433-token prompt, an oQ8 one-run trial produced 11.37s TTFT and
73.2 tok/s, but Splash warned about memory pressure at 18% free and paused
growth before a cached replay. oQ6 is therefore the more conservative candidate
from these samples, not a demonstrated quality advantage. oMLX rejected the
approximately 478K Hermes prompt because its existing configured context limit
was 262,144.

The latest accuracy sample is non-monotonic: at 129,906 input tokens Hermes
correctly identified all three test IDs, while at 258,906 input tokens it
falsely claimed zero errors despite three. Thermal behavior was normal/fair.
Neither length is a general safety or quality guarantee.

Matched synthetic-input probes with the existing oMLX model settings added one
more counterexample to treating any sampled length as safe: oMLX correctly
returned the three test IDs at 129,951 input tokens, but Hermes reported
`exit_code=1` after a tool call; at 258,951 it returned all three with
`exit_code=0`. Splash NVFP4 missed all three at 258,906. These runs used
different internals: oMLX affine8 KV and Lightning MTP versus Splash NVFP4 KV,
DFlash, and int8 cached states, so no cause can be inferred. oMLX emitted
prefill-above-`max_bytes` and throttle warnings and was stopped after the
response. This is one comparative sample, not a quality or safety guarantee.

Further tests established only narrow operating observations. At 258,906
input tokens, Splash INT8 KV with exact cached states found all three errors,
exiting 0 with 115.6s TTFT, 112 tok/s, 38% free memory at the last sample,
approximately 251 MiB swap, and nominal thermal behavior. An earlier Splash
NVFP4 run missed all three; no cause is attributed from that difference.

With 52G requested, Splash capped the working set at 50.8 GiB, its Metal
recommended working-set limit less margin. PLE file-cache on with INT8/exact
and non-thinking at 258,906 tokens returned only one of three synthetic markers
cold (114.0s TTFT); the same prompt from cache (258,880 cached tokens) found all
three at 0.073s TTFT, and changed errors found all three but Hermes exited 1
after a tool call.
At 48G with INT8/exact, server temperature 0 and Hermes high reasoning, the
same three cases all found all three and exited 0: 113.7s cold TTFT, 0.072s
cached TTFT, and approximately 110.9s for changed input, with 34% minimum free
memory, approximately 251 MiB swap, and nominal/fair thermal behavior. High
reasoning is documented as a tested per-request option; Mana does not globally
force it or temperature 0 because that ordinary-request behavior was not
selected.

These are small, related samples with different cache, request, quantization,
reasoning, and tool-call conditions. They do not isolate causality or establish
a generally safe 256K context, quality target, or memory guarantee. The owner
stopped a fresh-source quantization experiment: no custom converter, dependency
upgrade, or full source download is part of this candidate.

When Splash login ownership is enabled, `mana bootstrap`, `mana update`, and
`mana doctor --fix` do not install, upgrade, start, restart, or rewrite oMLX.
`mana omlx start|restart|install|upgrade` refuses the conflict. The operator
must keep oMLX stopped and not login-enabled; Mana cannot prevent someone from
opening oMLX.app manually. If port 8000 is already held, Splash fails closed
rather than stopping the existing listener. Health reconciliation also requires
that the LaunchAgent itself owns the listening PID, so a manually started
Splash process is not accepted as managed. `mana splash status` and doctor
probe the live Tailscale IPv4 address with the exact MagicDNS FQDN as `Host`
and require authenticated `/v1/models` success.

```bash
mana splash status
mana splash endpoint
mana services status splash
mana splash start
mana splash stop
mana splash restart
mana splash logs
```

Before a direct start or restart, run `mana splash endpoint` and verify that
Tailscale has returned the intended 100.64.0.0/10 IPv4 address and exact
MagicDNS hostname. Verify that `~/.omlx/settings.json` still supplies a
nonempty `.auth.api_key`, that both existing model and draft directories are
present, and that no other process owns port 8000. `mana splash start` boots the
Nix-managed LaunchAgent and waits for the LaunchAgent-owned PID to answer an
authenticated Tailscale/FQDN health request; `restart` performs a verified stop
followed by the same health-checked start; `stop` unloads it and verifies both
its launchd domain and process disappear. Bootstrap/kickstart failure, a
foreign listener, failed authentication, or startup timeout is reported rather
than treated as success.
Do not pass the key on a command line or place it in a URL.

`mana splash stop` affects only the current login session. Because the managed
agent has `RunAtLoad` and `KeepAlive`, login, a later launchd reconciliation,
or an approved rebuild with login startup still enabled can start it again.
For persistent disabling, change the Nix manifest as described below rather
than relying on a manual stop. Mana's direct Splash stop path does not delete the model, draft, cache, logs,
settings, or oMLX data. That narrow statement does not cover `mana rebuild`.
Activation is currently blocked: rebuild evaluates Homebrew environment setup,
runs `brew-preflight`, and activates Nix-Darwin Homebrew `cleanup = "zap"`.
That path can remove undeclared Homebrew cask-associated data and selected
root-owned cache paths, so it must not be treated as a data-safe rebuild or
run through an ad-hoc workaround. Switching backends requires a separately
approved, policy-compliant native activation procedure.

To recover model choice after a failed or undesired Splash experiment, use the
Mana manifest as the ownership switch; do not attempt concurrent port-8000
servers:

1. Set `apps.splash.launchAtBoot = false` in `local.nix` and run an approved
   `mana rebuild`. For a complete declarative handoff, set
   `apps.splash.install = false` and the login flag false together; Home Manager
   then removes the package and LaunchAgent. This is the required manifest
   change that permits `mana omlx start` again. Do not edit
   `~/.omlx/settings.json` or the existing model/draft files.
2. Verify with `mana splash status` that no managed listener remains, then use
   `lsof -nP -iTCP:8000 -sTCP:LISTEN` to confirm port 8000 is free. Confirm the
   oMLX settings still contain a key (without printing it) and start oMLX
   explicitly with `mana omlx start`. Select/download the wanted model through
   oMLX's admin UI, then verify `mana omlx status` and `mana omlx models`.
   oMLX's existing multi-model inventory is not reproduced by Splash.
3. Verify the downstream agent/provider against the intended oMLX model alias before relying on
   it. Downstream source and provider aliases are outside this candidate and
   require their own change if the intended alias differs. Keep the existing
   key interface and model files; this candidate does not rotate or delete them.
4. To return to the selected Splash oQ6e service, stop oMLX with
   `mana omlx stop`, verify that port 8000 is free and the key/model/draft
   prerequisites still hold, set Splash `install = true` and
   `launchAtBoot = true`, run an approved `mana rebuild`, and verify
   authenticated `mana splash status` plus the endpoint before reconnecting
   clients.

These are future live procedures. This preparation run does not execute any
rebuild, stop/start, model selection, downstream configuration change, or listener ownership
switch. The direct Splash lifecycle commands preserve the existing Splash/oMLX
settings, credentials, model weights, draft weights, and data, but `mana
rebuild` is not covered by that preservation statement and remains blocked by
the cleanup effects described above.

The Splash Web UI is available at the machine's generated MagicDNS URL, for
example `http://example-host.example.ts.net:8000/`, from an admitted Tailscale
client.
The page itself is readable without a key, but Splash 1.8.0 challenges its API
calls with HTTP 401 until the user enters the existing bearer key in the page's
password field. The key is not stored by the page and must not be placed in the
URL. This does not expose unauthenticated inference to the LAN: the listener is
Tailscale-only and every inference request still needs the key. Other machines
resolve their own exact FQDN from native metadata; the URL above is synthetic.

## oMLX

The official app owns its server. Do not add a second Brew or launchd supervisor.
`mana omlx install` / `upgrade` resolve the latest stable official DMG, verify its
signature and Gatekeeper assessment, and preserve `~/.omlx/`. App installation in
`/Applications` may require a password typed directly into your terminal.

```bash
mana omlx status
mana omlx models
mana omlx logs
mana omlx restart
```

Settings live in `~/.omlx/settings.json`. Bootstrap configures host `0.0.0.0` so
the VM can reach port 8000, and seeds a shared API key. This is not a LAN firewall:
other reachable interfaces can also accept connections. Keep authentication on.
`mana omlx key` prints a secret; avoid including its output in reports.

Choose/download models at <http://127.0.0.1:8000/admin>. Set model context length
in the admin UI and match the Hermes setting. Bootstrap seeds a 65536-token global
fallback; per-model settings can override it. Leave memory for macOS, KV cache,
the 8 GiB Hermes VM, and other apps rather than sizing from weights alone.

Hermes startup synchronizes `OMLX_API_KEY` from the live oMLX settings. After key
rotation, run `mana hermes restart` to reload process environments.

## Hermes

```bash
mana hermes up          # create/start if needed, then wait for endpoint health
mana hermes restart     # same image and container; reload settings
mana hermes rebuild     # build first, then replace container; preserve data
mana hermes status      # container state plus dashboard/search/browser probes
mana hermes logs        # combined required-service logs
```

The base image supervises the dashboard; Mana does not launch a second copy.
Mana's entrypoint terminates the container if search or browser exits. The runtime
does not automatically restart the container; inspect logs and use `restart` or doctor.
Startup retries endpoint probes for about 90 seconds, with a one-second pause
between attempts; individual requests can add to that deadline. Health checks do
not generate text, open browser tabs, or search the internet.

The live settings are seeded from [the tracked example](../hermes/config.yaml.example).
Edit the local configuration or use the dashboard; restart afterward when a
setting is loaded only at process startup. Changing a mount, published port, or
resource allocation requires recreating the container, not just restarting it.

The template selects local oMLX plus an Ollama Cloud `fallback_model`. The fallback
requires `OLLAMA_API_KEY` and can send prompts/context off-machine when used.
Remove the entire `fallback_model` entry in the live configuration and restart
Hermes for local-only LLM inference; this does not disable web tools or network egress.

### Bootstrap Behavior

Bootstrap is a reconcile operation, not a promise to leave existing settings untouched:

| Setting or state | Behavior on rerun |
|------------------|-------------------|
| Machine identity | Rewrites local identity when it differs from the current user/hostname |
| oMLX bind address | Enforces `0.0.0.0` for VM access |
| oMLX global context | Enforces `sampling.max_context_window = 65536`; model overrides remain separate |
| Shared oMLX key | Prefers the server key, then the existing Hermes key, then generates one; synchronizes Hermes |
| Dashboard credentials | Seeds missing/empty fields; keeps existing nonempty values |
| Live Hermes configuration | Seeds from the example only when missing; does not replace it |
| Models, memories, workspace, named volume | Retains existing data |
| Services and dependencies | Reconciles Nix/Brew inventory, then starts only the selected inference backend; preserves oMLX settings in Splash mode |
| Hermes Desktop | Installs the manifest-pinned stable Desktop artifact and refuses canary bundles |
| Native companions | Builds local Nix packages and reconciles only `local.nix`-enabled Tailscale-bound LaunchAgents; defers while logged out |

`mana rebuild` is the narrower choice for local Nix edits. `mana hermes restart`
reloads Hermes configuration without updating its image; a missing image is built
on demand. Bootstrap does not rebuild an existing Hermes image.

If the first image build fails during SearXNG metadata generation with
`ModuleNotFoundError: No module named 'yaml'`, update the checkout and rerun
`./bin/mana bootstrap`. The image recipe installs SearXNG's settings-import
dependencies before generating metadata; pip cannot install them afterward
when that step fails. If an older Hermes image already exists, use
`mana hermes rebuild` to apply the corrected recipe.

If logs show `camofox-browser: command not found`, update the checkout and run
`mana hermes rebuild`, not just `restart`. The recipe installs the Camofox CLI
under `/usr/local/bin` and checks that it is executable during the build.
The bundled Node runtime's default global npm directory is not on the service
`PATH`.

## Apply And Update

To install Splash without login startup, set `apps.splash.install = true` and
`apps.splash.launchAtBoot = false` in `local.nix`, then run `mana rebuild`.
Leave `launchAtBoot = true` to make Splash the managed login backend, with oMLX
stopped and not login-enabled. Reconciliation does not mutate oMLX settings in
Splash mode.

Declare CLI packages in [home.nix](../home.nix), GUI apps and Brew formulae in
[darwin.nix](../darwin.nix), then use `mana rebuild`. Forced Homebrew cleanup is
intentional: undeclared packages and cask-associated data may be removed.

`mana update` upgrades Brew explicitly, updates the Nix lockfile, activates Nix,
reconciles Hermes Desktop, and upgrades/restarts oMLX. `mana rebuild` also
reconciles the manifest-pinned Hermes Desktop version without updating Nix or
Brew versions. `--no-brew` skips version upgrades but still reconciles inventory
during activation. `--no-flake` keeps the current Nix lockfile.

Hermes Desktop is downloaded directly as a complete DMG, not through Homebrew or
`Hermes-Setup`. The complete package avoids a second-stage dependency/extension
download on the managed Mac. Mana first checks the matching
`hermes-desktop-v<version>` release in `poomnupong/mana`. That internal artifact
must include a SHA-512 sidecar and is explicitly treated as ad-hoc signed, not
notarized. Otherwise, Mana uses the official stable feed only when its version
matches `apps.hermes-desktop.version` in `flake.nix`. Update that pin when a new
stable Desktop package is available; Agent releases have a separate version
stream. It never selects a canary package. If
neither exact artifact exists, disable it with
`apps.hermes-desktop.install = false` and run `mana uninstall hermes-desktop`.
Every package is
size/checksum verified. Official packages additionally pass Apple signature and
Gatekeeper assessment; the explicit internal ad-hoc exception verifies the local
signature and clears only its quarantine attribute.

Activation uses a temporary source containing tracked working-tree files plus
the local machine identity. Ignored credentials and runtime data stay out of the
Nix store. New source files must be tracked to participate in that source snapshot.

Keep [flake.lock](../flake.lock) committed. After an intentional `mana update`,
review the lockfile diff, verify activation and `mana doctor`, and commit the
tested pins, preferably separately from feature changes. Do not routinely delete
or ignore the lockfile. Modelops dependencies have their own [lockfile](../modelops/uv.lock).

Home Manager preserves files that conflict with managed dotfiles. The first
copy uses the `hm-backup` suffix; later collisions use numbered suffixes such as
`hm-backup.1` so an older backup is never overwritten during activation.

Fabric comes from Azure CLI, even if the evaluation trace mentions Home Manager
fonts. Current nixpkgs patches Fabric 3.2.3 for Invoke 3. Mana's former Invoke
2.2.1 overlay must be removed: combining it with that patch causes Fabric tests
to fail with `Context.init() got an unexpected keyword argument 'remainder'`.
Keep package tests and broken-package checks enabled. After applying this fix,
rerun `mana update --no-flake` to retry the inputs already written to the lockfile
by the failed update.

The local `ollama-app` cask and its port 11434 firewall declaration are no longer
managed. Activation's forced Homebrew `zap` cleanup removes the undeclared app
and may remove associated data; back up any local Ollama models/configuration
before rebuilding. The optional Hermes Ollama Cloud fallback is unchanged and
does not require the local app. Already-loaded legacy PF rules remain until
flushed or rebooted; removing the declaration does not flush live firewall state.

## Backups

Protect backups as secrets. At minimum preserve the local Hermes configuration,
credentials, memories, workspace, and `~/.omlx/` settings. Model weights can be
backed up or downloaded again. Git alone does not back up runtime state.

The examples below are a recovery procedure, not an automated, end-to-end tested
backup system. Use new archive names for each backup, check command exit codes,
list both archives with `tar tzf`, and rehearse restoration into disposable state
before relying on them. Do not overwrite your only known-good backup.

For a consistent Hermes backup, stop it first:

```bash
mana hermes down
umask 077
tar czf ~/hermes-host-backup.tgz \
    hermes/.env hermes/config.yaml hermes/data hermes/workspace
container run --rm --user root --entrypoint /bin/tar \
    -v hermes-data:/opt/data hermes-toolbox:latest \
    czf - -C /opt/data . > ~/hermes-volume-backup.tgz
mana hermes up
```

Run this from the checkout. The temporary helper uses the existing local image
and mounts only the named volume, so it does not include the separate host bind
mounts. Verify both archives before relying on them. On a fresh machine, restore
the host archive in the checkout before bootstrap. To restore the volume, stop
Hermes and use the local image as an extraction helper:

```bash
mana hermes down
container run --rm -i --user root --entrypoint /bin/tar \
    -v hermes-data:/opt/data hermes-toolbox:latest \
    xzf - -C /opt/data < ~/hermes-volume-backup.tgz
mana hermes up
```

Restoring overwrites matching files; it does not remove newer files absent from
the archive. For exact recovery, use a verified clean target volume. Do not purge
your only copy of sessions or plugin state.

## Uninstall And Reset

`mana uninstall` and `mana uninstall help` explain the choices without changing
anything. Removal requires an explicit component or `all`, displays warnings,
and asks for confirmation unless `--yes` is given. **Preview first**:

```bash
mana uninstall
mana uninstall help
mana uninstall hermes --dry-run
mana uninstall omlx --dry-run
mana uninstall container --dry-run
mana uninstall all --dry-run
mana uninstall all
# Optional: also delete Mana data, including Hermes host files and model weights.
mana uninstall all --purge
```

Full uninstall removes Mana's Home Manager packages/configuration and login
startup, deactivates its nix-darwin configuration, and removes Hermes. It removes
Homebrew casks and shared Nix/Homebrew/Apple container installations **only when
an installation record establishes that Mana added them**. A pre-existing oMLX
app is kept when pre-existing or ownership is unknown; use the explicit
`mana uninstall omlx` command if you want to remove it anyway. Other container workloads, remaining Brew
packages, or other user-profile Nix packages cause those shared tools to be retained.
Shared container storage is kept even with full `--purge`; only Mana's volume
is eligible for deletion. The repository is never deleted.
Errors abort cleanup rather than reporting a successful removal.

Bootstrap records a private baseline in `~/.local/state/mana/installation` before
making changes. Rebuild/update and direct oMLX installation also establish a
baseline when needed. It saves selected shell, Git, SSH, application settings,
and local identity files, Brew application inventory, and a GC root for a prior
nix-darwin generation. Full uninstall restores saved files (overwriting later
edits) and reactivates the prior system when available. Keep this directory
private: it can contain credentials. Completed records are retained for reference;
a later installation archives them and records a new baseline.

**This is not an exact machine rollback.** Existing installations, including those
made before baseline recording was added, have no original-state snapshot.
Uninstall can remove recognizable Mana configuration and restore available
Home Manager collision backups, but retains shared tools and unrecorded casks.
It cannot reconstruct overwritten settings, restore previous app versions,
recover applications/data removed by Brew's forced cleanup, or undo arbitrary
changes made by upstream installers. Use a pre-install system backup for exact
recovery. A baseline cannot retroactively reconstruct a fresh Mac.
The Ollama/Tailscale PF anchor is flushed only when recorded as newly added;
otherwise its live rules are retained because their original state is unknown.

Data is retained unless `--purge` is given. Full purge includes `hermes/.env`,
`hermes/config.yaml`, memories, workspace, and the named volume. Recorded
pre-existing host files/directories, oMLX data, and pre-existing or
uninventoried Hermes volumes are retained. Purging an
unrecorded legacy installation deletes the Hermes-specific locations but keeps
oMLX when app ownership is unknown. Use `mana uninstall omlx --purge` for explicit
oMLX removal. Back up anything valuable before confirming.

| Component | Default behavior | `--purge` adds |
|-----------|------------------|----------------|
| `help` (default) | Explain options and warnings; change nothing | N/A |
| `all` | Remove Mana-owned manifest entries, with ownership safeguards and baseline restoration | Delete Mana data, including host data not recorded as pre-existing |
| `omlx` | Remove app; keep `~/.omlx/` | Remove oMLX data; `--keep-models` / `--keep-config` spare selected data |
| `hermes` | Remove container and image; keep volume and host files | Delete the named volume, including sessions, plugins, and cron state |
| `container` | Remove runtime while keeping data | Ask the upstream uninstaller to delete runtime data |

Inspect with `mana uninstall <component> --dry-run`. Single-component Hermes purge retains
host files. A security reset requires separately reviewing/replacing persistent
code and configuration and rotating exposed credentials. Uninstalling Hermes does
not change its declared login startup; use full uninstall to remove that startup
configuration as well.

## Git Identity And Migration

Home Manager owns a read-only Git configuration. Write personal identity to the
separate user file:

```bash
GIT_CONFIG_GLOBAL=~/.gitconfig git config --global user.name "Your Name"
GIT_CONFIG_GLOBAL=~/.gitconfig git config --global user.email "you@example.com"
```

For an old `mac-nix-agent` checkout, move it to `~/repo/mana`, update its Git remote,
run `./bin/mana rebuild`, and recreate Hermes so its absolute mounts use the new
location. The former `mna` commands are no longer provided. The move preserves
ignored files; `~/.omlx/` remains outside the checkout.