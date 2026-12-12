{
  description = "Declarative macOS dev environment for the Hermes agent (Nix + nix-darwin + Home Manager)";

  inputs = {
    nixpkgs.url = "git+https://github.com/NixOS/nixpkgs?ref=nixpkgs-26.05-darwin&shallow=1";

    nix-darwin = {
      url = "git+https://github.com/LnL7/nix-darwin?ref=nix-darwin-26.05&shallow=1";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    home-manager = {
      url = "git+https://github.com/nix-community/home-manager?ref=release-26.05&shallow=1";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, nix-darwin, home-manager, ... }: let
    system = "aarch64-darwin";
    pkgs = import nixpkgs { inherit system; };
    splash = pkgs.callPackage ./nix/splash.nix { };
    companionPackages = {
      hermes-ocr = pkgs.callPackage ./nix/hermes-ocr.nix { };
      hermes-encode = pkgs.callPackage ./nix/hermes-encode.nix { };
      immich-ml = pkgs.callPackage ./nix/immich-ml.nix { };
    };

    # ── Per-machine identity ─────────────────────────────────────
    # Personalization lives in ./local.nix (gitignored), so this file
    # stays clean for upstream pulls. `mana bootstrap` generates local.nix
    # on first run from `id -un` and `scutil --get LocalHostName`. To
    # override manually, create ./local.nix with:
    #   { username = "jane"; hostname = "jane-mbp"; }
    # then use mana bootstrap/mana update to rebuild.
    #
    # NOTE: lifecycle scripts build a temporary source from tracked files plus
    # local.nix. Ignored secrets stay out of Nix and the Git index stays clean.
    defaults = {
      username = "your-username";
      hostname = "your-hostname";
      companions = {
        hermes-ocr = {
          install = false;
          launchAtBoot = false;
        };
        hermes-encode = {
          install = false;
          launchAtBoot = false;
        };
        immich-ml = {
          install = false;
          launchAtBoot = false;
        };
      };
      apps = {
        hermes-desktop = {
          install = true;
          version = "1.0.2";
        };
        hermes-agent.install = true;
        splash = {
          install = false;
          launchAtBoot = true;
          maxContext = 262144;
          maxMemory = "48G";
        };
      };
    };
    local = if builtins.pathExists ./local.nix then import ./local.nix else {};
    cfg = (defaults // local) // {
      companions = pkgs.lib.recursiveUpdate
        defaults.companions
        (local.companions or {});
      apps = pkgs.lib.recursiveUpdate
        defaults.apps
        (local.apps or {});
    };
    inherit (cfg) username hostname;
  in {
    packages.${system} = companionPackages // { inherit splash; };

    checks.${system} = {
      hermes-ocr = companionPackages.hermes-ocr;
      hermes-encode = companionPackages.hermes-encode;
      immich-ml = companionPackages.immich-ml;
    };

    # Empty Home Manager activation removes Mana's managed files/packages before
    # the nix-darwin uninstaller runs or a pre-Mana system is reactivated.
    darwinConfigurations."${hostname}-uninstall" = nix-darwin.lib.darwinSystem {
      inherit system;
      modules = [
        home-manager.darwinModules.home-manager
        {
          nix.enable = false;
          system.primaryUser = username;
          system.stateVersion = 5;
          users.users.${username}.home = "/Users/${username}";
          home-manager.useGlobalPkgs = true;
          home-manager.useUserPackages = true;
          home-manager.users.${username} = {
            home.username = username;
            home.homeDirectory = "/Users/${username}";
            home.stateVersion = "25.05";
            manual.manpages.enable = false;
          };
        }
      ];
    };
    darwinConfigurations.${hostname} = nix-darwin.lib.darwinSystem {
      inherit system;
      specialArgs = {
        inherit username;
      };
      modules = [
        ./darwin.nix
        home-manager.darwinModules.home-manager
        ({ pkgs, ... }: {
          home-manager.useGlobalPkgs = true;
          home-manager.useUserPackages = true;
          home-manager.backupFileExtension = "hm-backup";
          home-manager.backupCommand = pkgs.writeShellScript "mana-home-manager-backup" ''
            set -eu

            if [ "$#" -ne 1 ]; then
              echo "usage: mana-home-manager-backup PATH" >&2
              exit 2
            fi

            target="$1"
            backup="$target.hm-backup"
            index=1
            while [ -e "$backup" ] || [ -L "$backup" ]; do
              backup="$target.hm-backup.$index"
              index=$((index + 1))
            done

            echo "Moving existing file '$target' to '$backup'" >&2
            ${pkgs.coreutils}/bin/mv -- "$target" "$backup"
          '';
          home-manager.extraSpecialArgs = {
            inherit username;
            inherit companionPackages;
            companions = cfg.companions;
            apps = cfg.apps;
          };
          home-manager.users.${username} = import ./home.nix;
        })
      ];
    };
  };
}
