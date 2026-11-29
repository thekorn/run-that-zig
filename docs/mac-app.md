# Mac app

`src/desktop/` is a macOS app for rtz, drawn with
[nanoui](https://github.com/justrach/nanoui) in the look of its activity
monitor, [nanomon](https://github.com/justrach/nanomon) (its warm light and
dark palettes, sidebar and dot graphs): a window version of `rtz monit`. The
sidebar lists the daemon's apps once a second; the selected app's page shows
its CPU and memory over the last two minutes, its output and error logs, and
its details and files. Its buttons run the `rtz` CLI bundled in the app: Start… (a script
or an ecosystem file, started from that file's directory), Restart, Reload,
Stop, Start, Flush logs, Delete, Save and Resurrect. When no daemon answers on
`$RTZ_HOME/rtz.sock`, it offers to start one or resurrect the saved apps.

```sh
zig build app        # zig-out/RTZ.app (with rtz in Contents/MacOS), zig-out/bin/rtz-desktop
zig build run-app    # open the window
zig build test       # on macOS, also renders the view offscreen with nanoui's ui.Tester
open zig-out/RTZ.app
```

The app is built in the same build as the CLI, so the two always match;
`zig build` alone builds only the CLI, also on macOS. Opened from the Finder,
an app gets launchd's short `PATH`, so the app puts `/opt/homebrew/bin` and `/usr/local/bin` first for the daemon it starts
and the apps that daemon runs (`node`, `python3`). An already running daemon
keeps the environment it started with.

![The rtz Mac app showing the sample app's CPU, memory, logs and details](rtz-mac-app.png)
