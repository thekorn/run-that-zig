# Docker and podman apps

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
paths relative to `cwd`; `container_cwd` is `-w`; in fork mode `port` also publishes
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
- `watch` sees host files, so it only makes sense with `volumes`.

Cluster mode works for containers whose command is `node` (Linux only): as
for a native Node script, `instances` turns it on, and `rtz reload` replaces
the instances one at a time without dropping connections. The app needs a
`port`, which the daemon binds on the host and shares, so no instance
publishes it. A container cannot inherit that socket, so the daemon mounts a
directory at `/rtz` holding a unix socket and the preload, and runs `node -r
/rtz/rtz-cluster.js`; the preload connects to the socket, receives the
listening socket over it (`SCM_RIGHTS`) and serves the host's port on it,
whatever the container's network. The same socket carries
`shutdown_with_message` and `wait_ready` for node containers. Docker
Desktop's VM does not pass descriptors, so macOS refuses cluster mode for
containers; any command other than `node` falls back to fork mode. See
[Cluster mode](cluster-mode.md).
