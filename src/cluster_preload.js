// rtz cluster-mode preload. The daemon writes this file to
// $RTZ_HOME/rtz-cluster.js and loads it with `node -r` into every
// cluster-mode instance.
//
// pm2 shares one port between instances through Node's `cluster` module, run
// inside its Node daemon. rtz runs each instance as its own supervised
// process instead:
//
// - For the port an app declares (`port`, `--port` or PORT), the daemon
//   holds one listening socket and every instance inherits it as fd
//   $RTZ_LISTEN_FD. This preload turns listen(PORT) into listen({ fd }), so
//   all instances accept from the same queue and the port stays open while
//   instances are replaced during a reload.
// - Any other TCP listen() gets `reusePort`, so instances can still bind the
//   same port. That needs Linux and Node >= 22.12, and a reload may reset
//   connections queued on the old instance's socket unless the host sets
//   net.ipv4.tcp_migrate_req=1.
//
// In both cases the kernel decides which instance accepts a connection, not
// pm2's round-robin.
//
// On SIGINT or SIGTERM, unless the app handles the signal itself, the
// preload stops accepting, lets requests in flight finish and then dies of
// the signal, as a pm2 worker does on disconnect. Exiting at once would reset
// connections this instance already took from the shared queue; anything
// still queued goes to the other instances. kill_timeout still applies.
'use strict';

const fs = require('fs');
const net = require('net');

const fd = Number(process.env.RTZ_IPC_FD);
const sharedFd = Number(process.env.RTZ_LISTEN_FD);
const sharedPort = Number(process.env.RTZ_LISTEN_PORT);
delete process.env.RTZ_IPC_FD;
delete process.env.RTZ_LISTEN_FD;
delete process.env.RTZ_LISTEN_PORT;
// One Node handle per descriptor: only the first matching server gets it.
let sharedUsed = false;
const servers = new Set();

// One line per event on fd 3: "listening" or "ready".
function notify(msg) {
  if (fd > 0) {
    try {
      fs.writeSync(fd, msg + '\n');
    } catch (_) {}
  }
}

const anyHost = (h) => h === undefined || h === '' || h === '0.0.0.0' || h === '::';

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
  const opts = args[0];
  if (opts && typeof opts === 'object' && opts.port !== undefined && opts.path === undefined) {
    if (sharedFd > 0 && !sharedUsed && Number(opts.port) === sharedPort && anyHost(opts.host)) {
      sharedUsed = true;
      args[0] = { fd: sharedFd };
    } else {
      opts.reusePort = true;
    }
  }
  this.once('listening', () => notify('listening'));
  servers.add(this);
  this.once('close', () => servers.delete(this));
  return listen.apply(this, args);
};

for (const sig of ['SIGINT', 'SIGTERM']) {
  process.on(sig, function drain() {
    // The app's own handler decides what the signal does.
    if (process.listenerCount(sig) > 1) return;
    process.removeListener(sig, drain);
    const die = () => process.kill(process.pid, sig);
    let open = servers.size;
    if (open === 0) return die();
    for (const server of servers) {
      server.close(() => {
        if (--open === 0) die();
      });
      if (typeof server.closeIdleConnections === 'function') server.closeIdleConnections();
    }
  });
}

// pm2's wait_ready: the app calls process.send('ready') once it can serve.
if (typeof process.send !== 'function') {
  process.send = function (msg, ...rest) {
    if (msg === 'ready') notify('ready');
    const cb = rest.find((a) => typeof a === 'function');
    if (cb) process.nextTick(cb, null);
    return true;
  };
}
