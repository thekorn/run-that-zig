# Common commands; `just` comes with `devenv shell` and `nix develop`.

# Recipe arguments reach the recipe's shell as "$@".
set positional-arguments

# Lists the recipes.
default:
    @just --list

# The macOS cross-build installs into .zig-cache so it keeps zig-out/bin/rtz.
# Format check, lint, unit tests with coverage, e2e tests and the macOS cross-build.
check:
    zig fmt --check build.zig build.zig.zon test_runner.zig src tests
    zig build lint
    zig-cov test --project="{{ justfile_directory() }}" --include="{{ justfile_directory() }}/src/"
    zig build e2e
    zig build -Dtarget=aarch64-macos --prefix .zig-cache/check-aarch64-macos

# Builds rtz and runs it with the given arguments, such as `just run-app ls`.
run-app *args:
    zig build run -- "$@"

# Like run-app, built with -Doptimize=ReleaseFast.
run-app_release *args:
    zig build run -Doptimize=ReleaseFast -- "$@"

# Builds the Mac app, zig-out/RTZ.app, and opens its window (macOS only).
run-mac-app *args:
    zig build run-app -- "$@"

# Like run-mac-app, built with -Doptimize=ReleaseFast.
run-mac-app_release *args:
    zig build run-app -Doptimize=ReleaseFast -- "$@"
