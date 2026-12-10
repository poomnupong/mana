{
  pkgs,
  lib,
  username,
  companions,
  companionPackages,
  apps,
  ...
}:

let
  hermesOcr = companions."hermes-ocr";
  hermesEncode = companions."hermes-encode";
  immichMl = companions."immich-ml";
  companionPath = name:
    ".local/state/mana/companions/${name}.json";

  resolveTailscaleIp = ''
    tailscale="/Applications/Tailscale.app/Contents/MacOS/Tailscale"
    if [ ! -x "$tailscale" ]; then
      echo "Tailscale CLI is unavailable; log in before starting this companion." >&2
      exit 1
    fi
    bind="$("$tailscale" ip -4 2>/dev/null | /usr/bin/sed -n '1p')"
    case "$bind" in
      100.6[4-9].*|100.[789][0-9].*|100.1[01][0-9].*|100.12[0-7].*) ;;
      *)
        echo "Tailscale has no usable IPv4 address; log in first." >&2
        exit 1
        ;;
    esac
  '';

  hermesOcrLauncher = pkgs.writeShellScript "mana-hermes-ocr" ''
    set -eu
    ${resolveTailscaleIp}
    exec ${companionPackages."hermes-ocr"}/bin/PaladinOCR \
      --bind "$bind" --port 8765
  '';

  hermesEncodeLauncher = pkgs.writeShellScript "mana-hermes-encode" ''
    set -eu
    ${resolveTailscaleIp}
    exec ${companionPackages."hermes-encode"}/bin/mana-hermes-encode \
      --bind "$bind" --port 8766
  '';

  immichMlLauncher = pkgs.writeShellScript "mana-immich-ml" ''
    set -eu
    ${resolveTailscaleIp}
    exec ${companionPackages."immich-ml"}/bin/immich-ml-server \
      --host "$bind" --port 3003
  '';
in
{
  home.username = username;
  home.homeDirectory = "/Users/${username}";
  home.stateVersion = "25.05";

  # Let Home Manager manage itself
  programs.home-manager.enable = true;
  manual.manpages.enable = false;

  # ── CLI packages ──────────────────────────────────────────────
  home.packages =
    (with pkgs; [
    # Core utils
    jq
    iperf3

    # Archive
    p7zip-rar

    # Media
    ffmpeg
    pdf2svg

    # Cloud
    azure-cli

    # Networking / transfer
    mosh
    rclone

    # Modelops toolchain (see modelops/README.md)
    uv                              # Python project + venv manager
    python3Packages.huggingface-hub # `hf` CLI for downloads/uploads

    # Fonts (Nerd Fonts)
    nerd-fonts.fira-code
    ])
    ++ lib.optionals hermesOcr.install [
      companionPackages."hermes-ocr"
    ]
    ++ lib.optionals hermesEncode.install [
      companionPackages."hermes-encode"
    ]
    ++ lib.optionals immichMl.install [
      companionPackages."immich-ml"
    ]
    ++ lib.optionals apps.splash.install [
      (pkgs.callPackage ./nix/splash.nix { })
    ];

  # Apple container services are user-scoped and do not start containers after
  # reboot. Reconcile the runtime and Hermes container once the user logs in.
  launchd.agents.mana-hermes = lib.mkIf apps.hermes-agent.install {
    enable = true;
    config = {
      ProgramArguments = [
        "/Users/${username}/repo/mana/hermes/run.sh"
        "up"
      ];
      EnvironmentVariables = {
        HOME = "/Users/${username}";
        PATH = "/usr/local/bin:/etc/profiles/per-user/${username}/bin:/run/current-system/sw/bin:/usr/bin:/bin:/usr/sbin:/sbin";
      };
      RunAtLoad = true;
      ProcessType = "Background";
      StandardOutPath = "/Users/${username}/Library/Logs/mana-hermes.log";
      StandardErrorPath = "/Users/${username}/Library/Logs/mana-hermes.log";
    };
  };

  launchd.agents.mana-splash = lib.mkIf apps.splash.install {
    enable = true;
    config = {
      ProgramArguments = [
        "/Users/${username}/repo/mana/libexec/mana/splash"
        "serve"
      ];
      EnvironmentVariables = {
        HOME = "/Users/${username}";
        PATH = "/etc/profiles/per-user/${username}/bin:/run/current-system/sw/bin:/usr/bin:/bin:/usr/sbin:/sbin";
      };
      RunAtLoad = apps.splash.launchAtBoot;
      KeepAlive = apps.splash.launchAtBoot;
      ThrottleInterval = 10;
      ProcessType = "Background";
      StandardOutPath = "/Users/${username}/Library/Logs/mana-splash.log";
      StandardErrorPath = "/Users/${username}/Library/Logs/mana-splash.log";
    };
  };

  launchd.agents.mana-hermes-ocr = lib.mkIf hermesOcr.install {
    enable = true;
    config = {
      ProgramArguments = [ "${hermesOcrLauncher}" ];
      EnvironmentVariables.HOME = "/Users/${username}";
      RunAtLoad = hermesOcr.launchAtBoot;
      KeepAlive = hermesOcr.launchAtBoot;
      ThrottleInterval = 5;
      ProcessType = "Background";
      StandardOutPath = "/Users/${username}/Library/Logs/paladin-ocr.log";
      StandardErrorPath = "/Users/${username}/Library/Logs/paladin-ocr.log";
    };
  };

  launchd.agents.mana-immich-ml = lib.mkIf immichMl.install {
    enable = true;
    config = {
      ProgramArguments = [ "${immichMlLauncher}" ];
      EnvironmentVariables = {
        HOME = "/Users/${username}";
        MACHINE_LEARNING_REQUEST_THREADS = "1";
        MACHINE_LEARNING_MODEL_INTRA_OP_THREADS = "2";
        MACHINE_LEARNING_MODEL_REVISION = "v2";
        MACHINE_LEARNING_CACHE_FOLDER = "/Users/${username}/Library/Caches/Paladin Immich ML";
        MPLCONFIGDIR = "/Users/${username}/Library/Caches/Paladin Immich ML";
        XDG_CACHE_HOME = "/Users/${username}/Library/Caches/Paladin Immich ML";
        HF_HUB_OFFLINE = "1";
        TRANSFORMERS_OFFLINE = "1";
        OBJC_DISABLE_INITIALIZE_FORK_SAFETY = "YES";
      };
      RunAtLoad = immichMl.launchAtBoot;
      KeepAlive = immichMl.launchAtBoot;
      ThrottleInterval = 5;
      ProcessType = "Background";
      StandardOutPath = "/Users/${username}/Library/Logs/paladin-immich-ml.log";
      StandardErrorPath = "/Users/${username}/Library/Logs/paladin-immich-ml.log";
    };
  };

  launchd.agents.mana-hermes-encode = lib.mkIf hermesEncode.install {
    enable = true;
    config = {
      ProgramArguments = [ "${hermesEncodeLauncher}" ];
      EnvironmentVariables.HOME = "/Users/${username}";
      RunAtLoad = hermesEncode.launchAtBoot;
      KeepAlive = hermesEncode.launchAtBoot;
      ThrottleInterval = 5;
      ProcessType = "Background";
      StandardOutPath = "/Users/${username}/Library/Logs/paladin-encode.log";
      StandardErrorPath = "/Users/${username}/Library/Logs/paladin-encode.log";
    };
  };

  home.file = lib.mkMerge [
    (lib.mkIf hermesOcr.install {
      "${companionPath "hermes-ocr"}".text = builtins.toJSON {
        install = true;
        launchAtBoot = hermesOcr.launchAtBoot;
      };
    })
    (lib.mkIf immichMl.install {
      "${companionPath "immich-ml"}".text = builtins.toJSON {
        install = true;
        launchAtBoot = immichMl.launchAtBoot;
      };
    })
    (lib.mkIf hermesEncode.install {
      "${companionPath "hermes-encode"}".text = builtins.toJSON {
        install = true;
        launchAtBoot = hermesEncode.launchAtBoot;
      };
    })
    {
      ".local/state/mana/apps/hermes-desktop.json".text = builtins.toJSON {
        install = apps.hermes-desktop.install;
        version = apps.hermes-desktop.version;
      };
    }
    {
      ".local/state/mana/apps/splash.json".text = builtins.toJSON {
        install = apps.splash.install;
        launchAtBoot = apps.splash.launchAtBoot;
        maxContext = apps.splash.maxContext;
        maxMemory = apps.splash.maxMemory;
      };
    }
    {
      ".local/state/mana/apps/hermes-agent.json".text = builtins.toJSON {
        install = apps.hermes-agent.install;
      };
    }
  ];

  # ── Zsh ───────────────────────────────────────────────────────
  programs.zsh = {
    enable = true;
    enableCompletion = true;
    autosuggestion.enable = true;
    syntaxHighlighting.enable = true;
    initContent = ''
      # Homebrew (Apple Silicon installs to /opt/homebrew). Nix manages most
      # packages, but brew-installed casks still need their prefix on PATH.
      if [ -x /opt/homebrew/bin/brew ]; then
        eval "$(/opt/homebrew/bin/brew shellenv)"
      fi

      # Mana is the sole public repo command. Its implementations live privately
      # under libexec/mana and are reached as `mana <command>`.
      # The official oMLX app maintains its CLI shim here.
      export PATH="$HOME/repo/mana/bin:$HOME/.omlx/bin:$HOME/.local/bin:$PATH"

      _mana() {
        local -a commands subcommands
        commands=(
          'version:show installed tool and application versions'
          'bootstrap:set up or reconcile the complete workstation'
          'rebuild:apply the current Nix configuration'
          'update:update Nix, Homebrew, and the stable oMLX app'
          'doctor:check all managed services and optionally repair them'
          'services:review and control managed services and Apple containers'
          'omlx:install, update, and control the oMLX app/server'
          'splash:control the declarative Splash inference server'
          'hermes-desktop:install or inspect the bundled Hermes Desktop app'
          'hermes-ocr:install, test, and control Apple Vision OCR'
          'hermes-encode:install, test, and control FFmpeg VideoToolbox encoding'
          'immich-ml:install, sync, test, and control Immich CoreML ML'
          'hermes:control or chat with the Hermes container'
          'uninstall:review removal options or uninstall selected components'
          'help:show command help'
        )
        if (( CURRENT == 2 )); then
          _describe 'mana command' commands
          return
        fi
        case "$words[2]" in
          help)
            _describe 'mana command' commands
            ;;
          hermes)
            subcommands=(chat up down restart rebuild status dashboard logs)
            _describe 'Hermes command' subcommands
            ;;
          hermes-desktop)
            subcommands=(status install upgrade)
            _describe 'Hermes Desktop command' subcommands
            ;;
          hermes-ocr)
            subcommands=(status install start stop restart logs smoke-test)
            _describe 'Hermes OCR command' subcommands
            ;;
          hermes-encode)
            subcommands=(status install reconcile start stop restart logs smoke-test uninstall)
            _describe 'Hermes encode command' subcommands
            ;;
          immich-ml)
            subcommands=(status install sync-models start stop restart logs smoke-test)
            _describe 'Immich ML command' subcommands
            ;;
          omlx)
            subcommands=(status install upgrade start stop restart logs models key)
            _describe 'oMLX command' subcommands
            ;;
          splash)
            subcommands=(status endpoint start stop restart logs)
            _describe 'Splash command' subcommands
            ;;
          services)
            if (( CURRENT == 3 )); then
              subcommands=(list status start stop restart logs)
              _describe 'service action' subcommands
            elif (( CURRENT == 4 )); then
              subcommands=(omlx splash hermes-ocr hermes-encode immich-ml hermes container 'container\:hermes-agent')
              _describe 'service (or container:<id>)' subcommands
            else
              _arguments '--yes[confirm runtime-wide interruption]'
            fi
            ;;
          uninstall)
            if (( CURRENT == 3 )); then
              subcommands=(help hermes hermes-desktop hermes-ocr hermes-encode immich-ml omlx container all)
              _describe 'component' subcommands
            else
              _arguments '--purge[also delete Mana data]' \
                '--keep-models[preserve oMLX model weights]' \
                '--keep-config[preserve oMLX settings]' \
                '--yes[skip confirmation]' \
                '--dry-run[show actions without changing anything]'
            fi
            ;;
          doctor)
            _arguments '--fix[repair detected app, runtime, and container issues]' \
              '--yes[confirm disruptive repairs]'
            ;;
          update)
            _arguments '--no-flake[skip updating flake inputs]' \
              '--no-brew[skip the explicit Homebrew upgrade]'
            ;;
        esac
      }
      compdef _mana mana
    '';
    shellAliases = {
      # Modelops: cd bookmark only. Workflow commands are intentionally NOT aliased
      # — see modelops/README.md and run them yourself to learn the toolchain.
      modelops = "cd ~/repo/mana/modelops";
    };
  };

  # ── Starship prompt ──────────────────────────────────────────
  programs.starship = {
    enable = true;
    enableZshIntegration = true;
    settings = {
      # Minimal preset — tweak to taste
      add_newline = false;
      format = "$directory$git_branch$git_status$character";

      character = {
        success_symbol = "[›](bold green)";
        error_symbol = "[›](bold red)";
      };

      directory = {
        truncation_length = 3;
        truncate_to_repo = true;
      };

      git_branch = {
        format = "[$branch]($style) ";
        style = "bold purple";
      };

      git_status = {
        format = "[$all_status$ahead_behind]($style) ";
        style = "bold red";
      };
    };
  };

  # ── Tmux ─────────────────────────────────────────────────────
  programs.tmux = {
    enable = true;
    terminal = "screen-256color";
    escapeTime = 10;
    historyLimit = 10000;
  };

  # ── GitHub CLI ───────────────────────────────────────────────
  programs.gh = {
    enable = true;
  };

  # ── SSH ──────────────────────────────────────────────────────
  programs.ssh = {
    enable = true;
    enableDefaultConfig = false;
    settings = {
      "*" = {
        UseKeychain = "yes";
        AddKeysToAgent = "yes";
      };
    };
  };

  # ── Git ──────────────────────────────────────────────────────
  # User identity is intentionally not declared here — set it locally:
  #   GIT_CONFIG_GLOBAL=~/.gitconfig git config --global user.name  "Your Name"
  #   GIT_CONFIG_GLOBAL=~/.gitconfig git config --global user.email "you@example.com"
  # Why GIT_CONFIG_GLOBAL? home-manager owns ~/.config/git/config as a
  # read-only symlink into the nix store, so plain `git config --global`
  # fails with EACCES. Writing to ~/.gitconfig works — git merges both.
  programs.git = {
    enable = true;
    settings = {
      init.defaultBranch = "main";
      pull.rebase = true;
    };
  };

}
