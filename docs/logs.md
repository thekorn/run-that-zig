# Logs

## Log output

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
