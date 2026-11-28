{ pkgs, ... }:

{
  # Lets Zig find the macOS SDK; shared with the flake's devShell.
  enterShell = import ./nix/darwin-sdk-hook.nix { inherit pkgs; };

  # Zig 0.17.1 from nixpkgs (zig_0_17), pinned by devenv.lock. ZLS comes with it.
  languages.zig = {
    enable = true;
    package = pkgs.zig_0_17;
  };

  # Shared with the flake's devShell.
  packages = import ./nix/dev-packages.nix { inherit pkgs; };

  # Unit-test line coverage of src/; extra arguments go to zig-cov, such as
  # --format=html --output=coverage.html.
  scripts.coverage.exec = ''
    zig-cov test --project="$DEVENV_ROOT" --include="$DEVENV_ROOT/src/" "$@"
  '';

  enterTest = ''
    # devenv test only shows the script's stderr; stdout goes to its log.
    exec >&2
    zig version | grep -Fx 0.17.1
    zig build test
    zig build e2e
  '';
}
