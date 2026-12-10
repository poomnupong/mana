# Mana

**MAc-Nix-Agent: an Apple-silicon AI workstation managed as code.**

Nix manages the system and shell, Homebrew supplies declared GUI apps, the
official oMLX app serves local models, and Hermes runs inside an Apple
`container` microVM with search, browser tools, and a web dashboard. Mana also
installs the official bundled Hermes Desktop client plus native Apple Vision OCR
and Immich CoreML companion LaunchAgents.

Requires Apple silicon and macOS 26+. Models are downloaded separately.

**Security boundary:** Hermes can execute arbitrary code inside its VM and
read/write its explicit host mounts. It does not get your home directory,
SSH keys, or authenticated desktop browser. Network access is unrestricted,
and rebuilds preserve persistent state. Read [the security model](docs/security-model.md).

## Quick Start

```bash
mkdir -p ~/repo
git clone https://github.com/poomnupong/mana.git ~/repo/mana
cd ~/repo/mana
./bin/mana bootstrap
```

Bootstrap installs missing prerequisites, reconciles Nix/Homebrew, checks the
latest Apple container and oMLX releases and the pinned Hermes Desktop version, reconciles any
Nix-enabled native companions, seeds local settings, and starts Hermes. A companion reconcile
defers cleanly with `mana doctor --fix` guidance while Tailscale is logged out.
Persistent data is retained; bootstrap reconciles Mana-owned settings, including
machine identity, oMLX bind/context settings, and shared keys.
See [bootstrap behavior](docs/operations.md#bootstrap-behavior) before rerunning it
with customized settings.
It can prompt for your macOS password; type it directly into the terminal.

Keep the checkout at `~/repo/mana`: [home.nix](home.nix) uses that path for
both shell access and login startup. Open a new terminal after bootstrap;
until then, invoke `./bin/mana`.

1. Run `mana omlx key` locally to get the admin login key. Keep it private.
   Open <http://127.0.0.1:8000/admin>, sign in, and download a model suitable for your Mac.
2. Edit the generated `hermes/config.yaml`: set `model.default`
   to the ID shown by `mana omlx models`, and match `model.context_length` to the
   oMLX model settings. The tracked defaults are in [hermes/config.yaml.example](hermes/config.yaml.example).
3. Run `mana hermes restart`, then `mana hermes` or `mana hermes dashboard`.

The dashboard is at <http://127.0.0.1:9119>. `mana hermes dashboard` prints its
locally generated login. Keep that output private.

The default provider is local oMLX, but the template also configures an Ollama
Cloud fallback. It requires `OLLAMA_API_KEY` and sends requests off-machine when
used. For local-only LLM inference, remove `fallback_model` from the live config
and restart Hermes. Web search and browsing still use the network.

## Commands

| Command | Contract |
|---------|----------|
| `mana help [command]` | Discover commands and detailed usage |
| `mana version` | Show installed tool versions across Nix, Homebrew, oMLX, Hermes, and modelops |
| `mana services` | Review managed services, dependencies, and other Apple containers |
| `mana services <action> <name>` | `status`, `start`, `stop`, `restart`, or `logs` |
| `mana doctor [--fix [--yes]]` | Diagnose; repair with warning/consent and a final health recheck |
| `mana rebuild` | Apply local Nix/Homebrew changes and reconcile Hermes Desktop without updating other channels |
| `mana update [--no-flake] [--no-brew]` | Update Nix inputs, Homebrew, and oMLX; reconcile the pinned Hermes Desktop version |
| `mana bootstrap` | Reconcile the workstation, including installing/updating Apple container |
| `mana omlx <command>` | App installation/update, lifecycle, status, logs, model IDs, and API key |
| `mana splash <command>` | Declarative Splash LaunchAgent lifecycle, status, and logs |
| `mana hermes-desktop <command>` | Install, upgrade, or inspect the official bundled Hermes Desktop client |
| `mana hermes-ocr <command>` | Native Apple Vision OCR install, health, lifecycle, isolated smoke test, and logs |
| `mana hermes-encode <command>` | Stateless FFmpeg/VideoToolbox encode install, health, lifecycle, smoke test, and logs |
| `mana immich-ml <command>` | Immich 3.4.2 CoreML install, model sync, health, lifecycle, smoke test, and logs |
| `mana hermes [command]` | Bare command opens chat; also `up`, `down`, `restart`, `rebuild`, `status`, `dashboard`, `logs` |
| `mana uninstall [component]` | Show help by default; select a managed app/service, container, or `all` |

`mana version` reads local metadata without installing, updating, or starting
anything. It includes the Mana Git revision (with `-dirty` for tracked edits),
Nix profile packages, Brew installation receipts, and managed AI tools. Hermes
tool versions require an already-running container; missing environments are
reported explicitly. Brew receipts can lag an app's own updater. Python output
covers the managed tools rather than every transitive dependency.

Service examples:

```bash
mana services
mana services start hermes           # starts the runtime when necessary
mana services restart omlx
mana services logs hermes
mana services status container       # runtime plus all container states
mana services restart container      # warns: affects ALL containers
mana services status container:buildkit
```

`omlx`, `hermes`, and `container` are the always-managed service names.
Hermes OCR, Hermes encode, and Immich ML are disabled unless enabled in `local.nix`.
`container:<id>` addresses an existing container without inventing an installation
recipe. `container:hermes-agent` uses Hermes' managed lifecycle. Stopping or
restarting the runtime asks for confirmation; `--yes` is the automation override.
Runtime restart restores only previously running containers.

Listing/status is read-only and returns nonzero when a checked service is
unhealthy. HTTP health probes establish endpoint availability, not successful
LLM inference or browser/search functionality. A dashboard HTTP 401 means its
authentication gate is responding.

## Ownership And Updates

| Layer | Source of truth | Owner |
|-------|-----------------|-------|
| System, CLI tools, shell, login startup | [darwin.nix](darwin.nix), [home.nix](home.nix), [flake.lock](flake.lock) | Nix / nix-darwin / Home Manager |
| GUI apps, Copilot CLI, and any Brew formulae | `homebrew.casks` / `homebrew.brews` in [darwin.nix](darwin.nix) | Declarative Homebrew activation |
| oMLX app | [libexec/mana/omlx](libexec/mana/omlx) | Official signed DMG; app owns its server |
| Splash | [nix/splash.nix](nix/splash.nix) | Optional standalone inference CLI |
| Hermes Desktop | [flake.nix](flake.nix), [libexec/mana/hermes-desktop](libexec/mana/hermes-desktop) | Manifest-pinned stable complete DMG; canary packages are refused |
| Hermes OCR | [packages/hermes-macos-ocr](packages/hermes-macos-ocr) | Local Nix Swift/Apple Vision package |
| Hermes encode | [packages/hermes-macos-encode](packages/hermes-macos-encode) | Stateless Nix Python service with the host FFmpeg/VideoToolbox runtime |
| Immich ML | [packages/immich-macos-ml](packages/immich-macos-ml) | Local Nix package, pinned source and immutable model revisions |
| Apple container runtime | [libexec/mana/bootstrap](libexec/mana/bootstrap) | Official package; user-scoped runtime |
| Hermes | [hermes/Dockerfile](hermes/Dockerfile), [hermes/run.sh](hermes/run.sh) | Mana recipe and Apple container |
| Model conversion tools | [modelops/pyproject.toml](modelops/pyproject.toml), [modelops/uv.lock](modelops/uv.lock) | Isolated `uv` environment |

**No out-of-band Brew installs.** Add/remove packages in Nix and run `mana rebuild`.
Activation deliberately uses forced `zap` cleanup: undeclared Brew software and
associated cask data can be removed. Rebuilds may install newly declared packages,
but do not upgrade existing versions. `mana update` owns those upgrades.

Native companion package installation and login startup are independent:

```nix
# local.nix
apps = {
  hermes-desktop.install = true;
  hermes-agent.install = false; # bundled Desktop only; no container backend
  splash = {
    install = false; # opt in on Apple Silicon M3+ with macOS 26.4+
    launchAtBoot = true;
    maxContext = 262144; # provisional experimental context
    maxMemory = "48G";
  };
};
companions = {
  hermes-ocr = {
    install = true;
    launchAtBoot = false;
  };
  hermes-encode = {
    install = true;
    launchAtBoot = false;
  };
  immich-ml = {
    install = true;
    launchAtBoot = true;
  };
};
```

Run `mana rebuild` after changing these values. `install = false` removes the
package and LaunchAgent from the Nix manifest; `launchAtBoot = false` keeps the
package installed while leaving startup manual. `mana <service> start` and
`stop` control the current login session. `mana uninstall <service>` or
`mana <service> uninstall` is intentionally imperative: because it does not edit
`local.nix`, the next rebuild restores a companion whose manifest still says
`install = true`. Conversely, an imperative install while `install = false` is
removed by the next rebuild, making the Nix manifest authoritative.

GitHub Copilot CLI (`copilot-cli`), the GitHub Copilot app (`github-copilot-app`),
and VS Code (`visual-studio-code`) are declared as Homebrew casks. Copilot CLI is
not also installed through Home Manager, so Homebrew owns its updates. The
deprecated Homebrew `copilot` formula is AWS Copilot, not GitHub Copilot.

Hermes Desktop is deliberately not installed through Homebrew. Mana downloads a
complete DMG so Defender does not depend on the thin `Hermes-Setup` app to fetch
and build extensions or a runtime afterward. The version is pinned in `flake.nix`;
update it when a new stable Desktop package is available. Mana first checks for
an exact `poomnupong/mana` `hermes-desktop-v<version>` release. That internal
package is ad-hoc code-signed and SHA-512 verified but is not notarized; otherwise Mana
accepts the official signed stable feed only when it publishes that same exact
pinned version. Desktop releases are separate from Agent releases. Mana refuses
all canary packages. If neither stable artifact exists, set
`apps.hermes-desktop.install = false` in `local.nix` and
use `mana uninstall hermes-desktop` rather than installing a canary. The
package version and channel are recorded privately for later reconciliation.

`mana update` does not update Apple container, Hermes images, or modelops
dependencies. Use bootstrap for the runtime, `mana hermes rebuild` for a new
Hermes image, and the [modelops workflow](modelops/README.md) for Python packages.
`mana hermes restart` reloads configuration without rebuilding or updating images.

This is an installation recipe with **partial version pinning**, not a bit-for-bit
reproducible machine image. Nix and modelops have lockfiles; Brew releases, oMLX,
Apple container, Hermes Desktop, and upstream Hermes image/build dependencies
follow moving channels. Review updates before relying on them for unattended
workloads.

## State And Recovery

| State | Location | Retained by rebuilds? |
|-------|----------|-----------------------|
| Machine identity | gitignored `local.nix` | Yes |
| Hermes settings and credentials | gitignored `hermes/config.yaml` and `hermes/.env` | Yes |
| Memories and exchanged files | gitignored `hermes/data/` and `hermes/workspace/` | Yes |
| Sessions, plugins, cron, caches | `hermes-data` named volume | Yes |
| oMLX settings, key, and models | `~/.omlx/` | Yes |
| Hermes Desktop package receipts | `~/.local/state/mana/installation/` | Yes |
| Native OCR backups from older installs | `~/Library/Application Support/Paladin OCR/` | Yes, unless component purge |
| Immich 1.5 GB model cache and generated graphs | `~/Library/Caches/Paladin Immich ML/` | Yes, unless component purge |
| Disposable Hermes root filesystem | Apple container storage | No, on Hermes rebuild |

Rebuild is **not a clean-state or incident-recovery reset**. Persistent plugins,
configuration, and writable bind mounts survive. See [operations](docs/operations.md)
for backup, troubleshooting, and explicit purge behavior.

Hermes starts at login through Home Manager. Native companion LaunchAgents are
Nix-managed only when enabled in `local.nix` and use Tailscale-only binds on
ports 8765 and 3003. Splash uses the same model and authenticates at runtime
from the existing oMLX settings key without placing that key in a plist or argv.
Splash serves only its installed Qwen4 oQ6e model as
`Qwen4-35B-A3B-oQ6e-mtp`; downstream-provider aliases for other models do not
imply that Splash can serve them. See
[operations](docs/operations.md#splash) for recovery and switching back to oMLX
model selection.
Mana service start/stop commands affect the current session; change
`launchAtBoot` in the Nix manifest to change login policy. LM Studio
is not installed. The local Ollama app is not installed; the optional Ollama Cloud
fallback needs no local app.
There are no ComfyUI or Open-WebUI service definitions in this repository.

## Development

The public dispatcher is [bin/mana](bin/mana); implementations live under
`libexec/mana`. Service orchestration delegates to the same component commands
used directly by people and doctor. Keep new services' installation/configuration
in code; runtime discovery alone does not make a service managed.

```bash
/bin/bash tests/lifecycle.sh
/bin/bash tests/splash.sh
/bin/bash tests/uninstall.sh
```

The checks cover lifecycle regressions, version parsing, uninstall ownership,
restoration and purge guards, public command help, and local documentation file
links. They use temporary homes and mocked
process/container commands. They do
not stop host services, read real credentials, or download dependencies. Follow
with `mana services` and `mana doctor` for live checks. Nix activation is a separate,
privileged step; it is not part of the test suite.

Modelops commands run on the host, outside the Hermes sandbox. A Python virtual
environment isolates dependencies, not access to host files or credentials.
Workflow operations such as model downloading, conversion, and quantization stay
explicit rather than becoming Mana wrappers. See the [modelops guide](modelops/README.md).