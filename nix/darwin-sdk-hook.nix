# Shell hook shared by devenv.nix (enterShell) and the flake's devShell
# (shellHook). Zig skips its macOS SDK lookup when NIX_CFLAGS_COMPILE or
# NIX_LDFLAGS is set, so without this desktop/ cannot find AppKit, Metal, or
# libobjc.
{ pkgs }:

pkgs.lib.optionalString pkgs.stdenv.hostPlatform.isDarwin ''
  export NIX_CFLAGS_COMPILE="$NIX_CFLAGS_COMPILE -iframework $SDKROOT/System/Library/Frameworks"
  export NIX_LDFLAGS="$NIX_LDFLAGS -L$SDKROOT/usr/lib"
''
