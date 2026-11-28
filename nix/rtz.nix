# The rtz package, built by flake.nix.
{
  lib,
  stdenv,
  runCommand,
  zig,
}:

let
  fs = lib.fileset;

  # Zig packages from build.zig.zon (zlinter, which build.zig imports even
  # when only rtz is built, and nanoui for the Mac app). Zig 0.17 extracts
  # them into ./zig-pkg, so that directory is fetched here, with network
  # access, as a fixed-output derivation. When build.zig.zon's dependencies
  # change, set hash to "" and use the hash the build reports.
  deps = runCommand "rtz-zig-deps"
    {
      src = fs.toSource {
        root = ../.;
        fileset = fs.unions [
          ../build.zig
          ../build.zig.zon
        ];
      };
      nativeBuildInputs = [ zig ];
      outputHashMode = "recursive";
      outputHash = "sha256-Yi4SAE/PY29Uc3GCboupiDJW0fgw3Y6E3e+NiXjyY8w=";
    }
    ''
      export ZIG_GLOBAL_CACHE_DIR=$(mktemp -d)
      cp -r $src/. . && chmod -R u+w .
      zig build --fetch
      mv zig-pkg $out
    '';
in
stdenv.mkDerivation {
  pname = "rtz";
  version = "0.1.0";

  src = fs.toSource {
    root = ../.;
    fileset = fs.unions [
      ../build.zig
      ../build.zig.zon
      ../test_runner.zig
      ../src
    ];
  };

  nativeBuildInputs = [ zig.hook ];

  postConfigure = ''
    cp -r ${deps} zig-pkg
    chmod -R u+w zig-pkg
  '';

  # The unit and e2e tests start daemons and child processes; run them with
  # `zig build test` and `zig build e2e` in `devenv shell` instead.
  dontUseZigCheck = true;

  meta = {
    description = "pm2 reimplemented in Zig";
    homepage = "https://github.com/thekorn/run-that-zig";
    mainProgram = "rtz";
    platforms = lib.platforms.unix;
  };
}
