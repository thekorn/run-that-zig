//! The rtz daemon (pm2's "God"): a single-threaded poll() loop that owns the
//! process table, spawns and supervises apps in fork mode, writes their logs,
//! and answers JSON-lines requests on RTZ_HOME/rtz.sock.
//!
//! Protocol: each request is one line `{"id":N,"method":"...","params":{...}}`
//! and gets one reply line `{"id":N,"result":...}` or `{"id":N,"error":"..."}`.
//! A connection that calls `subscribe` then also receives event lines
//! `{"event":"log",...}` and `{"event":"process",...}`.
const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const sys = @import("sys.zig");
const app = @import("app.zig");
const paths = @import("paths.zig");
const timefmt = @import("timefmt.zig");
const watch = @import("watch.zig");
const logrotate = @import("logrotate.zig");

/// Loaded with `node -r` into cluster-mode instances to share their port.
const cluster_preload = @embedFile("cluster_preload.js");

const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;
const AppConfig = app.AppConfig;
const Status = app.Status;

pub const version = "0.1.0";

/// pm2 resets the exponential backoff once an app has stayed up this long.
const exp_backoff_reset_ms = 30_000;
/// Signal 0: kill() only checks that the target exists.
const sig_probe: c.SIG = @fromBackingInt(0);
const sample_interval_ms = 1000;
/// A subscriber that falls this far behind is disconnected.
const max_conn_backlog = 4 * 1024 * 1024;

const Proc = struct {
    arena: std.heap.ArenaAllocator,
    cfg: AppConfig,
    pm_id: u32,
    status: Status = .stopped,
    pid: c.pid_t = 0,
    /// Wall-clock milliseconds, as in pm2's pm2_env.
    pm_uptime: i64 = 0,
    created_at: i64 = 0,
    restart_time: u32 = 0,
    unstable_restarts: u32 = 0,
    prev_restart_delay: u64 = 0,
    exit_code: ?i32 = null,
    /// Monotonic deadlines.
    restart_at: ?i64 = null,
    kill_deadline: ?i64 = null,
    /// After the main process of a stopping app exited while others in its
    /// process group live on: that group, which a stop waits for as pm2's
    /// processIsDead waits for the process tree, and how the main one exited.
    group_pid: c.pid_t = 0,
    group_exit: struct { code: ?u8 = null, signal: ?u32 = null } = .{},
    group_check_at: ?i64 = null,
    group_killed: bool = false,
    group_give_up: bool = false,
    after_stop: enum { none, restart, delete } = .none,
    out_path: [:0]const u8 = "",
    err_path: [:0]const u8 = "",
    log_path: ?[:0]const u8 = null,
    pid_path: [:0]const u8 = "",
    out_fd: c.fd_t = -1,
    err_fd: c.fd_t = -1,
    log_fd: c.fd_t = -1,
    /// Write end of a fork-mode app's stdin pipe, for `send` and `attach`.
    stdin_fd: c.fd_t = -1,
    cpu: f64 = 0,
    memory: u64 = 0,
    last_cpu_ns: u64 = 0,
    last_sample: i64 = 0,
    watcher: ?*watch.Watcher = null,
    /// Monotonic time of a restart triggered by a file change. While set,
    /// further changes are ignored, as in pm2.
    watch_restart_at: ?i64 = null,
    /// Instance number among apps with the same name (NODE_APP_INSTANCE).
    instance: u32 = 0,
    /// During a rolling reload: the previous process, serving until the new
    /// one listens.
    old_pid: c.pid_t = 0,
    reload: enum { none, waiting, stopping_old } = .none,
    /// Monotonic deadline of the current reload phase.
    reload_deadline: ?i64 = null,
    /// cron_restart, parsed, and its next match in wall-clock seconds.
    cron: ?logrotate.Cron = null,
    next_cron: ?i64 = null,
    /// Container apps: the engine writes the container's ID to cid_path once
    /// it created the container; the app is launching until then.
    cid_path: [:0]const u8 = "",
    container_id: [64]u8 = undefined,
    container_id_len: usize = 0,
    /// The container's cgroup v2 directory, for CPU and memory; empty until
    /// found. Looked for a few times, as the container may not run yet.
    cgroup_buf: [512]u8 = undefined,
    cgroup_len: usize = 0,
    cgroup_tries: u8 = 0,
    /// The stop escalated to `<engine> kill`: SIGKILL to the client would
    /// leave the container running.
    container_killed: bool = false,
    /// During a rolling reload of a container app: the old process's container.
    old_container_id: [64]u8 = undefined,
    old_container_id_len: usize = 0,
    /// Container apps with rtz's preload (node in cluster mode or with
    /// shutdown_with_message): a directory with a unix socket and the preload,
    /// mounted at /rtz. The preload connects to the socket, which becomes the
    /// app's channel; in cluster mode the daemon sends the shared listening
    /// socket over it, as an inherited descriptor cannot reach a container.
    ipc_dir: [:0]const u8 = "",
    ipc_listen_fd: c.fd_t = -1,

    /// A reload's new process failed: the old one's container is current again.
    fn restoreOldContainer(p: *Proc) void {
        @memcpy(p.container_id[0..p.old_container_id_len], p.old_container_id[0..p.old_container_id_len]);
        p.container_id_len = p.old_container_id_len;
        p.cgroup_len = 0;
        p.cgroup_tries = 0;
    }
};

const Stream = struct {
    fd: c.fd_t,
    pm_id: u32,
    /// The process writing to it; messages from a replaced process are ignored.
    pid: c.pid_t = 0,
    /// `msg` is fd 3 of a cluster instance (or of a Node/Bun app with
    /// shutdown_with_message), a socket where the preload reports
    /// "listening" and "ready" and the daemon sends "shutdown".
    kind: enum { out, err, msg },
    at_line_start: bool = true,
    dead: bool = false,
};

const Listener = struct { port: u16, fd: c.fd_t };

/// Total CPU time and resident memory of an app.
const Sample = struct { cpu_ns: u64, rss_bytes: u64 };

const Conn = struct {
    id: u64,
    fd: c.fd_t,
    in: std.ArrayList(u8) = .empty,
    out: std.ArrayList(u8) = .empty,
    subscribed: bool = false,
    dead: bool = false,
};

/// A request whose reply waits until its processes finish stopping.
const Pending = struct {
    conn_id: u64,
    req_id: i64,
    ids: []u32,
};

const Outcome = enum { replied, deferred };
const Failure = error{Reported};

var sig_write_fd: c.fd_t = -1;
/// The open-file limit the daemon started with; apps get it back, since only
/// the daemon needs the raised one (a descriptor per watched path on macOS).
var app_file_limit: ?c.rlimit = null;

fn onSignal(sig: c.SIG) callconv(.c) void {
    const saved = c._errno().*;
    const b: u8 = @intCast(@backingInt(sig));
    _ = c.write(sig_write_fd, @ptrCast(&b), 1);
    c._errno().* = saved;
}

pub fn dlog(comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    var tb: [32]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.print("{s}: RTZ log: " ++ fmt ++ "\n", .{timefmt.stamp(&tb, sys.realtimeMs())} ++ args) catch {};
    sys.writeAll(2, w.buffered());
}

pub const Daemon = struct {
    gpa: Allocator,
    home: paths.Home,
    procs: std.ArrayList(*Proc) = .empty,
    conns: std.ArrayList(*Conn) = .empty,
    streams: std.ArrayList(Stream) = .empty,
    pendings: std.ArrayList(Pending) = .empty,
    /// pm_ids waiting for their turn in a rolling reload.
    reload_queue: std.ArrayList(u32) = .empty,
    /// Listening sockets the daemon holds for cluster apps' declared ports.
    /// Instances inherit them, so a port stays open across reloads.
    listeners: std.ArrayList(Listener) = .empty,
    next_id: u32 = 0,
    /// Wall-clock start, for `rtz report`.
    started_at: i64 = 0,
    next_conn_id: u64 = 1,
    listen_fd: c.fd_t = -1,
    sig_read_fd: c.fd_t = -1,
    killing: bool = false,
    next_sample: i64 = 0,
    clk_tck: u64 = 100,
    page_size: u64 = 4096,
    err_buf: [1024]u8 = undefined,
    err_len: usize = 0,
    rotator: logrotate.Rotator,

    fn fail(d: *Daemon, comptime fmt: []const u8, args: anytype) Failure {
        const msg = std.mem.print(&d.err_buf, fmt, args) catch d.err_buf[0..];
        d.err_len = msg.len;
        return error.Reported;
    }

    // ---------------------------------------------------------------- setup

    fn setup(d: *Daemon) !void {
        try sys.mkdirP(d.gpa, d.home.root);
        try sys.mkdirP(d.gpa, d.home.logs);
        try sys.mkdirP(d.gpa, d.home.pids);

        if (try sys.connectUnix(d.home.sock)) |fd| {
            sys.close(fd);
            dlog("another daemon already listens on {s}", .{d.home.sock});
            return error.AlreadyRunning;
        }
        // Written before listening: systemd reads PIDFile= as soon as the
        // client that started the daemon exits.
        var pidbuf: [32]u8 = undefined;
        try sys.writeFileAtomic(d.gpa, d.home.pid_file, try std.mem.print(&pidbuf, "{d}", .{c.getpid()}));
        _ = c.unlink(d.home.sock.ptr);
        d.listen_fd = try sys.listenUnix(d.home.sock);
        app_file_limit = sys.raiseFileLimit();
        try sys.writeFileAtomic(d.gpa, d.home.preload, cluster_preload);

        var fds: [2]c.fd_t = undefined;
        try sys.pipe(&fds, true);
        d.sig_read_fd = fds[0];
        sig_write_fd = fds[1];
        var act: c.Sigaction = .{
            .handler = .{ .handler = onSignal },
            .mask = std.posix.sigemptyset(),
            .flags = c.SA.RESTART | c.SA.NOCLDSTOP,
        };
        for ([_]c.SIG{ .CHLD, .TERM, .INT, .HUP, .USR2 }) |s| _ = c.sigaction(s, &act, null);
        act.handler = .{ .handler = c.SIG.IGN };
        _ = c.sigaction(.PIPE, &act, null);

        if (builtin.os.tag == .linux) {
            // glibc's _SC_CLK_TCK and _SC_PAGESIZE; std.c has no names for them.
            const tck = c.sysconf(2);
            if (tck > 0) d.clk_tck = @intCast(tck);
            const pg = c.sysconf(30);
            if (pg > 0) d.page_size = @intCast(pg);
        }
        timefmt.initTimezone();
        d.loadModuleConf();
        d.removeLeftoverContainers();
    }

    /// Containers of this RTZ_HOME that outlived the daemon that started them,
    /// for example after a crash: removed, so resurrect starts them afresh
    /// and none keeps running unsupervised.
    fn removeLeftoverContainers(d: *Daemon) void {
        var scratch: std.heap.ArenaAllocator = .init(d.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const label = a.print("label=rtz.home={s}", .{d.home.root}) catch return;
        const path_env = if (c.getenv("PATH")) |v| std.mem.span(v) else null;
        for ([_][]const u8{ "docker", "podman" }) |name| {
            const engine = (sys.which(a, name, path_env) catch null) orelse continue;
            const out = sys.captureOutput(a, &.{ engine, "ps", "-aq", "--filter", label }) catch continue;
            var ids: std.ArrayList([]const u8) = .empty;
            ids.appendSlice(a, &.{ engine, "rm", "-f" }) catch return;
            var it = std.mem.tokenizeAny(u8, out, " \n");
            while (it.next()) |id| ids.append(a, id) catch return;
            if (ids.items.len == 3) continue;
            dlog("Removing {d} {s} containers left by a previous daemon", .{ ids.items.len - 3, name });
            _ = sys.runArgv(a, ids.items) catch {};
        }
    }

    fn teardown(d: *Daemon) void {
        for (d.procs.items) |p| d.closeIpc(p);
        _ = c.unlink(d.home.sock.ptr);
        _ = c.unlink(d.home.pid_file.ptr);
        dlog("daemon exited", .{});
    }

    // ------------------------------------------------------------ main loop

    pub fn loop(d: *Daemon) !void {
        var pfds: std.ArrayList(c.pollfd) = .empty;
        defer pfds.deinit(d.gpa);
        var watch_ids: std.ArrayList(u32) = .empty;
        defer watch_ids.deinit(d.gpa);
        var ipc_ids: std.ArrayList(u32) = .empty;
        defer ipc_ids.deinit(d.gpa);
        while (true) {
            pfds.clearRetainingCapacity();
            try pfds.append(d.gpa, .{ .fd = d.listen_fd, .events = c.POLL.IN, .revents = 0 });
            try pfds.append(d.gpa, .{ .fd = d.sig_read_fd, .events = c.POLL.IN, .revents = 0 });
            const conn_base = pfds.items.len;
            for (d.conns.items) |conn| {
                var ev: i16 = c.POLL.IN;
                if (conn.out.items.len > 0) ev |= c.POLL.OUT;
                try pfds.append(d.gpa, .{ .fd = conn.fd, .events = ev, .revents = 0 });
            }
            const stream_base = pfds.items.len;
            for (d.streams.items) |s| try pfds.append(d.gpa, .{ .fd = s.fd, .events = c.POLL.IN, .revents = 0 });
            const watch_base = pfds.items.len;
            watch_ids.clearRetainingCapacity();
            for (d.procs.items) |p| if (p.watcher) |w| {
                try pfds.append(d.gpa, .{ .fd = w.fd, .events = c.POLL.IN, .revents = 0 });
                try watch_ids.append(d.gpa, p.pm_id);
            };
            const ipc_base = pfds.items.len;
            ipc_ids.clearRetainingCapacity();
            for (d.procs.items) |p| if (p.ipc_listen_fd >= 0) {
                try pfds.append(d.gpa, .{ .fd = p.ipc_listen_fd, .events = c.POLL.IN, .revents = 0 });
                try ipc_ids.append(d.gpa, p.pm_id);
            };

            const n = c.poll(pfds.items.ptr, @intCast(pfds.items.len), d.pollTimeout());
            if (n < 0 and sys.errno() != .INTR) return error.SysCall;

            if (pfds.items[1].revents != 0) d.handleSignals();

            // Streams and conns keep their positions during this pass; dead
            // ones are swept afterwards.
            for (d.streams.items[0 .. watch_base - stream_base], 0..) |*s, i| {
                if (pfds.items[stream_base + i].revents != 0) d.readStream(s);
            }
            const conn_count = stream_base - conn_base;
            var i: usize = 0;
            while (i < conn_count) : (i += 1) {
                const conn = d.conns.items[i];
                const rev = pfds.items[conn_base + i].revents;
                if (rev & (c.POLL.IN | c.POLL.HUP | c.POLL.ERR) != 0) d.readConn(conn);
                if (rev & c.POLL.OUT != 0) d.flushConn(conn);
            }
            if (pfds.items[0].revents != 0) d.acceptConns();
            // Look watchers up again: handling signals may have deleted apps.
            for (watch_ids.items, 0..) |id, k| {
                if (pfds.items[watch_base + k].revents == 0) continue;
                const p = d.byId(id) orelse continue;
                if (p.watcher != null and p.watcher.?.fd == pfds.items[watch_base + k].fd) d.onWatchEvent(p);
            }
            for (ipc_ids.items, 0..) |id, k| {
                if (pfds.items[ipc_base + k].revents == 0) continue;
                const p = d.byId(id) orelse continue;
                if (p.ipc_listen_fd == pfds.items[ipc_base + k].fd) d.acceptIpc(p);
            }

            d.runTimers();
            d.checkPendings();
            d.sweep();

            if (d.killing and !d.anyStopping()) {
                for (d.conns.items) |conn| d.flushConn(conn);
                return;
            }
        }
    }

    fn pollTimeout(d: *Daemon) c_int {
        const now = sys.monotonicMs();
        var next = d.next_sample;
        for (d.procs.items) |p| {
            if (p.restart_at) |t| next = @min(next, t);
            if (p.kill_deadline) |t| next = @min(next, t);
            if (p.group_check_at) |t| next = @min(next, t);
            if (p.watch_restart_at) |t| next = @min(next, t);
            if (p.reload_deadline) |t| next = @min(next, t);
            if (p.next_cron) |t| next = @min(next, now + t * 1000 - sys.realtimeMs());
        }
        return @intCast(std.math.clamp(next - now, 0, 1000));
    }

    fn anyStopping(d: *Daemon) bool {
        for (d.procs.items) |p| if (p.status == .stopping or p.old_pid > 0) return true;
        return false;
    }

    fn sweep(d: *Daemon) void {
        var i: usize = 0;
        while (i < d.streams.items.len) {
            if (d.streams.items[i].dead) _ = d.streams.orderedRemove(i) else i += 1;
        }
        i = 0;
        while (i < d.conns.items.len) {
            const conn = d.conns.items[i];
            if (conn.dead) {
                sys.close(conn.fd);
                conn.in.deinit(d.gpa);
                conn.out.deinit(d.gpa);
                d.gpa.destroy(conn);
                _ = d.conns.orderedRemove(i);
            } else i += 1;
        }
    }

    // -------------------------------------------------------------- signals

    fn handleSignals(d: *Daemon) void {
        var buf: [64]u8 = undefined;
        while (true) {
            const n = c.read(d.sig_read_fd, &buf, buf.len);
            if (n <= 0) break;
            for (buf[0..@intCast(n)]) |b| switch (@as(c.SIG, @fromBackingInt(@intCast(b)))) {
                .CHLD => d.reap(),
                .TERM, .INT => {
                    if (!d.killing) dlog("received {s}, stopping all apps", .{sys.signalName(b)});
                    d.beginKill();
                },
                .USR2 => d.reloadLogs(),
                else => {},
            };
        }
    }

    fn reap(d: *Daemon) void {
        while (true) {
            var st: c_int = 0;
            const pid = c.waitpid(-1, &st, c.W.NOHANG);
            if (pid <= 0) return;
            const s: u32 = @bitCast(st);
            if (d.byOldPid(pid)) |p| {
                d.oldExited(p);
                continue;
            }
            const p = d.byPid(pid) orelse continue;
            if (p.status == .stopping and p.cfg.treekill and c.kill(-pid, sig_probe) == 0) {
                dlog("pid={d} msg=failed to kill - retrying in {d}ms", .{ pid, p.cfg.kill_retry_time });
                p.group_pid = pid;
                p.group_exit = if (c.W.IFEXITED(s)) .{ .code = c.W.EXITSTATUS(s) } else .{ .signal = @backingInt(c.W.TERMSIG(s)) };
                p.pid = 0;
                p.group_check_at = sys.monotonicMs() + @as(i64, @intCast(p.cfg.kill_retry_time));
                continue;
            }
            if (c.W.IFEXITED(s)) {
                d.handleExit(p, c.W.EXITSTATUS(s), null);
            } else if (c.W.IFSIGNALED(s)) {
                d.handleExit(p, null, @backingInt(c.W.TERMSIG(s)));
            }
        }
    }

    // ---------------------------------------------------------- supervision

    /// Port of pm2's God.handleExit: decides between stopped, errored and an
    /// automatic restart after the configured delay.
    fn handleExit(d: *Daemon, p: *Proc, code: ?u8, signal: ?u32) void {
        dlog("App [{s}:{d}] exited with code [{d}] via signal [{s}]", .{
            p.cfg.name, p.pm_id, code orelse 0, if (signal) |s| sys.signalName(s) else "SIGINT",
        });
        if (p.reload == .waiting and p.old_pid > 0) {
            // As pm2 unparks the old worker: the old process keeps serving.
            dlog("-reload- New process of App [{s}:{d}] exited before it was ready, keeping the old one", .{ p.cfg.name, p.pm_id });
            p.exit_code = code orelse 0;
            p.pid = p.old_pid;
            p.old_pid = 0;
            p.restoreOldContainer();
            p.status = .online;
            p.reload = .none;
            p.reload_deadline = null;
            var pidbuf: [32]u8 = undefined;
            sys.writeFileAtomic(d.gpa, p.pid_path, std.mem.print(&pidbuf, "{d}", .{p.pid}) catch unreachable) catch {};
            d.pumpReload();
            return;
        }
        p.pid = 0;
        p.kill_deadline = null;
        sys.close(p.stdin_fd);
        p.stdin_fd = -1;
        _ = c.unlink(p.pid_path.ptr);

        const exit_code: i32 = code orelse 0;
        const was_stopping = p.status == .stopping or p.status == .stopped or p.status == .errored;
        if (app.isContainer(p.cfg)) {
            // 125 before the engine wrote the container's ID: it could not
            // create the container (no such image, a bad option), which no
            // restart fixes, as a failed execve of a native app.
            if (!was_stopping and !d.killing and code == 125 and !sys.exists(p.cid_path)) {
                p.status = .errored;
                p.exit_code = exit_code;
                dlog("App [{s}:{d}] failed to start: {s} could not create the container (exit 125)", .{ p.cfg.name, p.pm_id, p.cfg.runtime });
                if (p.err_fd >= 0) sys.writeAll(p.err_fd, "rtz: failed to start: the container engine could not create the container (exit 125)\n");
                d.publishProcess(p, "errored");
                return;
            }
            _ = c.unlink(p.cid_path.ptr);
            p.container_id_len = 0;
            p.cgroup_len = 0;
            p.container_killed = false;
        }
        var stopping = was_stopping or !p.cfg.autorestart;
        for (p.cfg.stop_exit_codes) |sc| {
            if (sc == exit_code) stopping = true;
        }

        const now = sys.realtimeMs();
        const min_uptime: i64 = @intCast(p.cfg.min_uptime);
        const max_restarts: i64 = p.cfg.max_restarts;
        if (now - p.created_at < min_uptime * max_restarts and now - p.pm_uptime < min_uptime) {
            p.unstable_restarts += 1;
        }

        var overlimit = false;
        // Unlike pm2, an exit we asked for never counts as errored.
        if (!was_stopping and p.unstable_restarts >= p.cfg.max_restarts) {
            p.status = .errored;
            dlog("Script {s} had too many unstable restarts ({d}). Stopped. \"errored\"", .{ p.cfg.pm_exec_path, p.unstable_restarts });
            d.publishProcess(p, "restart overlimit");
            p.unstable_restarts = 0;
            p.created_at = 0;
            overlimit = true;
        } else if (p.status != .errored) {
            p.status = .stopped;
        }
        p.exit_code = exit_code;
        d.publishProcess(p, "exit");

        if (d.killing) return;

        if (was_stopping) {
            switch (p.after_stop) {
                .none => {},
                .restart => {
                    p.after_stop = .none;
                    p.restart_time += 1;
                    d.manualStart(p) catch {};
                },
                .delete => d.removeProc(p),
            }
            return;
        }
        if (stopping or overlimit) return;

        var delay: u64 = p.cfg.restart_delay;
        if (p.cfg.exp_backoff_restart_delay > 0) {
            p.prev_restart_delay = if (p.prev_restart_delay == 0)
                p.cfg.exp_backoff_restart_delay
            else
                @min(15000, p.prev_restart_delay * 3 / 2);
            delay = p.prev_restart_delay;
            dlog("App [{s}:{d}] will restart in {d}ms", .{ p.cfg.name, p.pm_id, delay });
        }
        if (delay > 0) p.status = .@"waiting restart";
        p.restart_at = sys.monotonicMs() + @as(i64, @intCast(delay));
    }

    fn runTimers(d: *Daemon) void {
        const now = sys.monotonicMs();
        // Iterate over a snapshot of pm_ids: launching or deleting can
        // change the table.
        var i: usize = 0;
        while (i < d.procs.items.len) : (i += 1) {
            const p = d.procs.items[i];
            if (p.restart_at) |t| if (now >= t) {
                p.restart_at = null;
                p.restart_time += 1;
                d.launch(p) catch {};
            };
            if (p.reload_deadline) |t| if (now >= t) {
                p.reload_deadline = null;
                switch (p.reload) {
                    .waiting => {
                        dlog("-reload- App [{s}:{d}] not ready after listen_timeout {d}ms, replacing the old process anyway", .{ p.cfg.name, p.pm_id, p.cfg.listen_timeout });
                        d.retireOld(p);
                    },
                    .stopping_old => if (p.old_pid > 0) {
                        dlog("Process with pid {d} still alive after {d}ms, sending it SIGKILL now...", .{ p.old_pid, p.cfg.kill_timeout });
                        d.killOld(p);
                    },
                    .none => {},
                }
            };
            if (p.watch_restart_at) |t| if (now >= t) {
                p.watch_restart_at = null;
                d.restartNow(p);
            };
            if (p.next_cron) |t| {
                const wall_s = @divFloor(sys.realtimeMs(), 1000);
                if (wall_s >= t) {
                    p.next_cron = p.cron.?.next(wall_s);
                    dlog("App [{s}:{d}] cron restart ({s})", .{ p.cfg.name, p.pm_id, p.cfg.cron_restart.? });
                    d.restartNow(p);
                }
            }
            if (p.kill_deadline) |t| if (now >= t) {
                p.kill_deadline = null;
                if (p.group_pid > 0) {
                    if (p.group_killed) {
                        dlog("Process with pid {d} could not be killed", .{p.group_pid});
                        p.group_give_up = true;
                        p.group_check_at = now;
                    } else {
                        dlog("Process group {d} still alive after {d}ms, sending it SIGKILL now...", .{ p.group_pid, p.cfg.kill_timeout });
                        _ = c.kill(-p.group_pid, .KILL);
                        p.group_killed = true;
                        p.kill_deadline = now + @as(i64, @intCast(p.cfg.kill_timeout));
                    }
                } else if (p.pid > 0 and app.isContainer(p.cfg) and !p.container_killed and p.container_id_len > 0) {
                    // SIGKILL to the client would leave the container running;
                    // the client exits once the container is gone.
                    dlog("Container of App [{s}:{d}] still alive after {d}ms, running {s} kill now...", .{ p.cfg.name, p.pm_id, p.cfg.kill_timeout, p.cfg.runtime });
                    d.killContainer(p, p.container_id[0..p.container_id_len]);
                    p.container_killed = true;
                    p.kill_deadline = now + @as(i64, @intCast(p.cfg.kill_timeout));
                } else if (p.pid > 0) {
                    dlog("Process with pid {d} still alive after {d}ms, sending it SIGKILL now...", .{ p.pid, p.cfg.kill_timeout });
                    signalApp(p, p.pid, .KILL);
                }
            };
            // Last: finishing a stop can delete the app.
            if (p.group_check_at) |t| if (now >= t) {
                if (p.group_give_up or c.kill(-p.group_pid, sig_probe) != 0) {
                    if (!p.group_give_up) dlog("pid={d} msg=process tree killed", .{p.group_pid});
                    const ex = p.group_exit;
                    p.group_pid = 0;
                    p.group_check_at = null;
                    p.group_killed = false;
                    p.group_give_up = false;
                    const before = d.procs.items.len;
                    d.handleExit(p, ex.code, ex.signal);
                    if (d.procs.items.len < before) i -%= 1;
                } else {
                    dlog("pid={d} msg=failed to kill - retrying in {d}ms", .{ p.group_pid, p.cfg.kill_retry_time });
                    p.group_check_at = now + @as(i64, @intCast(p.cfg.kill_retry_time));
                }
            };
        }
        if (now >= d.next_sample) {
            d.next_sample = now + sample_interval_ms;
            d.sampleAndWork();
        }
        d.rotateLogs();
    }

    /// Samples CPU and memory and runs pm2's worker checks:
    /// max_memory_restart and the exponential backoff reset.
    fn sampleAndWork(d: *Daemon) void {
        const wall = sys.realtimeMs();
        for (d.procs.items) |p| {
            if (p.pid > 0 and p.status == .launching and app.isContainer(p.cfg)) d.checkContainerCreated(p);
            if (p.pid <= 0 or p.status != .online) {
                p.cpu = 0;
                p.memory = 0;
                continue;
            }
            // A container's client is not the app: measure its cgroup.
            const got = if (app.isContainer(p.cfg)) d.readCgroupSample(p) else d.readProcSample(p.pid);
            if (got) |sample| {
                if (p.last_sample > 0 and wall > p.last_sample and sample.cpu_ns >= p.last_cpu_ns) {
                    const ms = @as(f64, @floatFromInt(sample.cpu_ns - p.last_cpu_ns)) / 1e6;
                    p.cpu = ms / @as(f64, @floatFromInt(wall - p.last_sample)) * 100.0;
                }
                p.last_cpu_ns = sample.cpu_ns;
                p.last_sample = wall;
                p.memory = sample.rss_bytes;
            }
            if (p.cfg.max_memory_restart > 0 and p.memory > p.cfg.max_memory_restart and p.after_stop == .none) {
                dlog("Process {d} restarted because it exceeds --max-memory-restart value (current_memory={d} max_memory_limit={d} [octets])", .{ p.pm_id, p.memory, p.cfg.max_memory_restart });
                p.after_stop = .restart;
                d.stopProc(p);
            }
            if (p.prev_restart_delay > 0 and wall - p.pm_uptime > exp_backoff_reset_ms) {
                p.prev_restart_delay = 0;
                dlog("Reset the restart delay, as app {s} has been up for more than {d}ms", .{ p.cfg.name, exp_backoff_reset_ms });
            }
        }
    }

    /// Total CPU time and resident memory of a process: from /proc on Linux,
    /// from proc_pidinfo() on macOS.
    fn readProcSample(d: *Daemon, pid: c.pid_t) ?Sample {
        if (builtin.os.tag.isDarwin()) {
            var info: ProcTaskInfo = undefined;
            if (proc_pidinfo(pid, proc_pidtaskinfo, 0, &info, @sizeOf(ProcTaskInfo)) != @sizeOf(ProcTaskInfo)) return null;
            // CPU times are in mach absolute time units.
            var tb: c.mach_timebase_info_data = undefined;
            if (c.mach_timebase_info(&tb) != 0 or tb.denom == 0) return null;
            const ticks: u128 = info.total_user + info.total_system;
            return .{ .cpu_ns = @intCast(ticks * tb.numer / tb.denom), .rss_bytes = info.resident_size };
        }
        var pb: [64]u8 = undefined;
        const stat_path = std.mem.print(&pb, "/proc/{d}/stat", .{pid}) catch return null;
        const stat = sys.readFileAlloc(d.gpa, stat_path, 4096) catch return null;
        defer d.gpa.free(stat);
        // Fields after "(comm)": state is field 3, utime 14, stime 15, rss 24.
        const close_paren = std.mem.findScalarLast(u8, stat, ')') orelse return null;
        var it = std.mem.tokenizeScalar(u8, stat[close_paren + 1 ..], ' ');
        var field: usize = 3;
        var utime: u64 = 0;
        var stime: u64 = 0;
        var rss: u64 = 0;
        while (it.next()) |tok| : (field += 1) {
            switch (field) {
                14 => utime = std.fmt.parseInt(u64, tok, 10) catch 0,
                15 => stime = std.fmt.parseInt(u64, tok, 10) catch 0,
                24 => {
                    rss = std.fmt.parseInt(u64, tok, 10) catch 0;
                    break;
                },
                else => {},
            }
        }
        return .{ .cpu_ns = (utime + stime) * std.time.ns_per_s / d.clk_tck, .rss_bytes = rss * d.page_size };
    }

    // ------------------------------------------------------ process control

    fn byPid(d: *Daemon, pid: c.pid_t) ?*Proc {
        for (d.procs.items) |p| if (p.pid == pid) return p;
        return null;
    }

    fn byId(d: *Daemon, id: u32) ?*Proc {
        for (d.procs.items) |p| if (p.pm_id == id) return p;
        return null;
    }

    /// Creates a process entry from a config JSON value. The config is copied
    /// into the entry's own arena.
    fn addProc(d: *Daemon, scratch: Allocator, cfg_value: std.json.Value) !*Proc {
        const p = try d.gpa.create(Proc);
        p.* = .{ .arena = .init(d.gpa), .cfg = undefined, .pm_id = d.next_id };
        errdefer {
            p.arena.deinit();
            d.gpa.destroy(p);
        }
        try d.setConfig(p, scratch, cfg_value);
        p.instance = d.freeInstance(p.cfg.name);
        d.next_id += 1;
        try d.procs.append(d.gpa, p);
        return p;
    }

    fn setConfig(d: *Daemon, p: *Proc, scratch: Allocator, cfg_value: std.json.Value) !void {
        const text = try Stringify.valueAlloc(scratch, cfg_value, .{});
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const cfg = std.json.parseFromSliceLeaky(AppConfig, a, text, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch |e| return d.fail("invalid app config: {s}", .{@errorName(e)});
        if (cfg.name.len == 0) return d.fail("invalid app config: empty name", .{});

        const safe = try paths.fileSafeName(a, cfg.name);
        var out_path: [:0]const u8 = if (cfg.pm_out_log_path) |s| try sys.dupeZ(a, s) else try a.printSentinel("{s}/{s}-out.log", .{ d.home.logs, safe }, 0);
        var err_path: [:0]const u8 = if (cfg.pm_err_log_path) |s| try sys.dupeZ(a, s) else try a.printSentinel("{s}/{s}-error.log", .{ d.home.logs, safe }, 0);
        var log_path: ?[:0]const u8 = if (cfg.pm_log_path) |s| try sys.dupeZ(a, s) else null;
        // As pm2's executeApp: unmerged logs and every pid file get -<pm_id>.
        if (!cfg.merge_logs) {
            out_path = try idSuffix(a, out_path, ".log", p.pm_id);
            err_path = try idSuffix(a, err_path, ".log", p.pm_id);
            if (log_path) |lp| log_path = try idSuffix(a, lp, ".log", p.pm_id);
        }
        const pid_path = if (cfg.pm_pid_path) |s| try idSuffix(a, s, ".pid", p.pm_id) else try a.printSentinel("{s}/{s}-{d}.pid", .{ d.home.pids, safe, p.pm_id }, 0);
        const cid_path = try a.printSentinel("{s}/{s}-{d}.cid", .{ d.home.pids, safe, p.pm_id }, 0);
        // Short: socket paths are limited to about 100 bytes.
        const ipc_dir = try a.printSentinel("{s}/ipc/{d}", .{ d.home.root, p.pm_id }, 0);

        // The watcher borrows paths from the old config; restart re-creates it.
        d.disableWatch(p);
        d.closeLogs(p);
        p.arena.deinit();
        p.arena = arena;
        p.cfg = cfg;
        defer d.releaseListeners();
        p.out_path = out_path;
        p.err_path = err_path;
        p.log_path = log_path;
        p.pid_path = pid_path;
        p.cid_path = cid_path;
        p.ipc_dir = ipc_dir;
        // As pm2's registerCron, a new config re-registers the job.
        p.cron = if (cfg.cron_restart) |pat| logrotate.Cron.parse(app.cronAlias(pat)) catch null else null;
        p.next_cron = if (p.cron) |cr| cr.next(@divFloor(sys.realtimeMs(), 1000)) else null;
        if (p.cron != null) dlog("Registering a cron job on: {d}", .{p.pm_id});
    }

    fn closeLogs(_: *Daemon, p: *Proc) void {
        sys.close(p.out_fd);
        sys.close(p.err_fd);
        sys.close(p.log_fd);
        p.out_fd = -1;
        p.err_fd = -1;
        p.log_fd = -1;
    }

    fn openLogs(_: *Daemon, p: *Proc) void {
        if (p.out_fd < 0) p.out_fd = sys.openAppend(p.out_path);
        if (p.err_fd < 0) p.err_fd = sys.openAppend(p.err_path);
        if (p.log_fd < 0) if (p.log_path) |lp| {
            p.log_fd = sys.openAppend(lp);
        };
    }

    fn reloadLogs(d: *Daemon) void {
        dlog("Reloading logs...", .{});
        for (d.procs.items) |p| {
            d.closeLogs(p);
            d.openLogs(p);
        }
    }

    fn removeProc(d: *Daemon, p: *Proc) void {
        defer d.releaseListeners();
        d.closeIpc(p);
        d.publishProcess(p, "delete");
        d.disableWatch(p);
        d.closeLogs(p);
        _ = c.unlink(p.pid_path.ptr);
        for (d.procs.items, 0..) |q, i| if (q == p) {
            _ = d.procs.orderedRemove(i);
            break;
        };
        p.arena.deinit();
        d.gpa.destroy(p);
    }

    /// Start requested by a client: clears the crash-loop counters first, as
    /// pm2 does on start and restart.
    fn manualStart(d: *Daemon, p: *Proc) !void {
        p.restart_at = null;
        p.created_at = 0;
        p.unstable_restarts = 0;
        p.prev_restart_delay = 0;
        try d.launch(p);
    }

    fn launch(d: *Daemon, p: *Proc) !void {
        d.spawn(p) catch |e| {
            p.status = .errored;
            p.pid = 0;
            const msg = if (e == error.Reported) d.err_buf[0..d.err_len] else @errorName(e);
            dlog("App [{s}:{d}] failed to start: {s}", .{ p.cfg.name, p.pm_id, msg });
            if (p.err_fd >= 0) {
                var buf: [1200]u8 = undefined;
                sys.writeAll(p.err_fd, std.mem.print(&buf, "rtz: failed to start: {s}\n", .{msg}) catch msg);
            }
            d.publishProcess(p, "errored");
            if (e != error.Reported) return d.fail("{s}", .{msg});
            return error.Reported;
        };
    }

    fn spawn(d: *Daemon, p: *Proc) !void {
        const cluster = isCluster(p);
        dlog("App [{s}:{d}] starting in -{s} mode-", .{ p.cfg.name, p.pm_id, if (cluster) "cluster" else "fork" });
        d.openLogs(p);

        var scratch: std.heap.ArenaAllocator = .init(d.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();

        var argv: std.ArrayList(?[*:0]const u8) = .empty;
        const direct = std.mem.eql(u8, p.cfg.exec_interpreter, "none");
        // The preload's channel on fd 3: every cluster instance, and fork-mode
        // Node/Bun apps that are stopped with a message.
        const container = app.isContainer(p.cfg);
        const ipc = !container and (cluster or (p.cfg.shutdown_with_message and !direct and app.isJsRuntime(p.cfg.exec_interpreter)));
        // The same channel for a node container, over the socket in ipc_dir.
        const container_ipc = usesContainerIpc(p);
        if (container_ipc) try d.openIpc(p);
        if (!container) {
            if (!direct) {
                try argv.append(a, try sys.dupeZ(a, p.cfg.exec_interpreter));
                if (ipc) {
                    try argv.append(a, "-r");
                    try argv.append(a, d.home.preload.ptr);
                }
                for (p.cfg.node_args) |arg| try argv.append(a, try sys.dupeZ(a, arg));
            }
            try argv.append(a, try sys.dupeZ(a, p.cfg.pm_exec_path));
            for (p.cfg.args) |arg| try argv.append(a, try sys.dupeZ(a, arg));
            try argv.append(a, null);
        }

        // pm2 passes its own fields to the app's environment.
        var env: std.array_hash_map.String([]const u8) = .empty;
        var it = p.cfg.env.map.iterator();
        while (it.next()) |e| try env.put(a, e.key_ptr.*, e.value_ptr.*);
        try env.put(a, "name", p.cfg.name);
        try env.put(a, "namespace", p.cfg.namespace);
        try env.put(a, "pm_id", try a.print("{d}", .{p.pm_id}));
        try env.put(a, p.cfg.instance_var, try a.print("{d}", .{p.instance}));
        if (p.cfg.increment_var) |iv| {
            const base = std.fmt.parseInt(i64, p.cfg.env.map.get(iv) orelse "0", 10) catch 0;
            try env.put(a, iv, try a.print("{d}", .{base + p.instance}));
        }
        if (ipc) try env.put(a, "RTZ_IPC_FD", "3");
        if (container_ipc) try env.put(a, "RTZ_IPC_PATH", container_ipc_path);
        if (cluster) try env.put(a, "RTZ_CLUSTER", "1");
        // A container gets the socket over its channel when it connects; bound
        // here all the same, so the port is held from the start.
        const bound_fd: c.fd_t = if (cluster) d.sharedSocket(p) else -1;
        const shared_fd: c.fd_t = if (container) -1 else bound_fd;
        if (shared_fd >= 0) try env.put(a, "RTZ_LISTEN_FD", "4");
        if (bound_fd >= 0) {
            try env.put(a, "RTZ_LISTEN_PORT", p.cfg.env.map.get("PORT").?);
        }
        try env.put(a, "RTZ_HOME", d.home.root);
        var envp: std.ArrayList(?[*:0]const u8) = .empty;
        if (container) {
            try d.containerArgv(a, p, &argv, &env);
            // The engine's client runs with the daemon's environment (PATH,
            // HOME, DOCKER_HOST); `-e KEY` passes the app's variables on.
            var i: usize = 0;
            while (sys.environ[i]) |kv| : (i += 1) {
                const entry = std.mem.span(kv);
                const eq = std.mem.findScalar(u8, entry, '=') orelse continue;
                if (!env.contains(entry[0..eq])) try envp.append(a, kv);
            }
            // The engine refuses to start when the cid file exists.
            _ = c.unlink(p.cid_path.ptr);
            p.container_id_len = 0;
            p.cgroup_len = 0;
            p.cgroup_tries = 0;
            p.container_killed = false;
        }
        var eit = env.iterator();
        while (eit.next()) |e| try envp.append(a, try a.printSentinel("{s}={s}", .{ e.key_ptr.*, e.value_ptr.* }, 0));
        try envp.append(a, null);

        const cwd = try sys.dupeZ(a, p.cfg.pm_cwd);
        const argv_z: [*:null]const ?[*:0]const u8 = @ptrCast(argv.items.ptr);
        const envp_z: [*:null]const ?[*:0]const u8 = @ptrCast(envp.items.ptr);

        var out_pipe: [2]c.fd_t = undefined;
        var err_pipe: [2]c.fd_t = undefined;
        var exec_pipe: [2]c.fd_t = undefined;
        try sys.pipe(&out_pipe, false);
        try sys.pipe(&err_pipe, false);
        try sys.pipe(&exec_pipe, false);
        var msg_pipe: [2]c.fd_t = .{ -1, -1 };
        if (ipc) try sys.socketPair(&msg_pipe);
        // As pm2's fork mode, stdin is a pipe the daemon keeps open; cluster
        // instances, which pm2 cannot send lines to, get /dev/null.
        var in_pipe: [2]c.fd_t = .{ -1, -1 };
        if (!cluster) try sys.pipe(&in_pipe, false);
        const devnull = c.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true });

        const pid = c.fork();
        if (pid < 0) {
            for ([_]c.fd_t{ out_pipe[0], out_pipe[1], err_pipe[0], err_pipe[1], exec_pipe[0], exec_pipe[1], msg_pipe[0], msg_pipe[1], in_pipe[0], in_pipe[1], devnull }) |fd| sys.close(fd);
            return error.SysCall;
        }
        if (pid == 0) {
            // Child: its own session and process group, so stopping the app
            // signals everything it started (pm2's treekill).
            _ = c.setsid();
            if (app_file_limit) |*l| _ = c.setrlimit(.NOFILE, l);
            var dfl: c.Sigaction = .{ .handler = .{ .handler = c.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
            for ([_]c.SIG{ .CHLD, .TERM, .INT, .HUP, .USR2, .PIPE }) |s| _ = c.sigaction(s, &dfl, null);
            _ = c.dup2(if (in_pipe[0] >= 0) in_pipe[0] else devnull, 0);
            _ = c.dup2(out_pipe[1], 1);
            _ = c.dup2(err_pipe[1], 2);
            // Move both above the target numbers first so neither dup2
            // overwrites the other; dup2 clears close-on-exec on the copy.
            const msg_w = if (msg_pipe[1] >= 0) c.fcntl(msg_pipe[1], c.F.DUPFD, @as(c_int, 10)) else -1;
            const listen_fd = if (shared_fd >= 0) c.fcntl(shared_fd, c.F.DUPFD, @as(c_int, 10)) else -1;
            if (msg_w >= 0) _ = c.dup2(msg_w, 3);
            if (listen_fd >= 0) _ = c.dup2(listen_fd, 4);
            // --uid/--gid: drop root's groups, then the group, then the user.
            const as_user = p.cfg.uid != null or p.cfg.gid != null;
            if ((!as_user or setgroups(0, null) == 0) and
                (if (p.cfg.gid) |g| c.setgid(g) == 0 else true) and
                (if (p.cfg.uid) |u| c.setuid(u) == 0 else true) and
                c.chdir(cwd.ptr) == 0) _ = c.execve(argv_z[0].?, argv_z, envp_z);
            const e: i32 = c._errno().*;
            _ = c.write(exec_pipe[1], @ptrCast(&e), @sizeOf(i32));
            c._exit(127);
        }

        sys.close(out_pipe[1]);
        sys.close(err_pipe[1]);
        sys.close(exec_pipe[1]);
        sys.close(msg_pipe[1]);
        sys.close(in_pipe[0]);
        sys.close(devnull);
        var child_errno: i32 = 0;
        const got = c.read(exec_pipe[0], @ptrCast(&child_errno), @sizeOf(i32));
        sys.close(exec_pipe[0]);
        if (got == @sizeOf(i32)) {
            sys.close(out_pipe[0]);
            sys.close(err_pipe[0]);
            sys.close(msg_pipe[0]);
            sys.close(in_pipe[1]);
            _ = c.waitpid(pid, null, 0);
            const ename = @tagName(@as(c.E, @fromBackingInt(@intCast(child_errno))));
            return d.fail("spawn {s} in {s} failed: {s}", .{ std.mem.span(argv_z[0].?), p.cfg.pm_cwd, ename });
        }

        sys.setNonBlocking(out_pipe[0]);
        sys.setNonBlocking(err_pipe[0]);
        try d.streams.append(d.gpa, .{ .fd = out_pipe[0], .pm_id = p.pm_id, .pid = pid, .kind = .out });
        try d.streams.append(d.gpa, .{ .fd = err_pipe[0], .pm_id = p.pm_id, .pid = pid, .kind = .err });
        if (msg_pipe[0] >= 0) {
            sys.setNonBlocking(msg_pipe[0]);
            try d.streams.append(d.gpa, .{ .fd = msg_pipe[0], .pm_id = p.pm_id, .pid = pid, .kind = .msg });
        }

        p.pid = pid;
        sys.close(p.stdin_fd);
        p.stdin_fd = in_pipe[1];
        if (p.stdin_fd >= 0) sys.setNonBlocking(p.stdin_fd);
        p.status = if (container) .launching else .online;
        p.pm_uptime = sys.realtimeMs();
        if (p.created_at == 0) p.created_at = p.pm_uptime;
        p.last_sample = 0;
        p.cpu = 0;
        var pidbuf: [32]u8 = undefined;
        sys.writeFileAtomic(d.gpa, p.pid_path, std.mem.print(&pidbuf, "{d}", .{pid}) catch unreachable) catch {};
        if (p.cfg.watch and p.watcher == null) d.enableWatch(p);
        if (container) {
            dlog("App [{s}:{d}] launching {s} container of {s}", .{ p.cfg.name, p.pm_id, p.cfg.runtime, p.cfg.image.? });
            return;
        }
        dlog("App [{s}:{d}] online", .{ p.cfg.name, p.pm_id });
        d.publishProcess(p, "online");
    }

    /// `<engine> run` for a container app. `--rm` and no restart policy:
    /// rtz restarts it. `--init`, because PID 1 without a handler ignores
    /// SIGINT and SIGTERM. The client streams the output, so the engine keeps
    /// no second copy of the logs. The labels let a new daemon find the
    /// containers an old one left behind.
    fn containerArgv(d: *Daemon, a: Allocator, p: *Proc, argv: *std.ArrayList(?[*:0]const u8), env: *const std.array_hash_map.String([]const u8)) !void {
        const cfg = p.cfg;
        var words: std.ArrayList([]const u8) = .empty;
        try words.appendSlice(a, &.{ cfg.container_engine.?, "run", "--rm", "-i", "--init", "--log-driver", "none", "--cidfile", p.cid_path });
        try words.appendSlice(a, &.{ "--label", try a.print("rtz.home={s}", .{d.home.root}) });
        try words.appendSlice(a, &.{ "--label", try a.print("rtz.name={s}", .{cfg.name}) });
        try words.appendSlice(a, &.{ "--label", try a.print("rtz.pm_id={d}", .{p.pm_id}) });
        for (env.keys()) |k| try words.appendSlice(a, &.{ "-e", k });
        const ipc = usesContainerIpc(p);
        if (ipc) try words.appendSlice(a, &.{ "-v", try a.print("{s}:{s}", .{ p.ipc_dir, container_ipc_dir }) });
        try words.appendSlice(a, cfg.container_args);
        try words.append(a, cfg.image.?);
        if (cfg.pm_exec_path.len > 0) try words.append(a, cfg.pm_exec_path);
        if (ipc) try words.appendSlice(a, &.{ "-r", container_preload });
        try words.appendSlice(a, cfg.args);
        for (words.items) |w| try argv.append(a, try sys.dupeZ(a, w));
        try argv.append(a, null);
    }

    /// A launching container app goes online once the engine wrote its ID.
    fn checkContainerCreated(d: *Daemon, p: *Proc) void {
        var buf: [128]u8 = undefined;
        const fd = c.open(p.cid_path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (fd < 0) return;
        const n = c.read(fd, &buf, buf.len);
        sys.close(fd);
        if (n <= 0) return;
        const id = std.mem.trim(u8, buf[0..@intCast(n)], " \n");
        if (id.len == 0 or id.len > p.container_id.len) return;
        @memcpy(p.container_id[0..id.len], id);
        p.container_id_len = id.len;
        p.status = .online;
        p.pm_uptime = sys.realtimeMs();
        dlog("App [{s}:{d}] online (container {s})", .{ p.cfg.name, p.pm_id, id[0..@min(12, id.len)] });
        d.publishProcess(p, "online");
    }

    /// Finds the container's cgroup v2 directory from any of its processes,
    /// whose /proc/<pid>/cgroup names a scope or directory with its ID.
    fn findContainerCgroup(d: *Daemon, p: *Proc) void {
        if (builtin.os.tag != .linux or p.container_id_len == 0 or p.cgroup_tries >= 10) return;
        p.cgroup_tries += 1;
        const id = p.container_id[0..p.container_id_len];
        const dir = c.opendir("/proc") orelse return;
        defer _ = c.closedir(dir);
        while (c.readdir(dir)) |ent| {
            const pid_name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&ent.name)), 0);
            if (pid_name.len == 0 or !std.ascii.isDigit(pid_name[0])) continue;
            var pb: [64]u8 = undefined;
            const path = std.mem.print(&pb, "/proc/{s}/cgroup", .{pid_name}) catch continue;
            const text = sys.readFileAlloc(d.gpa, path, 4096) catch continue;
            defer d.gpa.free(text);
            // cgroup v2: a single "0::<path>" line.
            const line = std.mem.trim(u8, text, " \n");
            if (!std.mem.startsWith(u8, line, "0::") or std.mem.find(u8, line, id) == null) continue;
            const full = std.mem.print(&p.cgroup_buf, "/sys/fs/cgroup{s}", .{line[3..]}) catch return;
            p.cgroup_len = full.len;
            return;
        }
    }

    /// CPU time and memory of a container's cgroup.
    fn readCgroupSample(d: *Daemon, p: *Proc) ?Sample {
        if (p.cgroup_len == 0) d.findContainerCgroup(p);
        if (p.cgroup_len == 0) return null;
        const dir = p.cgroup_buf[0..p.cgroup_len];
        var pb: [600]u8 = undefined;
        const mem_text = sys.readFileAlloc(d.gpa, std.mem.print(&pb, "{s}/memory.current", .{dir}) catch return null, 64) catch return null;
        defer d.gpa.free(mem_text);
        const cpu_text = sys.readFileAlloc(d.gpa, std.mem.print(&pb, "{s}/cpu.stat", .{dir}) catch return null, 4096) catch return null;
        defer d.gpa.free(cpu_text);
        var usage_usec: u64 = 0;
        var lines = std.mem.tokenizeScalar(u8, cpu_text, '\n');
        while (lines.next()) |l| if (std.mem.startsWith(u8, l, "usage_usec ")) {
            usage_usec = std.fmt.parseInt(u64, l["usage_usec ".len..], 10) catch 0;
        };
        const mem = std.fmt.parseInt(u64, std.mem.trim(u8, mem_text, " \n"), 10) catch return null;
        return .{ .cpu_ns = usage_usec * std.time.ns_per_us, .rss_bytes = mem };
    }

    /// The listening socket in ipc_dir, with the preload next to it. Kept
    /// across restarts; anyone may connect, as the container's user can be
    /// anyone and only this app's container mounts the directory.
    fn openIpc(d: *Daemon, p: *Proc) !void {
        if (p.ipc_listen_fd >= 0) return;
        var scratch: std.heap.ArenaAllocator = .init(d.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        try sys.mkdirP(a, p.ipc_dir);
        _ = c.chmod(p.ipc_dir.ptr, 0o755);
        try sys.writeFileAtomic(a, try a.print("{s}/rtz-cluster.js", .{p.ipc_dir}), cluster_preload);
        const sock = try a.printSentinel("{s}/rtz.sock", .{p.ipc_dir}, 0);
        _ = c.unlink(sock.ptr);
        p.ipc_listen_fd = sys.listenUnix(sock) catch |e| return d.fail("could not listen on {s}: {s}", .{ sock, @errorName(e) });
        _ = c.chmod(sock.ptr, 0o666);
    }

    fn closeIpc(d: *Daemon, p: *Proc) void {
        if (p.ipc_listen_fd < 0) return;
        sys.close(p.ipc_listen_fd);
        p.ipc_listen_fd = -1;
        var buf: [600]u8 = undefined;
        for ([_][]const u8{ "rtz.sock", "rtz-cluster.js" }) |f| {
            const path = std.mem.printSentinel(&buf, "{s}/{s}", .{ p.ipc_dir, f }, 0) catch continue;
            _ = c.unlink(path.ptr);
        }
        _ = c.rmdir(p.ipc_dir.ptr);
        _ = d;
    }

    /// The preload of the app's current process connected: the connection
    /// is its channel, and in cluster mode the first line, empty, carries
    /// the shared listening socket.
    fn acceptIpc(d: *Daemon, p: *Proc) void {
        while (sys.acceptNonBlocking(p.ipc_listen_fd)) |fd| {
            if (p.pid <= 0) {
                sys.close(fd);
                continue;
            }
            const shared = if (isCluster(p)) d.sharedSocket(p) else -1;
            const ok = if (shared >= 0) (if (sys.sendFd(fd, shared, "\n")) |_| true else |_| false) else c.write(fd, "\n", 1) == 1;
            if (!ok) {
                dlog("App [{s}:{d}] could not be sent its channel", .{ p.cfg.name, p.pm_id });
                sys.close(fd);
                continue;
            }
            d.streams.append(d.gpa, .{ .fd = fd, .pm_id = p.pm_id, .pid = p.pid, .kind = .msg }) catch sys.close(fd);
        }
    }

    /// Kills the old process of a rolling reload; for a container app, its
    /// container, which SIGKILL to the client would leave running.
    fn killOld(d: *Daemon, p: *Proc) void {
        if (app.isContainer(p.cfg) and p.old_container_id_len > 0) {
            d.killContainer(p, p.old_container_id[0..p.old_container_id_len]);
        } else signalApp(p, p.old_pid, .KILL);
    }

    /// Runs `<engine> kill <id>` without waiting; reap ignores its exit.
    fn killContainer(d: *Daemon, p: *Proc, id: []const u8) void {
        _ = d;
        const engine = p.cfg.container_engine.?;
        var eb: [1024]u8 = undefined;
        var ib: [72]u8 = undefined;
        const engine_z = std.mem.printSentinel(&eb, "{s}", .{engine}, 0) catch return;
        const id_z = std.mem.printSentinel(&ib, "{s}", .{id}, 0) catch return;
        const argv = [_:null]?[*:0]const u8{ engine_z, "kill", id_z };
        const pid = c.fork();
        if (pid != 0) return;
        _ = c.setsid();
        const devnull = c.open("/dev/null", .{ .ACCMODE = .RDWR });
        for ([_]c.fd_t{ 0, 1, 2 }) |fd| _ = c.dup2(devnull, fd);
        _ = c.execve(engine_z, &argv, @ptrCast(sys.environ));
        c._exit(127);
    }

    /// Asks a process to stop: kill_signal to its process group now, SIGKILL
    /// after kill_timeout. Exits are handled in handleExit.
    fn stopProc(d: *Daemon, p: *Proc) void {
        // Already stopping: its process group is on its way out.
        if (p.group_pid > 0) return;
        p.restart_at = null;
        // A stop during a reload ends it: the old process goes at once.
        if (p.old_pid > 0) d.killOld(p);
        p.reload = .none;
        p.reload_deadline = null;
        if (std.mem.findScalar(u32, d.reload_queue.items, p.pm_id)) |i| _ = d.reload_queue.orderedRemove(i);
        if (p.pid <= 0) {
            p.status = .stopped;
            return;
        }
        if (p.status == .stopping) return;
        dlog("Stopping app:{s} id:{d}", .{ p.cfg.name, p.pm_id });
        p.status = .stopping;
        d.askToStop(p, p.pid);
        p.kill_deadline = sys.monotonicMs() + @as(i64, @intCast(p.cfg.kill_timeout));
    }

    /// pm2's killProcess: with shutdown_with_message, "shutdown" over the
    /// process's channel, else (or without a channel) kill_signal. SIGKILL
    /// follows after kill_timeout either way.
    fn askToStop(d: *Daemon, p: *Proc, pid: c.pid_t) void {
        if (p.cfg.shutdown_with_message) {
            for (d.streams.items) |s| if (s.kind == .msg and s.pid == pid and !s.dead) {
                const line = "shutdown\n";
                if (c.write(s.fd, line, line.len) == line.len) return;
            };
            dlog("[AppKill] {d} pid cannot be notified with send()", .{pid});
        }
        signalApp(p, pid, sys.signalFromName(p.cfg.kill_signal) orelse .INT);
    }

    /// After stopProc: applies after_stop to processes that were not running
    /// and so stopped synchronously.
    fn settleStopped(d: *Daemon, p: *Proc) void {
        if (p.status == .stopping) return;
        switch (p.after_stop) {
            .none => {},
            .restart => {
                p.after_stop = .none;
                d.manualStart(p) catch {};
            },
            .delete => d.removeProc(p),
        }
    }

    fn beginKill(d: *Daemon) void {
        if (!d.killing) for (d.procs.items) |p| d.disableWatch(p);
        d.reload_queue.clearRetainingCapacity();
        d.killing = true;
        for (d.procs.items) |p| {
            p.after_stop = .none;
            d.stopProc(p);
        }
    }

    // ---------------------------------------------------------------- watch

    fn enableWatch(d: *Daemon, p: *Proc) void {
        d.disableWatch(p);
        var quiet: std.ArrayList([]const u8) = .empty;
        const a = p.arena.allocator();
        for ([_]?[]const u8{ p.out_path, p.err_path, p.log_path, p.pid_path, d.home.root }) |q| {
            if (q) |path| quiet.append(a, path) catch return;
        }
        p.watcher = watch.Watcher.create(d.gpa, p.cfg.pm_cwd, p.cfg.watch_paths, p.cfg.ignore_watch, quiet.items, p.cfg.watch_ext) catch |e| {
            dlog("[Watch] Could not watch {s}: {s}", .{ p.cfg.name, @errorName(e) });
            return;
        };
        dlog("[Watch] Start watching {s}", .{p.cfg.name});
    }

    fn disableWatch(d: *Daemon, p: *Proc) void {
        const w = p.watcher orelse return;
        w.destroy(d.gpa);
        p.watcher = null;
        p.watch_restart_at = null;
        dlog("[Watch] Stop watching {s}", .{p.cfg.name});
    }

    fn onWatchEvent(d: *Daemon, p: *Proc) void {
        const path = p.watcher.?.drain() orelse return;
        if (p.watch_restart_at != null or d.killing) return;
        dlog("Change detected on path {s} for app {s} - restarting", .{ path, p.cfg.name });
        p.watch_restart_at = sys.monotonicMs() + @as(i64, @intCast(p.cfg.watch_delay));
    }

    /// pm2's restartProcessName: restart a running app, start a stopped or
    /// errored one, leave one that is stopping alone.
    /// Restarts a running app, or starts a stopped one, for a file change or
    /// a cron match.
    fn restartNow(d: *Daemon, p: *Proc) void {
        if (p.status == .stopping or p.after_stop != .none) return;
        if (p.pid > 0) {
            p.after_stop = .restart;
            d.stopProc(p);
        } else {
            d.manualStart(p) catch {};
        }
    }

    // -------------------------------------------------------------- sockets

    /// The daemon-held socket for a cluster app's declared PORT, bound on
    /// first use. -1 when the app declares no port or it cannot be bound;
    /// the preload then falls back to SO_REUSEPORT.
    fn sharedSocket(d: *Daemon, p: *Proc) c.fd_t {
        const port_text = p.cfg.env.map.get("PORT") orelse return -1;
        const port = std.fmt.parseInt(u16, std.mem.trim(u8, port_text, " "), 10) catch return -1;
        if (port == 0) return -1;
        for (d.listeners.items) |l| if (l.port == port) return l.fd;
        const fd = sys.listenTcp(port) catch |e| {
            dlog("App [{s}:{d}] could not bind port {d} ({s}); instances share it with SO_REUSEPORT instead", .{ p.cfg.name, p.pm_id, port, @errorName(e) });
            return -1;
        };
        d.listeners.append(d.gpa, .{ .port = port, .fd = fd }) catch {
            sys.close(fd);
            return -1;
        };
        dlog("Listening on port {d} for cluster app {s}", .{ port, p.cfg.name });
        return fd;
    }

    /// Closes sockets no cluster app declares any more.
    fn releaseListeners(d: *Daemon) void {
        var i: usize = 0;
        outer: while (i < d.listeners.items.len) {
            const l = d.listeners.items[i];
            for (d.procs.items) |p| {
                if (!isCluster(p)) continue;
                const port = std.fmt.parseInt(u16, std.mem.trim(u8, p.cfg.env.map.get("PORT") orelse "", " "), 10) catch continue;
                if (port == l.port) {
                    i += 1;
                    continue :outer;
                }
            }
            dlog("Closing port {d}: no cluster app uses it", .{l.port});
            sys.close(l.fd);
            _ = d.listeners.orderedRemove(i);
        }
    }

    // --------------------------------------------------------------- reload

    fn byOldPid(d: *Daemon, pid: c.pid_t) ?*Proc {
        for (d.procs.items) |p| if (p.old_pid == pid) return p;
        return null;
    }

    /// pm2's injectVariables: the lowest instance number not in use by an
    /// app with the same name.
    fn freeInstance(d: *Daemon, name: []const u8) u32 {
        var i: u32 = 0;
        outer: while (true) : (i += 1) {
            for (d.procs.items) |q| if (q.instance == i and std.mem.eql(u8, q.cfg.name, name)) continue :outer;
            return i;
        }
    }

    /// Starts the next queued reload unless one is running. Instances reload
    /// one at a time, so the others keep serving.
    fn pumpReload(d: *Daemon) void {
        for (d.procs.items) |p| if (p.reload != .none) return;
        while (d.reload_queue.items.len > 0) {
            const p = d.byId(d.reload_queue.orderedRemove(0)) orelse continue;
            if (p.status != .online or p.pid <= 0) {
                if (p.pid <= 0) d.manualStart(p) catch {};
                continue;
            }
            if (d.beginReload(p)) return;
        }
    }

    /// pm2's hardReload: start a new process next to the running one.
    fn beginReload(d: *Daemon, p: *Proc) bool {
        dlog("-reload- Starting a new process for App [{s}:{d}]", .{ p.cfg.name, p.pm_id });
        p.old_pid = p.pid;
        p.pid = 0;
        @memcpy(p.old_container_id[0..p.container_id_len], p.container_id[0..p.container_id_len]);
        p.old_container_id_len = p.container_id_len;
        p.restart_time += 1;
        p.created_at = 0;
        p.unstable_restarts = 0;
        p.prev_restart_delay = 0;
        d.launch(p) catch {
            p.pid = p.old_pid;
            p.old_pid = 0;
            p.restoreOldContainer();
            p.status = .online;
            p.restart_time -= 1;
            return false;
        };
        p.reload = .waiting;
        p.reload_deadline = sys.monotonicMs() + @as(i64, @intCast(p.cfg.listen_timeout));
        return true;
    }

    fn onMessage(d: *Daemon, s: *Stream, data: []const u8) void {
        const p = d.byId(s.pm_id) orelse return;
        if (p.pid != s.pid) return;
        const want: []const u8 = if (p.cfg.wait_ready) "ready" else "listening";
        var it = std.mem.tokenizeScalar(u8, data, '\n');
        while (it.next()) |line| {
            if (p.reload == .waiting and std.mem.eql(u8, line, want)) {
                dlog("-reload- New process of App [{s}:{d}] {s}", .{ p.cfg.name, p.pm_id, line });
                d.retireOld(p);
            }
        }
    }

    /// The new process is ready (or listen_timeout passed): stop the old one.
    fn retireOld(d: *Daemon, p: *Proc) void {
        if (p.old_pid <= 0) {
            p.reload = .none;
            p.reload_deadline = null;
            d.pumpReload();
            return;
        }
        d.askToStop(p, p.old_pid);
        p.reload = .stopping_old;
        p.reload_deadline = sys.monotonicMs() + @as(i64, @intCast(p.cfg.kill_timeout));
    }

    fn oldExited(d: *Daemon, p: *Proc) void {
        p.old_pid = 0;
        // Still waiting for the new process; retireOld then has nothing to stop.
        if (p.reload == .waiting) return;
        if (p.reload == .stopping_old) dlog("-reload- App [{s}:{d}] reloaded", .{ p.cfg.name, p.pm_id });
        p.reload = .none;
        p.reload_deadline = null;
        d.pumpReload();
    }

    /// pm2's scale: N sets the count, +N adds and -N removes instances.
    /// Removal takes the oldest instances first, as pm2 does.
    fn doScale(d: *Daemon, conn: *Conn, req: Req, js: *Stringify, name: []const u8) !Outcome {
        const num = req.str("number") orelse return d.fail("missing number", .{});
        var procs: std.ArrayList(*Proc) = .empty;
        for (d.procs.items) |p| if (std.mem.eql(u8, p.cfg.name, name)) try procs.append(req.a, p);
        if (procs.items.len == 0) return d.fail("Application {s} not found", .{name});
        const count: i64 = @intCast(procs.items.len);
        const n = std.fmt.parseInt(i64, num, 10) catch return d.fail("invalid number {s}", .{num});
        var delta = if (num[0] == '+' or num[0] == '-') n else n - count;
        delta = @max(delta, -count);
        if (delta == 0) return d.fail("Nothing to do", .{});
        var ids: std.ArrayList(u32) = .empty;
        if (delta > 0) {
            const text = try Stringify.valueAlloc(req.a, procs.items[0].cfg, .{});
            const value = try std.json.parseFromSliceLeaky(std.json.Value, req.a, text, .{});
            for (0..@intCast(delta)) |_| {
                const p = try d.addProc(req.a, value);
                dlog("Scaling up application {s}: App [{s}:{d}]", .{ name, name, p.pm_id });
                d.manualStart(p) catch {};
                try ids.append(req.a, p.pm_id);
            }
        } else {
            for (procs.items[0..@intCast(-delta)]) |p| {
                try ids.append(req.a, p.pm_id);
                p.after_stop = .delete;
                d.stopProc(p);
                d.settleStopped(p);
            }
        }
        for (d.procs.items) |p| if (std.mem.eql(u8, p.cfg.name, name)) {
            p.cfg.instances = @intCast(count + delta);
        };
        return d.deferReply(conn, req, js, ids.items);
    }

    // ----------------------------------------------------------------- logs

    fn readStream(d: *Daemon, s: *Stream) void {
        var buf: [65536]u8 = undefined;
        while (true) {
            const n = c.read(s.fd, &buf, buf.len);
            if (n < 0) {
                if (sys.errno() == .INTR) continue;
                if (sys.errno() == .AGAIN) return;
            }
            if (n <= 0) {
                sys.close(s.fd);
                s.dead = true;
                return;
            }
            if (s.kind == .msg) d.onMessage(s, buf[0..@intCast(n)]) else d.writeLog(s, buf[0..@intCast(n)]);
        }
    }

    fn writeLog(d: *Daemon, s: *Stream, data: []const u8) void {
        // The app may have been deleted while an orphan still writes.
        const p = d.byId(s.pm_id) orelse return;
        d.openLogs(p);
        const fd = if (s.kind == .out) p.out_fd else p.err_fd;
        var json_buf: std.Io.Writer.Allocating = .init(d.gpa);
        defer json_buf.deinit();
        var line = data;
        if (p.cfg.log_type != null and std.mem.eql(u8, p.cfg.log_type.?, "json")) {
            // pm2's log_type json: one object per chunk of output.
            var tb: [128]u8 = undefined;
            const now = sys.realtimeMs();
            const ts = if (p.cfg.log_date_format) |fmt| blk: {
                var w: std.Io.Writer = .fixed(&tb);
                timefmt.format(&w, fmt, timefmt.localParts(now)) catch {};
                break :blk w.buffered();
            } else timefmt.isoUtc(&tb, now);
            var js: Stringify = .{ .writer = &json_buf.writer };
            js.write(.{ .message = data, .timestamp = ts, .type = @tagName(s.kind), .process_id = p.pm_id, .app_name = p.cfg.name }) catch return;
            json_buf.writer.writeByte('\n') catch return;
            line = json_buf.written();
            sys.writeAll(fd, line);
            if (p.log_fd >= 0) sys.writeAll(p.log_fd, line);
        } else if (p.cfg.log_date_format) |fmt| {
            var tsbuf: [128]u8 = undefined;
            var w: std.Io.Writer = .fixed(&tsbuf);
            timefmt.format(&w, fmt, timefmt.localParts(sys.realtimeMs())) catch {};
            w.writeAll(": ") catch {};
            const prefix = w.buffered();
            var rest = data;
            while (rest.len > 0) {
                const end = if (std.mem.findScalar(u8, rest, '\n')) |i| i + 1 else rest.len;
                if (s.at_line_start) {
                    sys.writeAll(fd, prefix);
                    if (p.log_fd >= 0) sys.writeAll(p.log_fd, prefix);
                }
                sys.writeAll(fd, rest[0..end]);
                if (p.log_fd >= 0) sys.writeAll(p.log_fd, rest[0..end]);
                s.at_line_start = rest[end - 1] == '\n';
                rest = rest[end..];
            }
        } else {
            sys.writeAll(fd, data);
            if (p.log_fd >= 0) sys.writeAll(p.log_fd, data);
        }
        d.publish(struct {
            p: *Proc,
            kind: []const u8,
            data: []const u8,
            fn write(e: @This(), js: *Stringify) !void {
                try js.objectField("event");
                try js.write("log");
                try js.objectField("stream");
                try js.write(e.kind);
                try js.objectField("pm_id");
                try js.write(e.p.pm_id);
                try js.objectField("name");
                try js.write(e.p.cfg.name);
                try js.objectField("data");
                try js.write(e.data);
            }
        }{ .p = p, .kind = @tagName(s.kind), .data = line });
    }

    fn publishProcess(d: *Daemon, p: *Proc, event: []const u8) void {
        d.publish(struct {
            p: *Proc,
            event: []const u8,
            fn write(e: @This(), js: *Stringify) !void {
                try js.objectField("event");
                try js.write("process");
                try js.objectField("type");
                try js.write(e.event);
                try js.objectField("pm_id");
                try js.write(e.p.pm_id);
                try js.objectField("name");
                try js.write(e.p.cfg.name);
                try js.objectField("status");
                try js.write(@tagName(e.p.status));
                try js.objectField("exit_code");
                try js.write(e.p.exit_code);
            }
        }{ .p = p, .event = event });
    }

    /// Sends an event line to every subscribed connection.
    fn publish(d: *Daemon, ev: anytype) void {
        var any = false;
        for (d.conns.items) |conn| any = any or conn.subscribed;
        if (!any) return;
        var aw: std.Io.Writer.Allocating = .init(d.gpa);
        defer aw.deinit();
        var js: Stringify = .{ .writer = &aw.writer };
        js.beginObject() catch return;
        ev.write(&js) catch return;
        // Wall-clock milliseconds, as pm2's packet.at.
        js.objectField("at") catch return;
        js.write(sys.realtimeMs()) catch return;
        js.endObject() catch return;
        aw.writer.writeByte('\n') catch return;
        for (d.conns.items) |conn| {
            if (conn.subscribed and !conn.dead) d.send(conn, aw.written());
        }
    }

    // ---------------------------------------------------------- connections

    fn acceptConns(d: *Daemon) void {
        while (true) {
            const fd = sys.acceptNonBlocking(d.listen_fd) orelse return;
            const conn = d.gpa.create(Conn) catch {
                sys.close(fd);
                return;
            };
            conn.* = .{ .id = d.next_conn_id, .fd = fd };
            d.next_conn_id += 1;
            d.conns.append(d.gpa, conn) catch {
                sys.close(fd);
                d.gpa.destroy(conn);
                return;
            };
        }
    }

    fn findConn(d: *Daemon, id: u64) ?*Conn {
        for (d.conns.items) |conn| if (conn.id == id and !conn.dead) return conn;
        return null;
    }

    fn readConn(d: *Daemon, conn: *Conn) void {
        if (conn.dead) return;
        var buf: [16384]u8 = undefined;
        while (true) {
            const n = c.read(conn.fd, &buf, buf.len);
            if (n < 0 and (sys.errno() == .AGAIN or sys.errno() == .INTR)) break;
            if (n <= 0) {
                conn.dead = true;
                return;
            }
            conn.in.appendSlice(d.gpa, buf[0..@intCast(n)]) catch {
                conn.dead = true;
                return;
            };
        }
        while (std.mem.findScalar(u8, conn.in.items, '\n')) |nl| {
            const line = d.gpa.dupe(u8, conn.in.items[0..nl]) catch return;
            defer d.gpa.free(line);
            std.mem.copyForwards(u8, conn.in.items, conn.in.items[nl + 1 ..]);
            conn.in.shrinkRetainingCapacity(conn.in.items.len - nl - 1);
            d.handleLine(conn, line);
        }
    }

    fn send(d: *Daemon, conn: *Conn, bytes: []const u8) void {
        if (conn.out.items.len + bytes.len > max_conn_backlog) {
            conn.dead = true;
            return;
        }
        conn.out.appendSlice(d.gpa, bytes) catch {
            conn.dead = true;
            return;
        };
        d.flushConn(conn);
    }

    fn flushConn(_: *Daemon, conn: *Conn) void {
        while (conn.out.items.len > 0 and !conn.dead) {
            const n = c.write(conn.fd, conn.out.items.ptr, conn.out.items.len);
            if (n < 0) {
                if (sys.errno() == .AGAIN) return;
                if (sys.errno() == .INTR) continue;
                conn.dead = true;
                return;
            }
            const k: usize = @intCast(n);
            std.mem.copyForwards(u8, conn.out.items, conn.out.items[k..]);
            conn.out.shrinkRetainingCapacity(conn.out.items.len - k);
        }
    }

    // -------------------------------------------------------------- requests

    const Req = struct {
        id: i64,
        method: []const u8,
        params: std.json.ObjectMap,
        a: Allocator,

        fn str(r: Req, key: []const u8) ?[]const u8 {
            const v = r.params.get(key) orelse return null;
            return switch (v) {
                .string => |s| s,
                .integer => |i| r.a.print("{d}", .{i}) catch null,
                else => null,
            };
        }
    };

    fn handleLine(d: *Daemon, conn: *Conn, line: []const u8) void {
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var req: Req = .{ .id = 0, .method = "", .params = .empty, .a = a };
        const root = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch {
            d.replyError(conn, 0, "malformed request");
            return;
        };
        if (root != .object) return d.replyError(conn, 0, "malformed request");
        if (root.object.get("id")) |v| if (v == .integer) {
            req.id = v.integer;
        };
        if (root.object.get("method")) |v| if (v == .string) {
            req.method = v.string;
        };
        if (root.object.get("params")) |v| if (v == .object) {
            req.params = v.object;
        };

        var res: std.Io.Writer.Allocating = .init(a);
        var js: Stringify = .{ .writer = &res.writer };
        const outcome = d.dispatch(conn, req, &js) catch |e| {
            const msg = switch (e) {
                error.Reported => d.err_buf[0..d.err_len],
                else => @errorName(e),
            };
            d.replyError(conn, req.id, msg);
            return;
        };
        if (outcome == .deferred) return;
        var w: std.Io.Writer.Allocating = .init(a);
        w.writer.print("{{\"id\":{d},\"result\":{s}}}\n", .{ req.id, res.written() }) catch return;
        d.send(conn, w.written());
    }

    fn replyError(d: *Daemon, conn: *Conn, id: i64, msg: []const u8) void {
        var aw: std.Io.Writer.Allocating = .init(d.gpa);
        defer aw.deinit();
        aw.writer.print("{{\"id\":{d},\"error\":", .{id}) catch return;
        Stringify.value(msg, .{}, &aw.writer) catch return;
        aw.writer.writeAll("}\n") catch return;
        d.send(conn, aw.written());
    }

    fn dispatch(d: *Daemon, conn: *Conn, req: Req, js: *Stringify) !Outcome {
        const m = req.method;
        const eq = std.mem.eql;
        if (eq(u8, m, "getReport")) {
            // pm2's getReport: who and what the daemon runs as.
            var exe_buf: [4096]u8 = undefined;
            const exe = sys.selfExe(&exe_buf) catch "";
            const pw = c.getpwuid(c.geteuid());
            try js.write(.{
                .version = version,
                .path = exe,
                .argv = .{ exe, "__daemon" },
                .user = if (pw) |u| (if (u.name) |n| std.mem.span(n) else "") else "",
                .uid = c.geteuid(),
                .gid = c.getegid(),
                .pid = c.getpid(),
                .started_at = d.started_at,
            });
            return .replied;
        }
        if (eq(u8, m, "ping")) {
            try js.beginObject();
            try js.objectField("pid");
            try js.write(c.getpid());
            try js.objectField("version");
            try js.write(version);
            try js.objectField("home");
            try js.write(d.home.root);
            try js.endObject();
            return .replied;
        }
        if (eq(u8, m, "list")) {
            try d.writeProcs(js, null);
            return .replied;
        }
        if (eq(u8, m, "sendLine")) {
            // pm2's sendLineToStdin, with its error messages.
            const id_text = req.str("pm_id") orelse return d.fail("pm_id or line field missing", .{});
            const line = req.str("line") orelse return d.fail("pm_id or line field missing", .{});
            if (line.len == 0) return d.fail("pm_id or line field missing", .{});
            const id = std.fmt.parseInt(u32, id_text, 10) catch return d.fail("Process with ID <{s}> unknown.", .{id_text});
            const p = d.byId(id) orelse return d.fail("Process with ID <{d}> unknown.", .{id});
            if (isCluster(p)) return d.fail("Cannot send line to processes in cluster mode", .{});
            if ((p.status != .online and p.status != .launching) or p.stdin_fd < 0) return d.fail("Process with ID <{d}> offline.", .{id});
            // Non-blocking, so an app that never reads its stdin cannot stall
            // the daemon; a line that does not fit in the pipe is refused.
            const n = c.write(p.stdin_fd, line.ptr, line.len);
            if (n < 0) {
                const e = sys.errno();
                if (e == .AGAIN) return d.fail("Process with ID <{d}> is not reading its stdin", .{id});
                return d.fail("Process with ID <{d}> closed its stdin", .{id});
            }
            if (@as(usize, @intCast(n)) < line.len) return d.fail("Process with ID <{d}> is not reading its stdin", .{id});
            try js.beginObject();
            try js.objectField("pm_id");
            try js.write(id);
            try js.objectField("line");
            try js.write(line);
            try js.endObject();
            return .replied;
        }
        if (eq(u8, m, "subscribe")) {
            conn.subscribed = true;
            try js.write(true);
            return .replied;
        }
        if (eq(u8, m, "kill")) {
            dlog("RTZ is being killed via kill method", .{});
            d.beginKill();
            return d.deferReply(conn, req, js, try d.allIds(req.a));
        }
        if (eq(u8, m, "save")) {
            try d.save();
            try js.write(d.home.dump);
            return .replied;
        }
        if (eq(u8, m, "reloadLogs")) {
            d.reloadLogs();
            try js.write(true);
            return .replied;
        }
        if (eq(u8, m, "reloadModuleConf")) {
            d.loadModuleConf();
            try js.write(d.rotator.enabled);
            return .replied;
        }
        if (d.killing) return d.fail("daemon is shutting down", .{});
        if (eq(u8, m, "start")) return d.doStart(req, js);
        if (eq(u8, m, "resurrect")) return d.doResurrect(req, js);

        const target = req.str("target") orelse return d.fail("missing target", .{});
        if (eq(u8, m, "scale")) return d.doScale(conn, req, js, target);
        const ids = try d.matchTarget(req.a, target);
        if (eq(u8, m, "describe")) {
            try d.writeProcs(js, ids);
            return .replied;
        }
        const watch_flag = if (req.params.get("watch")) |v| v == .bool and v.bool else false;
        if (eq(u8, m, "stop")) {
            for (ids) |id| if (d.byId(id)) |p| {
                // `stop --watch` also stops watching; a plain stop keeps the
                // watcher, so a change starts the app again, as in pm2.
                if (watch_flag) {
                    p.cfg.watch = false;
                    d.disableWatch(p);
                }
                p.after_stop = .none;
                d.stopProc(p);
            };
            return d.deferReply(conn, req, js, ids);
        }
        if (eq(u8, m, "restart") or eq(u8, m, "reload")) {
            if (req.params.get("config")) |cfg| {
                for (ids) |id| if (d.byId(id)) |p| try d.setConfig(p, req.a, cfg);
            }
            // --update-env: the client's environment, filtered as the app's
            // was at start unless the client passes --filter-env.
            if (req.params.get("update_env")) |ue| if (ue == .object) {
                const filter = if (req.params.get("filter_env")) |f| (if (f == .null) null else f) else null;
                // Containers keep their declared variables only, as at start.
                for (ids) |id| if (d.byId(id)) |p| if (!app.isContainer(p.cfg)) try updateEnv(p, ue.object, filter orelse p.cfg.filter_env);
            };
            const rolling = eq(u8, m, "reload");
            for (ids) |id| if (d.byId(id)) |p| {
                if (watch_flag) p.cfg.watch = true;
                // A restart re-creates the watcher so new files and config apply.
                if (p.cfg.watch) d.enableWatch(p) else d.disableWatch(p);
                if (rolling and isCluster(p) and p.status == .online and p.pid > 0) {
                    // pm2's reload of cluster instances: one at a time, with
                    // the old process serving until the new one listens.
                    if (p.reload == .none and std.mem.findScalar(u32, d.reload_queue.items, id) == null)
                        try d.reload_queue.append(d.gpa, id);
                } else if (p.pid > 0) {
                    p.after_stop = .restart;
                    d.stopProc(p);
                } else {
                    p.after_stop = .none;
                    d.manualStart(p) catch {};
                }
            };
            d.pumpReload();
            return d.deferReply(conn, req, js, ids);
        }
        if (eq(u8, m, "delete")) {
            for (ids) |id| if (d.byId(id)) |p| {
                p.after_stop = .delete;
                d.stopProc(p);
                d.settleStopped(p);
            };
            return d.deferReply(conn, req, js, ids);
        }
        if (eq(u8, m, "reset")) {
            for (ids) |id| if (d.byId(id)) |p| {
                p.restart_time = 0;
                p.unstable_restarts = 0;
                p.created_at = sys.realtimeMs();
            };
            try d.writeProcs(js, ids);
            return .replied;
        }
        if (eq(u8, m, "flush")) {
            for (ids) |id| if (d.byId(id)) |p| d.flushLogs(p);
            try d.writeProcs(js, ids);
            return .replied;
        }
        if (eq(u8, m, "sendSignal")) {
            const name = req.str("signal") orelse return d.fail("missing signal", .{});
            const sig = sys.signalFromName(name) orelse return d.fail("unknown signal {s}", .{name});
            for (ids) |id| if (d.byId(id)) |p| {
                if (p.pid > 0) _ = c.kill(p.pid, sig);
            };
            try d.writeProcs(js, ids);
            return .replied;
        }
        return d.fail("unknown method {s}", .{m});
    }

    fn doStart(d: *Daemon, req: Req, js: *Stringify) !Outcome {
        const cfg = req.params.get("config") orelse return d.fail("missing config", .{});
        var n: u32 = 1;
        if (cfg == .object) if (cfg.object.get("instances")) |v| if (v == .integer and v.integer > 1) {
            n = @intCast(v.integer);
        };
        var ids: std.ArrayList(u32) = .empty;
        for (0..n) |_| {
            const p = try d.addProc(req.a, cfg);
            // autostart: false adds the app stopped.
            if (p.cfg.autostart) d.manualStart(p) catch |e| if (n == 1) return e;
            try ids.append(req.a, p.pm_id);
        }
        try d.writeProcs(js, ids.items);
        return .replied;
    }

    fn doResurrect(d: *Daemon, req: Req, js: *Stringify) !Outcome {
        const text = sys.readFileAlloc(req.a, d.home.dump, 64 * 1024 * 1024) catch
            return d.fail("No processes saved; file {s} doesn't exist", .{d.home.dump});
        const list = std.json.parseFromSliceLeaky(std.json.Value, req.a, text, .{}) catch
            return d.fail("{s} is not valid JSON", .{d.home.dump});
        if (list != .array) return d.fail("{s} is not a JSON array", .{d.home.dump});
        var ids: std.ArrayList(u32) = .empty;
        // Apps already running are skipped; every saved instance comes back.
        const before = d.procs.items.len;
        outer: for (list.array.items) |item| {
            if (item != .object) continue;
            const name = item.object.get("name") orelse continue;
            if (name != .string) continue;
            for (d.procs.items[0..before]) |p| if (std.mem.eql(u8, p.cfg.name, name.string)) continue :outer;
            const p = d.addProc(req.a, item) catch continue;
            if (p.cfg.autostart) d.manualStart(p) catch {};
            try ids.append(req.a, p.pm_id);
        }
        try d.writeProcs(js, ids.items);
        return .replied;
    }

    fn deferReply(d: *Daemon, conn: *Conn, req: Req, js: *Stringify, ids: []const u32) !Outcome {
        const pd: Pending = .{ .conn_id = conn.id, .req_id = req.id, .ids = try d.gpa.dupe(u32, ids) };
        if (d.pendingDone(pd)) {
            d.gpa.free(pd.ids);
            try d.writeProcs(js, ids);
            return .replied;
        }
        try d.pendings.append(d.gpa, pd);
        return .deferred;
    }

    fn pendingDone(d: *Daemon, pd: Pending) bool {
        for (pd.ids) |id| if (d.byId(id)) |p| {
            if (p.status == .stopping or p.after_stop != .none or p.reload != .none) return false;
            if (std.mem.findScalar(u32, d.reload_queue.items, id) != null) return false;
        };
        return true;
    }

    fn checkPendings(d: *Daemon) void {
        var i: usize = 0;
        while (i < d.pendings.items.len) {
            const pd = d.pendings.items[i];
            if (!d.pendingDone(pd)) {
                i += 1;
                continue;
            }
            _ = d.pendings.orderedRemove(i);
            defer d.gpa.free(pd.ids);
            const conn = d.findConn(pd.conn_id) orelse continue;
            var aw: std.Io.Writer.Allocating = .init(d.gpa);
            defer aw.deinit();
            aw.writer.print("{{\"id\":{d},\"result\":", .{pd.req_id}) catch continue;
            var js: Stringify = .{ .writer = &aw.writer };
            d.writeProcs(&js, pd.ids) catch continue;
            aw.writer.writeAll("}\n") catch continue;
            d.send(conn, aw.written());
        }
    }

    fn allIds(d: *Daemon, a: Allocator) ![]u32 {
        const ids = try a.alloc(u32, d.procs.items.len);
        for (d.procs.items, ids) |p, *id| id.* = p.pm_id;
        return ids;
    }

    /// Resolves a pm2 target: "all", a pm_id, an app name, or a namespace.
    fn matchTarget(d: *Daemon, a: Allocator, target: []const u8) ![]u32 {
        if (std.mem.eql(u8, target, "all")) return d.allIds(a);
        var ids: std.ArrayList(u32) = .empty;
        if (std.fmt.parseInt(u32, target, 10)) |id| {
            if (d.byId(id) != null) try ids.append(a, id);
        } else |_| {
            for (d.procs.items) |p| if (std.mem.eql(u8, p.cfg.name, target)) try ids.append(a, p.pm_id);
            if (ids.items.len == 0) {
                for (d.procs.items) |p| if (std.mem.eql(u8, p.cfg.namespace, target)) try ids.append(a, p.pm_id);
            }
        }
        if (ids.items.len == 0) return d.fail("Process or Namespace {s} not found", .{target});
        return ids.items;
    }

    fn flushLogs(d: *Daemon, p: *Proc) void {
        d.openLogs(p);
        for ([_]c.fd_t{ p.out_fd, p.err_fd, p.log_fd }) |fd| {
            if (fd >= 0) _ = c.ftruncate(fd, 0);
        }
    }

    // ---------------------------------------------------------- log rotation

    /// Applies module_conf.json, where `rtz set` and `rtz install` write.
    fn loadModuleConf(d: *Daemon) void {
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const root: ?std.json.Value = if (sys.readFileAlloc(a, d.home.module_conf, 1024 * 1024)) |text|
            std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch null
        else |_|
            null;
        const was = d.rotator.enabled;
        d.rotator.configure(root);
        if (d.rotator.enabled != was) dlog("[pm2-logrotate] {s}", .{if (d.rotator.enabled) "enabled" else "disabled"});
    }

    /// pm2-logrotate's two jobs: the size check also covers rtz.log (pm2.log
    /// in pm2), the scheduled rotation only app logs. A file shared by
    /// several processes (merge_logs, or out and err in one file) is rotated
    /// once.
    fn rotateLogs(d: *Daemon) void {
        const due = d.rotator.due() orelse return;
        var files: std.ArrayList([:0]const u8) = .empty;
        defer files.deinit(d.gpa);
        for (d.procs.items) |p| for ([_]?[:0]const u8{ p.out_path, p.err_path, p.log_path }) |path| {
            const f = path orelse continue;
            for (files.items) |seen| {
                if (std.mem.eql(u8, seen, f)) break;
            } else files.append(d.gpa, f) catch return;
        };
        for (files.items) |f| d.rotator.rotateFile(d.gpa, f, due.cron);
        if (due.worker) d.rotator.rotateFile(d.gpa, d.home.log_file, false);
    }

    fn save(d: *Daemon) !void {
        var aw: std.Io.Writer.Allocating = .init(d.gpa);
        defer aw.deinit();
        var js: Stringify = .{ .writer = &aw.writer, .options = .{ .whitespace = .indent_2 } };
        try js.beginArray();
        for (d.procs.items) |p| try js.write(p.cfg);
        try js.endArray();
        try sys.writeFileAtomic(d.gpa, d.home.dump, aw.written());
        dlog("Saved {d} processes to {s}", .{ d.procs.items.len, d.home.dump });
    }

    /// Writes processes in pm2's jlist shape: {pid, name, pm_id, monit, pm2_env}.
    fn writeProcs(d: *Daemon, js: *Stringify, ids: ?[]const u32) !void {
        try js.beginArray();
        for (d.procs.items) |p| {
            if (ids) |list| if (std.mem.findScalar(u32, list, p.pm_id) == null) continue;
            try writeProc(js, p);
        }
        try js.endArray();
    }
};

/// Merges `env` into the app's environment, as pm2's restartProcessId does.
fn updateEnv(p: *Proc, env: std.json.ObjectMap, filter: ?std.json.Value) !void {
    const a = p.arena.allocator();
    var it = env.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* != .string or !app.keepsEnvKey(filter, e.key_ptr.*)) continue;
        try p.cfg.env.map.put(a, try a.dupe(u8, e.key_ptr.*), try a.dupe(u8, e.value_ptr.string));
    }
}

fn writeProc(js: *Stringify, p: *Proc) !void {
    try js.beginObject();
    try js.objectField("pid");
    try js.write(p.pid);
    try js.objectField("name");
    try js.write(p.cfg.name);
    try js.objectField("pm_id");
    try js.write(p.pm_id);
    try js.objectField("monit");
    try js.beginObject();
    try js.objectField("memory");
    try js.write(p.memory);
    try js.objectField("cpu");
    try js.write(@round(p.cpu * 10) / 10);
    try js.endObject();

    try js.objectField("pm2_env");
    try js.beginObject();
    inline for (@typeInfo(AppConfig).@"struct".field_names) |f| {
        if (comptime std.mem.startsWith(u8, f, "pm_") and std.mem.endsWith(u8, f, "_path") and !std.mem.eql(u8, f, "pm_exec_path")) continue;
        try js.objectField(f);
        try js.write(@field(p.cfg, f));
    }
    try js.objectField("pm_out_log_path");
    try js.write(p.out_path);
    try js.objectField("pm_err_log_path");
    try js.write(p.err_path);
    try js.objectField("pm_log_path");
    try js.write(p.log_path);
    try js.objectField("pm_pid_path");
    try js.write(p.pid_path);
    try js.objectField("pm_id");
    try js.write(p.pm_id);
    try js.objectField("status");
    try js.write(@tagName(p.status));
    try js.objectField("watching");
    try js.write(p.watcher != null);
    try js.objectField(p.cfg.instance_var);
    try js.write(p.instance);
    try js.objectField("pm_uptime");
    try js.write(p.pm_uptime);
    try js.objectField("created_at");
    try js.write(p.created_at);
    try js.objectField("restart_time");
    try js.write(p.restart_time);
    try js.objectField("unstable_restarts");
    try js.write(p.unstable_restarts);
    try js.objectField("prev_restart_delay");
    try js.write(p.prev_restart_delay);
    try js.objectField("exit_code");
    try js.write(p.exit_code);
    if (app.isContainer(p.cfg)) {
        try js.objectField("container_id");
        try js.write(if (p.container_id_len > 0) p.container_id[0..p.container_id_len] else null);
    }
    try js.endObject();
    try js.endObject();
}

/// Signals an app's process group (pm2's treekill), or with treekill off
/// only its main process. SIGKILL also goes to the main process directly,
/// in case it left its group.
fn signalApp(p: *const Proc, pid: c.pid_t, sig: c.SIG) void {
    if (p.cfg.treekill and c.kill(-pid, sig) == 0 and sig != .KILL) return;
    _ = c.kill(pid, sig);
}

fn isCluster(p: *const Proc) bool {
    return std.mem.eql(u8, p.cfg.exec_mode, "cluster_mode");
}

/// Where a container sees ipc_dir, its socket and the preload.
const container_ipc_dir = "/rtz";
const container_ipc_path = container_ipc_dir ++ "/rtz.sock";
const container_preload = container_ipc_dir ++ "/rtz-cluster.js";

fn usesContainerIpc(p: *const Proc) bool {
    return app.isContainerNode(p.cfg) and (isCluster(p) or p.cfg.shutdown_with_message);
}

/// pm2's `-[0-9]+\.log$|\.log$` -> `-<id>.log` (and the same for .pid).
fn idSuffix(a: Allocator, path: []const u8, ext: []const u8, id: u32) ![:0]const u8 {
    if (!std.mem.endsWith(u8, path, ext)) return sys.dupeZ(a, path);
    var stem = path[0 .. path.len - ext.len];
    var i = stem.len;
    while (i > 0 and std.ascii.isDigit(stem[i - 1])) i -= 1;
    if (i < stem.len and i > 0 and stem[i - 1] == '-') stem = stem[0 .. i - 1];
    return a.printSentinel("{s}-{d}{s}", .{ stem, id, ext }, 0);
}

test idSuffix {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("/l/web-out-3.log", try idSuffix(a, "/l/web-out.log", ".log", 3));
    try std.testing.expectEqualStrings("/l/app-3.pid", try idSuffix(a, "/l/app-0.pid", ".pid", 3));
    try std.testing.expectEqualStrings("/dev/null", try idSuffix(a, "/dev/null", ".log", 3));
}

/// Runs the daemon in the foreground until it is killed. The client starts it
/// detached, with stdout and stderr appended to RTZ_HOME/rtz.log.
pub fn run(gpa: Allocator, home: paths.Home) !void {
    var d: Daemon = .{ .gpa = gpa, .home = home, .rotator = .init(gpa), .started_at = sys.realtimeMs() };
    try d.setup();
    dlog("===============================================================================", .{});
    dlog("--- New RTZ Daemon started (pid {d}, home {s})", .{ c.getpid(), home.root });
    defer d.teardown();
    try d.loop();
}

// libproc's PROC_PIDTASKINFO (sys/proc_info.h); std.c does not declare it.
const proc_pidtaskinfo = 4;
const ProcTaskInfo = extern struct {
    virtual_size: u64,
    resident_size: u64,
    total_user: u64,
    total_system: u64,
    threads_user: u64,
    threads_system: u64,
    policy: i32,
    faults: i32,
    pageins: i32,
    cow_faults: i32,
    messages_sent: i32,
    messages_received: i32,
    syscalls_mach: i32,
    syscalls_unix: i32,
    csw: i32,
    threadnum: i32,
    numrunning: i32,
    priority: i32,
};
extern "c" fn setgroups(size: if (builtin.os.tag == .linux) usize else c_int, list: ?[*]const c.gid_t) c_int;
extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: *anyopaque, buffersize: c_int) c_int;
