# run-that-zig

`rtz` is a reimplementation of [pm2](https://pm2.keymetrics.io/) in Zig 0.17.
It keeps pm2's user-facing side (commands, options, ecosystem files, log
layout and `jlist` output) and uses its own daemon protocol and home directory.

Status: the daemon/runner works on Linux and macOS in fork mode, with watch mode.
Cluster mode, log rotation and startup scripts are not done yet.

## Build and test

```sh
zig build              # zig-out/bin/rtz
zig build test         # unit tests
zig build e2e          # end-to-end tests against a real daemon (needs bash, jq)
```

With [devenv](https://devenv.sh), `devenv shell` provides Zig 0.17.1, ZLS,
node and jq, and `devenv test` runs the unit and end-to-end tests.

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
interval under `--env production`. Run the YAML file from the repository root,
since its relative `cwd` resolves against the current directory.

```sh
rtz start examples/sample.js
rtz start examples/ecosystem.yml --env production
```

Supported commands: `start`, `stop`, `restart`, `reload`, `delete`, `list`
(`ls`, `l`, `ps`, `status`), `jlist`, `prettylist`, `describe`, `logs`,
`flush`, `reloadLogs`, `save`, `resurrect`, `reset`, `sendSignal`, `pid`,
`ping`, `kill`. Run `rtz help` for the start options.

Targets work as in pm2: an id, a name, a namespace, `all`, or a config file.
Ecosystem files can be JSON, YAML (`.yml`/`.yaml`) or `.config.js` (evaluated
with `node`), and use pm2's keys: `script`, `args`, `interpreter`, `interpreter_args`, `cwd`, `env`,
`env_<name>`, `namespace`, `autorestart`, `max_restarts`, `min_uptime`,
`restart_delay`, `exp_backoff_restart_delay`, `kill_timeout`,
`max_memory_restart`, `stop_exit_codes`, `time`, `log_date_format`,
`out_file`, `error_file`, `log_file`, `pid_file`, `merge_logs`, `disable_logs`,
`watch`, `ignore_watch`, `watch_delay`.

YAML is read by rtz's own parser, with the types js-yaml (pm2's parser) gives
plain values: `true`/`false`, `null`/`~`, integers and floats; anything else,
like `300M`, is a string. It covers block mappings and lists, flow `[...]` and
`{...}`, quoted strings, `|`/`>` block text, and comments. Anchors, aliases,
tags, multi-line quoted strings and multiple documents are rejected with the
line number.

## Watch mode

`watch: true` watches the app's `cwd` recursively; `watch` can also be a path
or a list of paths. Changes restart the app after `watch_delay` (milliseconds
in config files, seconds or `Nms` with `--watch-delay`). As in pm2:

- Without `ignore_watch`, dotfiles and `node_modules` are ignored. With it,
  only its patterns are: a name like `logs` matches any path segment, and a
  glob like `build/*.o` or `**/*.tmp` matches the path relative to `cwd`.
- A plain `rtz stop` keeps watching, so the next change starts the app again.
  `rtz stop --watch` stops watching; `rtz restart --watch` starts it.

Unlike pm2, the app's own log and pid files never trigger a restart, even
when they sit inside the watched directory. It uses inotify on Linux and
kqueue on macOS, where every watched file and directory holds a descriptor.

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

Protocol: one JSON object per line. A request is
`{"id":1,"method":"stop","params":{"target":"web"}}` and gets one reply,
`{"id":1,"result":[...]}` or `{"id":1,"error":"..."}`. Stop, restart and
delete reply once the processes have stopped. After `subscribe`, the
connection also receives `{"event":"log",...}` and `{"event":"process",...}`
lines.
