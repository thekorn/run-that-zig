# Configuration

## Ecosystem files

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
[Docker and podman apps](docker-and-podman.md)).

## Environment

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

## YAML

YAML is read by rtz's own parser, with the types js-yaml (pm2's parser) gives
plain values: `true`/`false`, `null`/`~`, integers and floats; anything else,
like `300M`, is a string. It covers block mappings and lists, flow `[...]` and
`{...}`, quoted strings, `|`/`>` block text, and comments. Anchors, aliases,
tags, multi-line quoted strings and multiple documents are rejected with the
line number.
