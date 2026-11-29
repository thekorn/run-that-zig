# Usage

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

Ecosystem file keys and environment handling are in
[configuration.md](configuration.md).

## Start options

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

## Colors

`rtz ls`, `rtz describe`, `rtz logs` and rtz's messages use pm2's colors
under the same rule: grey table borders, cyan headers, ids and describe keys,
green, blue or red statuses, green (stdout) or red (stderr) `id|name |`
prefixes in logs, and green `[RTZ]`, red `[RTZ][ERROR]` and yellow
`[RTZ][WARN]` prefixes. The daemon log stays plain.

## stdin, send and attach

As in pm2's fork mode, an app's stdin is a pipe the daemon keeps open, so an
app reading stdin waits for input instead of seeing end of file.
`rtz send <pm_id> <line>` writes a line to it, and `rtz attach <pm_id>
[separator]` shows the app's output and sends every line you type (ended by
the separator instead of a newline when one is given). Cluster instances
get `/dev/null`, and both commands refuse them, as pm2 does.

## Static file server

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

## Report and system info

`rtz report` prints pm2's issue report: daemon and client versions, paths,
user and uptime, system info, the process list and the last 20 lines of
`rtz.log`. `rtz slist` (or `sysinfos`, `-t`/`--tree` for a tree) prints the
host metrics pm2's SysMetrics collects (CPU, RAM, network, disk I/O and
filesystem usage) in the same shape. Rates come from two samples 500 ms
apart, where pm2's daemon reuses its previous sample; on macOS only RAM and
filesystems are reported.

## Terminal dashboard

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
