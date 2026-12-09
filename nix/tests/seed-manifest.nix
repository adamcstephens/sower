{
  inputs,
  pkgs,
  sowerLib,
  sowerModule,
}:
let
  target = pkgs.runCommand "seed-target" { } ''
    mkdir --parents "$out"
    echo ready > "$out/ready"
  '';
  system = pkgs.stdenv.hostPlatform.system;
  seedJobs = {
    "seed/example" = sowerLib.mkSeed {
      inherit pkgs target;
      name = "example";
      type = "nixos";
      tags = { inherit system; };
    };
  };
  seed = seedJobs."seed/example";
  meta =
    (pkgs.lib.evalModules {
      modules = [
        ../nixos/seed.nix
        {
          _module.args.pkgs = pkgs;
          sower.seed.meta = {
            name = "overridden";
            seed_type = "service";
            tags = {
              system = "overridden-system";
              nixos_version = "overridden-version";
              origin = "configuration";
            };
          };
        }
      ];
    }).config.sower.seed.meta;
  nixosConfig = {
    inherit pkgs;
    config.system.build.toplevel = target;
    config.system.nixos.version = "26.11";
    config.sower.seed.meta =
      (pkgs.lib.evalModules {
        modules = [
          ../nixos/seed.nix
          { _module.args.pkgs = pkgs; }
        ];
      }).config.sower.seed.meta;
  };
  nixosJobs =
    (sowerLib.genNixosPackages {
      example = nixosConfig;
      override = nixosConfig // {
        config = nixosConfig.config // {
          sower.seed = { inherit meta; };
        };
      };
    }).${system};
  nixosSeed = nixosJobs."nixos/example";
  overrideSeed = nixosJobs."nixos/override";
  homeJobs =
    (sowerLib.genHomeManagerPackages {
      example = {
        inherit pkgs;
        activationPackage = target;
        config.home = {
          username = "alice";
          homeDirectory = "/home/alice";
          version.release = "26.11";
        };
      };
    }).${system};
  homeSeed = homeJobs."home/example";
  seedArgs = { inherit pkgs system; };
  serviceTarget = target.overrideAttrs { meta.sower.seed.type = "service"; };
  shellTarget = outputSystem: pkgs.mkShell { name = "seed-example-shell-${outputSystem}"; };
  systems = [
    "aarch64-linux"
    "x86_64-linux"
  ];
  evaluateJobs =
    sower:
    let
      fixture =
        inputs.flake-parts.lib.mkFlake
          {
            inputs = inputs // {
              self = fixture;
            };
          }
          {
            inherit systems sower;
            imports = [ sowerModule ];
            perSystem =
              { system, ... }:
              {
                _module.args.pkgs = pkgs;
                packages.example = target;
                packages.daemon = serviceTarget;
                devShells.example = shellTarget system;
              };
          };
    in
    fixture.sowerJobs;
  rawJobs = {
    "packages/daemon" = serviceTarget;
    "packages/example" = target;
  };
  packageSeeds = outputSystem: {
    "seed/package/example" =
      (sowerLib.mkSeedPackage {
        inherit pkgs;
        system = outputSystem;
      } "example" target).value;
    "seed/service/daemon" =
      (sowerLib.mkSeedPackage {
        inherit pkgs;
        system = outputSystem;
      } "daemon" serviceTarget).value;
  };
  shellSeeds = outputSystem: {
    "seed/devshell/example" =
      (sowerLib.mkSeedDevShell {
        inherit pkgs;
        system = outputSystem;
      } "example" (shellTarget outputSystem)).value;
  };
  both = evaluateJobs {
    packages.seeds.enable = true;
    devshells.seeds.enable = true;
    devshells.enable = true;
  };
  hostJobs = both.${system};
  shell = (sowerLib.mkSeedDevShell seedArgs "example" target).value;
  checkJobs =
    actual: expected:
    let
      drvPaths = builtins.mapAttrs (_: job: job.drvPath);
    in
    builtins.mapAttrs (_: drvPaths) actual == pkgs.lib.genAttrs systems (s: drvPaths (expected s));
  invalid = sowerLib.mkSeedPackage seedArgs "invalid" (
    target.overrideAttrs { meta.sower.seed.type = "daemon"; }
  );
  closure = pkgs.closureInfo {
    rootPaths = [
      seed
      nixosSeed
      overrideSeed
      homeSeed
    ];
  };
  unsupportedMeta = nixosConfig // {
    config = nixosConfig.config // {
      sower.seed.meta.unsupported = true;
    };
  };
  unsupportedOption =
    (pkgs.lib.evalModules {
      modules = [
        ../nixos/seed.nix
        {
          _module.args.pkgs = pkgs;
          sower.seed.meta.unsupported = true;
        }
      ];
    }).config.sower.seed.meta;
  check = pkgs.writers.writePython3Bin "check-seed-manifest" {
    libraries = [ pkgs.python3Packages.jsonschema ];
  } (builtins.readFile ./seed-manifest-check.py);
in
assert
  builtins.attrNames nixosJobs == [
    "nixos/example"
    "nixos/override"
  ];
assert builtins.attrNames homeJobs == [ "home/example" ];
assert checkJobs (evaluateJobs { }) (_: rawJobs);
assert checkJobs (evaluateJobs {
  packages.enable = false;
  packages.seeds.enable = true;
}) packageSeeds;
assert checkJobs (evaluateJobs { devshells.seeds.enable = true; }) (s: rawJobs // shellSeeds s);
assert checkJobs both (
  s: rawJobs // { "devshells/example" = shellTarget s; } // packageSeeds s // shellSeeds s
);
assert !(builtins.tryEval invalid.value.drvPath).success;
assert
  !(builtins.tryEval (sowerLib.mkSeedNixos "unsupported" unsupportedMeta).value.drvPath).success;
assert !(builtins.tryEval (builtins.deepSeq unsupportedOption true)).success;
pkgs.stdenv.mkDerivation {
  name = "seed-manifest-test";
  dontUnpack = true;
  nativeBuildInputs = [ check ];
  installPhase = ''
    check-seed-manifest "${seed}" "${target}" "${../seed-manifest.schema.json}" "${nixosSeed}" "${homeSeed}" "${system}" "${overrideSeed}" "${closure}/store-paths" \
      "${hostJobs."seed/package/example"}" "${hostJobs."seed/service/daemon"}" "${shell}"
    touch "$out"
  '';
}
