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

## Run with Nix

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
zig build app          # the Mac app, zig-out/RTZ.app (macOS only; see Mac app)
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

## Usage

```sh
rtz start app.js --name web -- --port 8080
rtz start "python3 worker.py"          # runs through bash -c, like pm2
rtz start ecosystem.config.js --env production --only web
rtz ls
rtz logs web --lines 50
rtz restart web
rtz stop all
rtz save && rtz kill && rtz resurrect
rtz start app.js --watch --ignore-watch "logs,*.tmp" --watch-delay 1
```

`examples/` has a small app to try this with: `sample.js` logs a tick every
`INTERVAL_MS` (default 1000) and exits on `SIGINT`/`SIGTERM`, and
`ecosystem.config.js` and `ecosystem.yml` start it as `sample`, with a 5 s
interval under `--env production`. Both start from any directory: unlike pm2,
rtz resolves a relative `cwd` in an ecosystem file against the file's folder.

```sh
rtz start examples/sample.js
rtz start examples/ecosystem.yml --env production
```

Supported commands: `start`, `stop`, `restart`, `reload`, `delete`, `list`
(`ls`, `l`, `ps`, `status`), `jlist`, `prettylist`, `describe`, `logs`,
`flush`, `reloadLogs`, `save`, `resurrect`, `reset`, `sendSignal`, `pid`,
`scale`, `startup`, `unstartup`, `ping`, `kill`, `startOrRestart`,
`startOrReload`, `startOrGracefulReload`, `cleardump`, `id`, `env`, `update`,
`send`, `attach`, `ecosystem` (`init`), `serve` (`expose`), `report`, `slist` (`sysinfos`), `examples`, `deploy`, and the module commands
`install`, `uninstall`, `set`, `multiset`, `unset`, `get`, `conf`, `config`. Run `rtz help` for the start options.

Targets work as in pm2: an id, a name, a namespace, `all`, or a config file.
`-` reads a JSON config from stdin (`cat apps.json | rtz start -`); `restart -`
skips apps that are not running, as pm2 does. `rtz logs /pattern/` shows
every app whose name matches the JavaScript-style regular expression,
including apps started later; rtz has its own small matcher, so lookarounds
and backreferences are not supported.

As pm2's processIsDead, a stop waits for the app's whole process group, not
just its main process: every `kill_retry_time` (default 100 ms) it checks
whether the group is gone, and after `kill_timeout` it SIGKILLs the group.
With `--no-treekill` only the main process counts.
Ecosystem files can be JSON, YAML (`.yml`/`.yaml`) or `.config.js` (evaluated
with `node`), and use pm2's keys: `script`, `args`, `interpreter`, `interpreter_args`, `cwd`, `env`,
`env_<name>`, `namespace`, `autorestart`, `max_restarts`, `min_uptime`,
`restart_delay`, `exp_backoff_restart_delay`, `kill_timeout`,
`max_memory_restart`, `stop_exit_codes`, `time`, `log_date_format`,
`out_file`, `error_file`, `log_file`, `pid_file`, `merge_logs`, `disable_logs`,
`watch`, `ignore_watch`, `watch_delay`, `cron_restart`, `instances`, `exec_mode`,
`instance_var`, `increment_var`, `wait_ready`, `listen_timeout`, `log_type`,
`autostart`, `treekill`, `filter_env`, `shutdown_with_message`, `uid` (alias `user`), `gid`,
`append_env_to_name`, `name_prefix` (names become `<prefix>:<name>`), `execute_command`, `kill_retry_time`,
and rtz's own `runtime`, `image`, `volumes`, `container_cwd` and `docker_args` (see
[Docker and podman apps](#docker-and-podman-apps)).

An app gets the environment of the shell that starts it, then `env`, then
`env_<name>` with `--env <name>`. As in pm2, `restart` and `reload` by name or
id keep the app's environment and say `Use --update-env to update environment
variables`; with `-a`/`--update-env` the shell's current environment is merged
in. `--env` there needs an ecosystem file, which always applies its env.
`filter_env` (`--filter-env [keys]`) limits what the app inherits from the
shell, at start and on `--update-env`: `true` (the flag alone) keeps only
`PATH`, `HOME`, `USER`, `LANG`, the `LC_*` variables and a few others, a
string drops that key, and a list drops every key containing one of its
entries.

Other start options from pm2: `--no-autostart` adds the app stopped,
`--no-treekill` stops only the main process instead of its process group,
`--log-type json` writes each chunk of output to the log files as a JSON
object (`message`, `timestamp`, `type`, `process_id`, `app_name`),
`--uid`/`--gid` run the app as another user (rtz must run as root; `HOME`
becomes that user's), `-x`/`--execute-command` forces fork mode,
`--shutdown-with-message` (`shutdown_with_message`, or `PM2_KILL_USE_MESSAGE`
for every app) stops a Node.js/Bun app by sending it `'shutdown'`, which it
receives with `process.on('message')`, instead of `kill_signal`, in fork and
cluster mode and for the old instance in a reload; `kill_timeout` still ends
in SIGKILL, and other apps get `kill_signal` as in pm2,
`-w`/`--write` saves the resolved config as `<name>-pm2.json`, `--attach`
streams the logs of the apps a command acted on, and `--no-daemon` starts
the daemon attached to the terminal (if none runs) and then streams every
app's logs until it exits; Ctrl-C stops both. Its own log still goes to
`rtz.log`. pm2's Node.js and PM2+ switches (`--no-vizion`, `--no-pmx`,
`--source-map-support`, `--trace`, `--v8`, `--parallel`, ...) are accepted
and ignored. `rtz ls --sort <field>[:desc]` sorts by `name` (the default),
`namespace`, `pid`, `id`, `cpu`, `memory`, `uptime` or `status`, and
`rtz ls -m` prints pm2's compact list. Unlike pm2, `rtz ls` does not switch
to the compact list when stdout is not a terminal.

YAML is read by rtz's own parser, with the types js-yaml (pm2's parser) gives
plain values: `true`/`false`, `null`/`~`, integers and floats; anything else,
like `300M`, is a string. It covers block mappings and lists, flow `[...]` and
`{...}`, quoted strings, `|`/`>` block text, and comments. Anchors, aliases,
tags, multi-line quoted strings and multiple documents are rejected with the
line number.

`rtz logs --json` and `rtz logs --format` stream new output only, as in pm2:
`--json` prints one object per output chunk (`message`, `timestamp` in UTC,
`type`, `process_id`, `app_name`) plus a `process_event` object for every
status change, and `--format` prints
`timestamp=YYYY-MM-DD-HH:mm:ssZZ app=<name> id=<id> type=out|error message=<line>`.
`--nostream` takes precedence over both.
`--timestamp [format]` puts the local time (default `YYYY-MM-DD-HH:mm:ss`, a
dayjs pattern) before each streamed line, and `--highlight <text>` marks the
first match in each line with a grey background. As in pm2, both apply to
streamed lines only, not to the tail printed first, and not with `--raw`;
`--highlight` also works with `--format`. Colors follow `NO_COLOR`,
`FORCE_COLOR` and whether stdout is a terminal.

`rtz ls`, `rtz describe`, `rtz logs` and rtz's messages use pm2's colors
under the same rule: grey table borders, cyan headers, ids and describe keys,
green, blue or red statuses, green (stdout) or red (stderr) `id|name |`
prefixes in logs, and green `[RTZ]`, red `[RTZ][ERROR]` and yellow
`[RTZ][WARN]` prefixes. The daemon log stays plain.

As in pm2's fork mode, an app's stdin is a pipe the daemon keeps open, so an
app reading stdin waits for input instead of seeing end of file.
`rtz send <pm_id> <line>` writes a line to it, and `rtz attach <pm_id>
[separator]` shows the app's output and sends every line you type (ended by
the separator instead of a newline when one is given). Cluster instances
get `/dev/null`, and both commands refuse them, as pm2 does.

`rtz serve [path] [port]` (or `expose`) serves a directory over HTTP as an
app named `static-page-server-<port>` (default `.` on 8080, or `--port`), as
pm2's Serve.js does: `/` serves `index.html`, a missing file a `404.html` from
the directory or `404 Not Found`, `--spa` serves `index.html` for unknown
paths, `--ftp` lists directories without an `index.html` (dotfiles hidden), and
`--basic-auth-username`/`--basic-auth-password` require those credentials.
Paths outside the directory get 403, and every 200 carries pm2's CORS headers.
The server is rtz itself (`rtz __serve`), so it needs no Node.js;
`PM2_SERVE_HOST` and the other `PM2_SERVE_*` variables work as in pm2.
`--monitor` (PM2+) is accepted and ignored.

`rtz report` prints pm2's issue report: daemon and client versions, paths,
user and uptime, system info, the process list and the last 20 lines of
`rtz.log`. `rtz slist` (or `sysinfos`, `-t`/`--tree` for a tree) prints the
host metrics pm2's SysMetrics collects (CPU, RAM, network, disk I/O and
filesystem usage) in the same shape. Rates come from two samples 500 ms
apart, where pm2's daemon reuses its previous sample; on macOS only RAM and
filesystems are reported.

`rtz deploy [file] <env> [command]` deploys from git with the ecosystem
file's `deploy.<env>` section, as pm2 does: `setup` clones `repo` into
`path/source` and links `path/current`, a plain `rtz deploy <env>` (or
`update`, or `ref <ref>`) fetches, resets to `ref`, records the commit in
`path/.deploys` and runs `post-deploy` (by default
`rtz startOrRestart <file> --env <env>`), and `revert [n]`, `curr`, `prev`,
`list` and `exec <cmd>` work as in pm2. The keys are pm2's: `user`, `host`
(one or a list, deployed in turn), `port`, `key`, `ssh_options`,
`forward-agent`, `needs_tty`, `fetch: "fast"`, `env` (exported for
`post-deploy`) and the `pre-setup`, `post-setup`, `pre-deploy-local`,
`pre-deploy` and `post-deploy` hooks. Without `--force`, a deploy refuses
uncommitted or unpushed local changes. pm2 runs visionmedia/deploy's shell
script; rtz runs the same commands itself, over `ssh`, or through local
`bash` when the host is `localhost`, and logs them to
`/tmp/rtz-deploy-$USER.log`. Hosts need `bash` and `git`, and `rtz` on their
PATH for the default `post-deploy`.

`rtz monit` (or `dashboard`, `dash`) is pm2's terminal dashboard: the process
list with memory, CPU and status, the selected app's logs newest first, its
metadata, and an empty Custom Metrics board (rtz apps report none). As in
pm2, left/right moves the focus (blue border) through the process list, logs,
custom metrics and metadata; up/down selects an app or scrolls the focused
board, Ctrl-up/down or PgUp/PgDn pages a focused log board, and q, Esc or
Ctrl-C exits.
`--lines N` sets how many log lines are kept per app (default 200, at most
10000), preloaded from the log files. Unlike pm2, the process list is widened
when needed so each line's status fits, and the mouse is not supported.

## Mac app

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

## Startup scripts

`rtz startup` installs a boot service that runs `rtz resurrect`, so the apps
saved with `rtz save` come back after a reboot; `rtz unstartup` removes it.
As in pm2, the init system is detected (or named: `systemd`, `openrc`, `launchd`), and
`-u/--user`, `--hp` (the user's home; the service uses its `.rtz`),
`--service-name` and `--wait-ip` (systemd waits for `network-online.target`)
are accepted.

- systemd: writes `/etc/systemd/system/rtz-<user>.service` (`Type=forking`,
  `PIDFile=$RTZ_HOME/rtz.pid`, `Restart=on-failure`) and enables it. Without
  root it prints the `sudo env PATH=...` command to run, as pm2 does.
- launchd: writes `~/Library/LaunchAgents/rtz.<user>.plist` and loads it.
  Unlike pm2, this needs no root, since it is a per-user agent.

- openrc: writes `/etc/init.d/rtz` (pm2 uses `/etc/init.d/pm2`) and runs
  `rc-update add rtz default`. As in pm2's script, start-stop-daemon runs
  `rtz resurrect` as the user, and stopping the service runs `rtz save` and
  then `rtz kill` as that user, so the list running at shutdown comes back.
  `RTZ_USER` in `/etc/conf.d/rtz` overrides the user. Needs root.

pm2's other init systems (upstart, rc.d, SMF) are not supported yet.
`rtz resurrect` without a dump reports it and exits 0, as pm2, so the service
starts cleanly before the first `rtz save`.

## Cluster mode

`-i N` or `instances: N` starts N instances (`0` or `max` is one per CPU, `-N`
is N fewer than the CPUs). Each gets its own pm_id, `NODE_APP_INSTANCE` (or
`instance_var`) from 0, `increment_var` if set, and, unless `merge_logs` is
set, its own `<name>-out-<id>.log` files. As in pm2, a Node or Bun script with
`instances` runs in cluster mode; any other script falls back to N fork-mode
instances. `rtz scale <name> N|+N|-N` sets, adds or removes instances.

`rtz reload` restarts cluster instances one at a time: it starts the new
process, waits until it listens (or calls `process.send('ready')` with
`--wait-ready`, up to `listen_timeout`, default 3000 ms), then stops the old one.

How instances share a port: pm2 uses Node's `cluster` module in its Node
daemon. rtz runs every instance as its own supervised process and loads
`src/lib/cluster_preload.js` with `node -r`:

- For the port the app declares (`port`, `--port` or `PORT`), the daemon
  opens one listening socket and every instance inherits it; the preload turns
  `listen(PORT)` into a listen on that socket. Instances accept from the same
  queue, and the socket stays open while a reload replaces them, so reloads
  drop no connections. This works on Linux and macOS with any Node version.
  Deleting the last app on the port closes it.
- A port the app does not declare gets `SO_REUSEPORT` instead. That needs
  Linux and Node ≥ 22.12, and a reload can reset connections queued on the old
  instance's socket unless the host sets `net.ipv4.tcp_migrate_req=1`.

Either way the kernel picks which instance accepts a connection, not pm2's
round-robin: under light load one instance may take most connections.

## Docker and podman apps

pm2 has no container runtime (`pm2-runtime` runs pm2 *inside* a container).
rtz can supervise containers next to native apps, with the same restart
policies, logs, `send`/`attach` and `rtz list`. This is Linux first; on macOS
(Docker Desktop) apps run, but CPU and memory read 0.

```json
{
  "name": "api",
  "runtime": "docker",
  "image": "node:22-alpine",
  "script": "node",
  "args": ["server.js"],
  "volumes": [".:/app"],
  "container_cwd": "/app",
  "port": 3000,
  "docker_args": ["--memory", "512m"],
  "env": { "NODE_ENV": "production" }
}
```

or `rtz start node --runtime docker --image node:22-alpine -- server.js`.
`runtime` is `docker` or `podman` (the default `native` runs the script on the
host). `script` and `args` are the container's command, run as is and never
looked up on the host; without `script` the image's own command runs and the
app is named after the image. `volumes` are `host:container[:mode]`, with host
paths relative to `cwd`; `container_cwd` is `-w`; `port` also publishes
`port:port`; `uid`/`gid` become `--user` (no root needed); `docker_args` are
passed to `run` as they are.

rtz supervises the engine's client, `<engine> run --rm -i --init --log-driver
none`:

- The container gets only the app's declared variables (`env`, `env_<name>`,
  `PORT`, `pm_id`, `NODE_APP_INSTANCE`, …), not the shell's, which would
  replace the image's `PATH` and `HOME`. `--update-env` leaves them alone.
- The app is `launching` until the engine has created the container, which
  includes pulling the image. If the engine cannot create it (exit 125 before
  a container exists: no such image, a bad option), the app is errored at
  once, without restarts.
- `kill_signal` reaches the container's processes through the client and
  `--init`. After `kill_timeout` rtz runs `<engine> kill`, since SIGKILL to
  the client would leave the container running. A signal death shows as exit
  code 128+N.
- CPU and memory come from the container's cgroup (cgroup v2), not the client.
- Containers carry `rtz.home`, `rtz.name` and `rtz.pm_id` labels. When a daemon
  starts, it removes containers of its `RTZ_HOME` that an earlier daemon left
  running (for example after a crash), so `rtz resurrect` starts them afresh.
- Not yet: cluster mode (refused), `shutdown_with_message` and `wait_ready`.
  `watch` sees host files, so it only makes sense with `volumes`.

## Cron restart

`cron_restart` (or `-c/--cron/--cron-restart`) restarts the app each time
the pattern matches, as pm2 does with croner: five fields, or six with
seconds first, in local time, plus `@yearly`, `@annually`, `@monthly`,
`@weekly`, `@daily` and `@hourly`. An app stopped with `rtz stop` is started
again at the next match (rtz warns about this); `delete` removes the
schedule and `0` turns it off. An invalid pattern fails `start` with
`Cron pattern error`.

## Watch mode

`watch: true` watches the app's `cwd` recursively; `watch` can also be a path
or a list of paths. Changes restart the app after `watch_delay` (milliseconds
in config files, seconds or `Nms` with `--watch-delay`). As in pm2:

- Without `ignore_watch`, dotfiles and `node_modules` are ignored. With it,
  only its patterns are: a name like `logs` matches any path segment, and a
  glob like `build/*.o` or `**/*.tmp` matches the path relative to `cwd`.
- `--ext js,json` restarts only on changes to files with those extensions.
  pm2 implements it by ignoring the other files that exist at start; rtz
  checks each change, so new files are filtered too.
- A plain `rtz stop` keeps watching, so the next change starts the app again.
  `rtz stop --watch` stops watching; `rtz restart --watch` starts it.

Unlike pm2, the app's own log and pid files never trigger a restart, even
when they sit inside the watched directory. It uses inotify on Linux and
kqueue on macOS, where every watched file and directory holds a descriptor.

## Log rotation

pm2-logrotate is built into the daemon instead of running as a module app.
Turn it on and configure it with pm2's commands and the module's own keys,
which are stored in `$RTZ_HOME/module_conf.json` like `~/.pm2/module_conf.json`:

```sh
rtz install pm2-logrotate              # writes the defaults below and starts rotating
rtz set pm2-logrotate:max_size 50M
rtz set pm2-logrotate:compress true
rtz conf                               # shows every setting as a `set` line
rtz uninstall pm2-logrotate            # stops rotating, keeps the settings
```

| Key | Default | Meaning |
| --- | --- | --- |
| `max_size` | `10M` | rotate a file once it reaches this size (`K`, `M`, `G` suffixes) |
| `retain` | `30` | rotated copies to keep per file (`all` keeps them all) |
| `compress` | `false` | gzip rotated copies |
| `dateFormat` | `YYYY-MM-DD_HH-mm-ss` | date in rotated names (dayjs tokens) |
| `workerInterval` | `30` | seconds between size checks |
| `rotateInterval` | `0 0 * * *` | cron (5 fields, or 6 with seconds) to rotate every non-empty log |
| `TZ` | local | time zone of `dateFormat` |
| `rotateModule` | `true` | accepted; rtz has no other modules |

As in pm2-logrotate 3.x, `logs/web-out.log` is copied to
`logs/web-out__2026-11-25_00-00-00.log` (`.log.gz` when compressed) and then
emptied. Each app's actual out, error and combined log paths are rotated, and
the size check also covers `rtz.log`. Because the daemon itself writes every
log line, no line is lost between the copy and the truncate.

## How the daemon works

The first command starts a detached daemon (`rtz __daemon`). It is a single
thread running a `poll()` loop over its socket, the apps' stdout/stderr pipes
and a signal self-pipe. Restart decisions port pm2's `God.handleExit`:

- An exit within `min_uptime` (default 1000 ms) counts as an unstable restart.
  After `max_restarts` (default 16) of those, the app is `errored`.
- `restart_delay` and `exp_backoff_restart_delay` (×1.5 per crash, capped at
  15 s, reset after 30 s of uptime) put the app in `waiting restart`.
- `autorestart: false` and `stop_exit_codes` leave it `stopped`.
- Stopping sends `SIGINT` to the app's process group and then `SIGKILL` after
  `kill_timeout` (default 1600 ms).

Watchers are inotify (Linux) or kqueue (macOS) descriptors in the same
`poll()` loop. CPU and memory come from `/proc` on Linux and
`proc_pidinfo()` on macOS. Every second the daemon also applies
`max_memory_restart`.

Files under `$RTZ_HOME` (default `~/.rtz`), laid out like `~/.pm2`:

| Path | Contents |
| --- | --- |
| `rtz.sock` | client socket (JSON lines) |
| `rtz.pid`, `rtz.log` | daemon pid and log |
| `logs/<name>-out.log`, `logs/<name>-error.log` | app output |
| `pids/<name>-<id>.pid` | app pids |
| `dump.rtz` | `rtz save` output, read by `rtz resurrect` |
| `module_conf.json` | `rtz set` values and installed modules |

Protocol: one JSON object per line. A request is
`{"id":1,"method":"stop","params":{"target":"web"}}` and gets one reply,
`{"id":1,"result":[...]}` or `{"id":1,"error":"..."}`. Stop, restart and
delete reply once the processes have stopped. After `subscribe`, the
connection also receives `{"event":"log",...}` and `{"event":"process",...}`
lines.
