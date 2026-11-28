{
  # `nix run github:thekorn/run-that-zig` runs rtz; `nix build` builds it into
  # ./result. The main development environment is devenv (devenv.nix);
  # `nix develop` gives the same tools from nix/dev-packages.nix. flake.lock
  # pins the same nixpkgs revision as devenv.lock, so both use Zig 0.17.1.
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

      # `nix develop`: the tools `devenv shell` provides, without devenv's
      # scripts and tests (`coverage`, `devenv test`).
      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = [
            pkgs.zig_0_17
            pkgs.zls_0_17
          ]
          ++ import ./nix/dev-packages.nix { inherit pkgs; };
          shellHook = import ./nix/darwin-sdk-hook.nix { inherit pkgs; };
        };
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
