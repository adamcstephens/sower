{
  inputs,
  lib,
  self,
  ...
}:
{
  perSystem =
    {
      beamPackages,
      pkgs,
      ...
    }:
    {
      checks = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        default = pkgs.callPackage ./e2e.nix {
          flake = self;
        };
        ${if pkgs.stdenv.hostPlatform.system == "x86_64-linux" then "image" else null} =
          pkgs.callPackage ./image.nix
            {
              flake = self;
              inherit beamPackages;
            };
      };

      packages = {
        tests-seed-manifest = pkgs.callPackage ./seed-manifest.nix {
          sowerLib = self.lib;
          inherit inputs;
          sowerModule = self.flakeModules.sower;
        };
      };
    };
}
