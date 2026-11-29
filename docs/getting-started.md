# Getting started

`rtz` (run-that-zig) is a process manager in the style of
[pm2](https://pm2.keymetrics.io/), written in Zig. It keeps pm2's commands,
options and ecosystem files, so what you know from pm2 carries over, but it
runs its own daemon and keeps its state in `~/.rtz` instead of `~/.pm2`. It
works on Linux and macOS.

![rtz demo](rtz-demo.gif)

## Install

With Nix:

```sh
nix run github:thekorn/run-that-zig -- ls    # try it without installing
nix profile add github:thekorn/run-that-zig  # install rtz
```

From a checkout, with Zig 0.17.1 (`devenv shell` or `nix develop` provide it,
along with `just`):

```sh
zig build              # builds zig-out/bin/rtz
just run-app ls        # builds and runs rtz with these arguments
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
```

Apps can also come from an ecosystem file, as in pm2:

```sh
rtz start examples/ecosystem.yml --env production
```

## Mac app

On macOS, rtz also comes as a window app, a graphical `rtz monit`. It lists
the daemon's apps with their CPU and memory, logs and details. Its buttons
start, restart, reload, stop and delete apps and save or resurrect the list.

```sh
zig build app          # builds zig-out/RTZ.app, with rtz bundled inside
open zig-out/RTZ.app
```

![The rtz Mac app showing the sample app's CPU, memory, logs and details](rtz-mac-app.png)

## Next

`rtz help` lists the commands and start options. The
[README](../README.md#documentation) links the rest:
[every supported command](usage.md), [ecosystem file keys](configuration.md),
[cluster mode](cluster-mode.md), [watch mode](watch-mode.md),
[log rotation](logs.md#log-rotation), [startup scripts](startup-scripts.md)
and the [Mac app](mac-app.md).

## Slides

The [rtz pitch deck](https://link.excalidraw.com/p/readonly/Ds5UUzr8ZeHLN6VXJUOk)
(Excalidraw) gives a short overview of the project.
