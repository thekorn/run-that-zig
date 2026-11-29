# How the daemon works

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
