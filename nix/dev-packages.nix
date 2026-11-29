# Development packages besides Zig and ZLS, shared by devenv.nix and the
# flake's devShell so `devenv shell` and `nix develop` provide the same tools.
{ pkgs }:

[
  pkgs.nodejs # evaluates .config.js ecosystem files
  pkgs.jq # used by tests/e2e.sh
  pkgs.just # runs the justfile's recipes
  (pkgs.callPackage ./zig-cov.nix { zig = pkgs.zig_0_17; })
]
