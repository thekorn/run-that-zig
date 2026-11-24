{ pkgs, ... }:

{
  # Zig 0.17.1 from nixpkgs (zig_0_17), pinned by devenv.lock. ZLS comes with it.
  languages.zig = {
    enable = true;
    package = pkgs.zig_0_17;
  };

  packages = [
    pkgs.nodejs # evaluates .config.js ecosystem files
    pkgs.jq # used by tests/e2e.sh
  ];

  enterTest = ''
    # devenv test only shows the script's stderr; stdout goes to its log.
    exec >&2
    zig version | grep -Fx 0.17.1
    zig build test
    zig build e2e
  '';
}
