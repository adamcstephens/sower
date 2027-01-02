{
  inputs = {
    nixpkgs.url = "https://channels.nixos.org/nixos-unstable/nixexprs.tar.zst";
    flake-parts.url = "github:hercules-ci/flake-parts";
    crane.url = "github:ipetkov/crane";
  };

  outputs =
    inputs@{ flake-parts, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } (
      { ... }:
      {
        imports = [
          ./nix/flake/part.nix
          ./nix/packages/part.nix
          ./nix/tests/part.nix
        ];

        systems = [
          "x86_64-linux"
          "aarch64-linux"
        ];

        perSystem =
          {
            lib,
            pkgs,
            self',
            ...
          }:
          let
            version = builtins.readFile ./VERSION;

            beamPackages = pkgs.beamMinimal29Packages.overrideScope (
              _: prev: {
                elixir = prev.elixir_1_20;
              }
            );

            craneLib = inputs.crane.mkLib pkgs;

            chromiumFonts = pkgs.writeText "sower-dev-fonts.conf" ''
              <?xml version="1.0"?>
              <!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
              <fontconfig>
                <dir>${pkgs.dejavu_fonts.minimal}/share/fonts</dir>
                <include ignore_missing="yes">/etc/fonts/fonts.conf</include>
                <cachedir prefix="xdg">fontconfig</cachedir>
              </fontconfig>
            '';

            devChromium = pkgs.writeTextFile {
              name = "sower-dev-chromium";
              executable = true;
              text = ''
                #!/usr/bin/env bash
                export FONTCONFIG_FILE=${chromiumFonts}
                exec ${lib.getExe pkgs.chromium} "$@"
              '';
            };
          in
          {
            _module.args = {
              inherit beamPackages craneLib version;
            };

            devShells = {
              ci = pkgs.mkShell {
                packages = [
                  pkgs.niks3
                  self'.packages.sower
                ];
              };

              default = pkgs.mkShell {
                packages = [
                  # elixir
                  beamPackages.erlang
                  beamPackages.elixir
                  beamPackages.hex

                  # rust
                  pkgs.cargo
                  pkgs.cargo-edit
                  pkgs.clippy
                  pkgs.rustc
                  pkgs.rust-analyzer
                  pkgs.rustfmt

                  pkgs.attic-client
                  pkgs.niks3
                  pkgs.nushell

                  # dev tools
                  pkgs.agent-browser
                  pkgs.entr
                  pkgs.getent
                  pkgs.just
                  pkgs.npins
                  pkgs.nvfetcher
                  pkgs.postgresql_17
                  pkgs.process-compose
                  pkgs.s5cmd
                ]
                ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux [
                  # elixir
                  pkgs.inotify-tools
                  pkgs.chromium
                  pkgs.cloud-hypervisor
                  pkgs.e2fsprogs
                ];

                env = {
                  # prevent mix from trying to download binaries
                  TAILWIND_PATH = lib.getExe pkgs.tailwindcss_3;
                  ESBUILD_PATH = lib.getExe pkgs.esbuild;
                  TZDIR = "${pkgs.tzdata}/share/zoneinfo";
                }
                // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
                  AGENT_BROWSER_EXECUTABLE_PATH = devChromium;
                };

                shellHook = ''
                  if sower_root=$(git rev-parse --show-toplevel 2>/dev/null) && [[ -f "$sower_root/.services/dev-env.sh" ]]; then
                    source "$sower_root/.services/dev-env.sh" "$sower_root" || exit 1
                  fi
                  unset sower_root
                '';
              };
            };
          };

        sower.devshells.enable = true;
      }
    );
}
