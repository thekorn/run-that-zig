# Startup scripts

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
