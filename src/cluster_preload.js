// rtz cluster-mode preload. The daemon writes this file to
// $RTZ_HOME/rtz-cluster.js and loads it with `node -r` into every
// cluster-mode instance.
//
// TODO(cluster): this approach needs to be reconsidered. pm2 shares one port
// between instances through Node's `cluster` module, run inside its Node
// daemon. rtz instead runs each instance as its own supervised process, and
// this preload makes every TCP listen() use SO_REUSEPORT so the instances can
// bind the same port. Known limits:
//   - Linux only, and Node >= 22.12 (older versions ignore `reusePort` and the
//     second instance fails with EADDRINUSE).
//   - The kernel spreads connections by hash, not round-robin like pm2.
//   - When an old instance closes its socket during a reload, connections the
//     kernel had already queued on that socket are reset, unless the host sets
//     net.ipv4.tcp_migrate_req=1 (Linux 5.14+), which moves them to the other
//     instances. pm2's cluster module has no such gap.
// Alternatives: one Node primary per app using `cluster`, or rtz holding the
// listening socket itself and passing it to the instances.
'use strict';

const fs = require('fs');
const net = require('net');

const fd = Number(process.env.RTZ_IPC_FD);
delete process.env.RTZ_IPC_FD;

// One line per event on fd 3: "listening" or "ready".
function notify(msg) {
  if (fd > 0) {
    try {
      fs.writeSync(fd, msg + '\n');
    } catch (_) {}
  }
}

const listen = net.Server.prototype.listen;
net.Server.prototype.listen = function (...args) {
  const first = args[0];
  if (typeof first === 'number' || (typeof first === 'string' && /^\d+$/.test(first))) {
    // listen(port[, host][, backlog][, cb]) -> listen(options[, cb])
    const opts = { port: Number(first) };
    let i = 1;
    if (typeof args[i] === 'string') opts.host = args[i++];
    if (typeof args[i] === 'number') opts.backlog = args[i++];
    args = [opts, ...args.slice(i)];
  } else if (first && typeof first === 'object' && first.port !== undefined && first.path === undefined) {
    args[0] = { ...first };
  }
  if (args[0] && typeof args[0] === 'object' && args[0].port !== undefined && args[0].path === undefined) {
    args[0].reusePort = true;
  }
  this.once('listening', () => notify('listening'));
  return listen.apply(this, args);
};

// pm2's wait_ready: the app calls process.send('ready') once it can serve.
if (typeof process.send !== 'function') {
  process.send = function (msg, ...rest) {
    if (msg === 'ready') notify('ready');
    const cb = rest.find((a) => typeof a === 'function');
    if (cb) process.nextTick(cb, null);
    return true;
  };
}
