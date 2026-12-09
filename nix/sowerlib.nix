{
  inputs,
  lib,
  supportedSystems ? [
    "x86_64-linux"
    "aarch64-linux"
  ],
}:
rec {
  mkImage = import ./image { inherit inputs lib; };

  mkSeed =
    {
      pkgs,
      name,
      type,
      target,
      tags ? { },
    }:
    let
      manifest = pkgs.writeText "seed-manifest-input.json" (
        builtins.toJSON {
          version = 1;
          inherit name tags;
          seed_type = type;
          artifact = "${target}";
        }
      );
      validator = pkgs.callPackage ./packages/seed-manifest-validator.nix { };
    in
    pkgs.stdenv.mkDerivation {
      name = "seed-${name}";
      dontUnpack = true;
      nativeBuildInputs = [ validator ];
      installPhase = ''
        runHook preInstall
        mkdir --parents "$out"
        cp "${manifest}" "$out/seed.json"
        validate-seed-manifest "${./seed-manifest.schema.json}" "$out/seed.json"
        runHook postInstall
      '';
    };

  mkSeedPackage =
    { pkgs, system }:
    name: target:
    let
      type = target.meta.sower.seed.type or "package";
    in
    assert lib.assertMsg (builtins.elem type [
      "package"
      "service"
    ]) "packages.${system}.${name}: meta.sower.seed.type must be package or service";
    lib.nameValuePair "seed/${type}/${name}" (mkSeed {
      inherit
        pkgs
        name
        target
        type
        ;
      tags = { inherit system; };
    });

  mkSeedDevShell =
    { pkgs, system }:
    name: target:
    lib.nameValuePair "seed/devshell/${name}" (mkSeed {
      inherit pkgs name target;
      type = "devshell";
      tags = { inherit system; };
    });

  mkSeedNixos =
    name: nixosConfig:
    let
      meta = lib.recursiveUpdate {
        inherit name;
        seed_type = "nixos";
        tags = {
          inherit (nixosConfig.pkgs.stdenv.hostPlatform) system;
          nixos_version = nixosConfig.config.system.nixos.version;
        };
      } (nixosConfig.config.sower.seed.meta or { });
    in
    assert lib.assertMsg (
      builtins.attrNames meta == [
        "name"
        "seed_type"
        "tags"
      ]
    ) "sower.seed.meta supports only name, seed_type, and tags";
    lib.nameValuePair "nixos/${name}" (mkSeed {
      pkgs = nixosConfig.pkgs;
      inherit (meta) name tags;
      type = meta.seed_type;
      target = nixosConfig.config.system.build.toplevel;
    });

  mkSeedHomeManager =
    name: homeConfig:
    lib.nameValuePair "home/${name}" (mkSeed {
      pkgs = homeConfig.pkgs;
      inherit name;
      type = "home-manager";
      target = homeConfig.activationPackage;
      tags = {
        inherit (homeConfig.pkgs.stdenv.hostPlatform) system;
        inherit (homeConfig.config.home) username homeDirectory;
        inherit (homeConfig.config.home.version) release;
      };
    });

  genNixosPackages =
    nixosConfigurations:
    let
      nixos =
        system:
        lib.pipe nixosConfigurations [
          (lib.filterAttrs (_: nixosConfig: nixosConfig.pkgs.stdenv.hostPlatform.system == system))
          (lib.mapAttrs' mkSeedNixos)
        ];
    in
    lib.listToAttrs (
      lib.map (system: {
        name = system;
        value = nixos system;
      }) supportedSystems
    );

  genHomeManagerPackages =
    homeConfigurations:
    let
      home =
        system:
        lib.pipe homeConfigurations [
          (lib.filterAttrs (_: homeConfig: homeConfig.pkgs.stdenv.hostPlatform.system == system))
          (lib.mapAttrs' mkSeedHomeManager)
        ];
    in
    lib.listToAttrs (
      lib.map (system: {
        name = system;
        value = home system;
      }) supportedSystems
    );

  prefixFlakeSystemOutputs =
    prefix: output:
    lib.pipe output [
      lib.attrNames
      (lib.foldl (
        acc: system:
        acc
        // (
          let
            finalOutput = lib.mapAttrs' (name: p: lib.nameValuePair "${prefix}/${name}" p) output.${system};
          in
          {
            "${system}" = finalOutput;
          }
        )
      ) { })
    ];
}
