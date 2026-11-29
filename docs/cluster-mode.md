# Cluster mode

`-i N` or `instances: N` starts N instances (`0` or `max` is one per CPU, `-N`
is N fewer than the CPUs). Each gets its own pm_id, `NODE_APP_INSTANCE` (or
`instance_var`) from 0, `increment_var` if set, and, unless `merge_logs` is
set, its own `<name>-out-<id>.log` files. As in pm2, a Node or Bun script with
`instances` runs in cluster mode; any other script falls back to N fork-mode
instances. `rtz scale <name> N|+N|-N` sets, adds or removes instances.
On Linux, so does a docker or podman app whose command is `node`; see
[Docker and podman apps](docker-and-podman.md) for how its instances share
the port.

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
