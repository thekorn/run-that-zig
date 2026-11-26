# zig-cov (https://github.com/ericsssan/zcov), used by `devenv shell`'s
# `coverage` script. It is not in nixpkgs and tracks Zig master, so it is
# pinned to a commit verified with Zig 0.17.1.
{ stdenv, fetchFromGitHub, zig }:

stdenv.mkDerivation {
  pname = "zig-cov";
  version = "0-unstable-2026-07-31";
  src = fetchFromGitHub {
    owner = "ericsssan";
    repo = "zcov";
    rev = "d5b606ab43b31fbf4ba88b6484be95cb03747de2";
    hash = "sha256-1btQKPw+8kZmcQOsfYldKg1wbxS3XGaiq9Ie7YMfsk0=";
  };
  nativeBuildInputs = [ zig.hook ];
  # Installs bin/zig-cov and lib/zig-cov-rt.o, where zig-cov looks for it.
  zigBuildFlags = [ "-Doptimize=ReleaseSafe" ];
  dontUseZigCheck = true;
}
