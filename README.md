<p align="center">
  <img src="assets/rtz-icon-dark.png" alt="rtz app icon" width="128">
</p>

# run-that-zig

![rtz demo: ecosystem start, cluster scale and zero-downtime reload, autorestart, logs, watch mode, monit, save and resurrect](docs/rtz-demo.gif)

`rtz` is a reimplementation of [pm2](https://pm2.keymetrics.io/) in Zig 0.17.
It keeps pm2's user-facing side (commands, options, ecosystem files, log
layout and `jlist` output) and uses its own daemon protocol and home directory.

Status: the daemon/runner works on Linux and macOS in fork mode, with watch
mode and log rotation, and on Linux in cluster mode. Startup scripts work with
systemd, openrc and launchd.

New to rtz? [docs/getting-started.md](docs/getting-started.md) is a short
walkthrough: install, start an app, logs, save and resurrect.

## Install

With Nix:

```sh
nix run github:thekorn/run-that-zig -- start app.js   # run rtz without installing it
nix profile add github:thekorn/run-that-zig           # install rtz
```

From a checkout, with Zig 0.17.1 (`devenv shell` or `nix develop` provide it,
along with `just`):

```sh
zig build              # zig-out/bin/rtz
just run-app ls        # build rtz and run it with these arguments
```

## First steps

`examples/sample.js` is a small app that logs a tick every second. The first
command starts the daemon in the background.

```sh
rtz start examples/sample.js --name sample   # start an app
rtz ls                                       # list apps with status, CPU and memory
rtz logs sample --lines 20                   # show recent output and follow it
rtz stop sample                              # stop it (rtz start sample starts it again)
rtz save                                     # remember the app list
rtz kill && rtz resurrect                    # stop the daemon, then bring the saved apps back
rtz start examples/ecosystem.yml --env production   # apps from an ecosystem file, as in pm2
```

`rtz help` lists the commands and start options.

## Mac app

On macOS, rtz also comes as a window app, a graphical `rtz monit`.

```sh
zig build app          # builds zig-out/RTZ.app, with rtz bundled inside
open zig-out/RTZ.app
```

![The rtz Mac app showing the sample app's CPU, memory, logs and details](docs/rtz-mac-app.png)

## Documentation

- [Getting started](docs/getting-started.md): install, first app, logs, save and resurrect
- [Usage](docs/usage.md): supported commands, targets, start options, `send`/`attach`, `serve`, `report`, `slist` and `rtz monit`
- [Configuration](docs/configuration.md): ecosystem file keys, environment and YAML
- [Logs](docs/logs.md): `rtz logs` output formats and log rotation
- [Cluster mode](docs/cluster-mode.md): instances, `scale`, zero-downtime `reload` and port sharing
- [Docker and podman apps](docs/docker-and-podman.md): supervising containers with `runtime: docker|podman`
- [Watch mode](docs/watch-mode.md): restarting on file changes
- [Cron restart](docs/cron-restart.md): restarting on a schedule
- [Startup scripts](docs/startup-scripts.md): `rtz startup` with systemd, openrc and launchd
- [Deploy](docs/deploy.md): `rtz deploy` from git
- [Mac app](docs/mac-app.md): the macOS window app
- [How the daemon works](docs/daemon.md): restart logic, `$RTZ_HOME` layout and protocol
- [Development](docs/development.md): Nix, build and test, justfile, devenv, coverage and lint
