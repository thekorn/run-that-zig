# Development

## Nix

```sh
nix run github:thekorn/run-that-zig -- start app.js   # run rtz without installing it
nix profile add github:thekorn/run-that-zig           # install rtz
nix build                                             # in a checkout: ./result/bin/rtz
```

The flake builds rtz for Linux (x86_64, aarch64) and aarch64-darwin.
`nix develop` provides the same tools as `devenv shell` (below), from
nix/dev-packages.nix, but not devenv's `coverage` script or `devenv test`.
flake.lock and devenv.lock pin the same nixpkgs, so both use the same Zig; they
are updated separately (`nix flake update`, `devenv update`). When the
dependencies in build.zig.zon change, update the hash in nix/rtz.nix.

## Build and test

```sh
zig build              # zig-out/bin/rtz
zig build test         # unit tests
zig build e2e          # end-to-end tests against a real daemon (needs bash, jq)
zig build lint         # zlinter (https://github.com/kurtwagner/zlinter)
zig build app          # the Mac app, zig-out/RTZ.app (macOS only; see mac-app.md)
```

The justfile wraps the common ones; `just` comes with `devenv shell` and
`nix develop`:

```sh
just check                    # zig fmt --check, lint, unit tests with coverage, e2e, macOS cross-build
just run-app ls               # build rtz and run it with these arguments
just run-app_release ls       # the same with -Doptimize=ReleaseFast
just run-mac-app              # build zig-out/RTZ.app and open its window (macOS only)
just run-mac-app_release      # the same with -Doptimize=ReleaseFast
```

The sources are split by entrypoint: `src/cli/` is the `rtz` command
(`main.zig`, the commands and `rtz monit`), `src/desktop/` the Mac app, and
`src/lib/` rtz's core that both import as `lib` (the daemon, config files,
watch mode, log rotation, startup scripts and the system calls under them).

With [devenv](https://devenv.sh), `devenv shell` provides Zig 0.17.1, ZLS,
node, jq and just, and `devenv test` runs the unit and end-to-end tests.

`coverage` in `devenv shell` reports the unit tests' line coverage of `src/`
with [zig-cov](https://github.com/ericsssan/zcov). Arguments go to
`zig-cov test`, for example `coverage --format=html --output=coverage.html`.
Without devenv, build zig-cov and run
`zig-cov test --include="$PWD/src/"`.
