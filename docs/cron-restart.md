# Cron restart

`cron_restart` (or `-c/--cron/--cron-restart`) restarts the app each time
the pattern matches, as pm2 does with croner: five fields, or six with
seconds first, in local time, plus `@yearly`, `@annually`, `@monthly`,
`@weekly`, `@daily` and `@hourly`. An app stopped with `rtz stop` is started
again at the next match (rtz warns about this); `delete` removes the
schedule and `0` turns it off. An invalid pattern fails `start` with
`Cron pattern error`.
