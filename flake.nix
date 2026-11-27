{
  # `nix run github:thekorn/run-that-zig` runs rtz; `nix build` builds it into
  # ./result. The development environment is devenv (devenv.nix); this flake
  # only packages rtz. flake.lock pins the same nixpkgs revision as devenv.lock,
  # so both use the same Zig 0.17.1.
  description = "rtz: pm2 reimplemented in Zig";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      packages = forAllSystems (pkgs: {
        rtz = pkgs.callPackage ./nix/rtz.nix { zig = pkgs.zig_0_17; };
        default = self.packages.${pkgs.stdenv.hostPlatform.system}.rtz;
      });

      apps = forAllSystems (pkgs: {
        default = {
          type = "app";
          program = "${self.packages.${pkgs.stdenv.hostPlatform.system}.rtz}/bin/rtz";
          meta.description = "rtz: pm2 reimplemented in Zig";
        };
      });
    };
}
