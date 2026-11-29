//! The app's side of rtz: the process list read from the daemon's socket
//! (the same JSON-lines protocol the CLI uses), commands run through the
//! `rtz` CLI bundled next to the app, and the tails of the apps' log files.
const std = @import("std");
const c = std.c;
const sys = @import("lib").sys;

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// One entry of the daemon's `list` reply (pm2's jlist shape), flattened.
pub const Proc = struct {
    id: i64,
    name: []const u8,
    namespace: []const u8 = "default",
    status: []const u8,
    pid: i64 = 0,
    cpu: f64 = 0,
    memory: u64 = 0,
    restarts: i64 = 0,
    unstable_restarts: i64 = 0,
    /// Wall-clock milliseconds the current run started.
    uptime_since: i64 = 0,
    created_at: i64 = 0,
    script: []const u8 = "",
    interpreter: []const u8 = "",
    cwd: []const u8 = "",
    exec_mode: []const u8 = "fork_mode",
    watching: bool = false,
    autorestart: bool = true,
    out_log: []const u8 = "",
    err_log: []const u8 = "",
};

/// A connection to `$RTZ_HOME/rtz.sock`, opened again whenever it drops.
pub const Daemon = struct {
    gpa: Allocator,
    sock: [:0]const u8,
    fd: c.fd_t = -1,
    next_id: i64 = 1,
    buf: std.ArrayList(u8) = .empty,
    /// From the last `ping`: the daemon's pid, 0 while none answers.
    pid: i64 = 0,

    pub fn deinit(d: *Daemon) void {
        d.disconnect();
        d.buf.deinit(d.gpa);
    }

    fn disconnect(d: *Daemon) void {
        sys.close(d.fd);
        d.fd = -1;
        d.pid = 0;
        d.buf.clearRetainingCapacity();
    }

    /// The process list, or null when no daemon answers. Never starts one.
    pub fn list(d: *Daemon, a: Allocator) ?[]Proc {
        if (d.fd < 0) {
            d.fd = (sys.connectUnix(d.sock) catch null) orelse return null;
            // A daemon that stops answering must not hang the window.
            const tv: c.timeval = .{ .sec = 1, .usec = 0 };
            _ = c.setsockopt(d.fd, c.SOL.SOCKET, c.SO.RCVTIMEO, @ptrCast(&tv), @sizeOf(c.timeval));
            const pong = d.call(a, "ping") catch return d.lost();
            d.pid = int(pong, "pid");
        }
        const res = d.call(a, "list") catch return d.lost();
        return parseList(a, res) catch d.lost();
    }

    fn lost(d: *Daemon) ?[]Proc {
        d.disconnect();
        return null;
    }

    fn call(d: *Daemon, a: Allocator, method: []const u8) !Value {
        const req = try a.print("{{\"id\":{d},\"method\":\"{s}\",\"params\":{{}}}}\n", .{ d.next_id, method });
        d.next_id += 1;
        sys.writeAll(d.fd, req);
        while (true) {
            const line = try d.readLine(a);
            const v = try std.json.parseFromSliceLeaky(Value, a, line, .{});
            if (v != .object or v.object.get("event") != null) continue;
            if (v.object.get("error") != null) return error.DaemonError;
            return v.object.get("result") orelse .null;
        }
    }

    fn readLine(d: *Daemon, a: Allocator) ![]const u8 {
        while (true) {
            if (std.mem.findScalar(u8, d.buf.items, '\n')) |nl| {
                const line = try a.dupe(u8, d.buf.items[0..nl]);
                const rest = d.buf.items.len - nl - 1;
                std.mem.copyForwards(u8, d.buf.items, d.buf.items[nl + 1 ..]);
                d.buf.shrinkRetainingCapacity(rest);
                return line;
            }
            var tmp: [65536]u8 = undefined;
            const n = c.read(d.fd, &tmp, tmp.len);
            if (n < 0 and sys.errno() == .INTR) continue;
            if (n <= 0) return error.DaemonGone;
            try d.buf.appendSlice(d.gpa, tmp[0..@intCast(n)]);
        }
    }
};

pub fn parseList(a: Allocator, v: Value) ![]Proc {
    if (v != .array) return error.BadReply;
    const out = try a.alloc(Proc, v.array.items.len);
    for (v.array.items, out) |item, *p| {
        const env = field(item, "pm2_env");
        const monit = field(item, "monit");
        p.* = .{
            .id = int(item, "pm_id"),
            .name = str(item, "name"),
            .namespace = str(env, "namespace"),
            .status = str(env, "status"),
            .pid = int(item, "pid"),
            .cpu = float(monit, "cpu"),
            .memory = @intCast(@max(int(monit, "memory"), 0)),
            .restarts = int(env, "restart_time"),
            .unstable_restarts = int(env, "unstable_restarts"),
            .uptime_since = int(env, "pm_uptime"),
            .created_at = int(env, "created_at"),
            .script = str(env, "pm_exec_path"),
            .interpreter = str(env, "exec_interpreter"),
            .cwd = str(env, "pm_cwd"),
            .exec_mode = str(env, "exec_mode"),
            .watching = boolean(env, "watching"),
            .autorestart = boolean(env, "autorestart"),
            .out_log = str(env, "pm_out_log_path"),
            .err_log = str(env, "pm_err_log_path"),
        };
    }
    return out;
}

fn field(v: Value, key: []const u8) Value {
    return if (v == .object) v.object.get(key) orelse .null else .null;
}

fn str(v: Value, key: []const u8) []const u8 {
    const f = field(v, key);
    return if (f == .string) f.string else "";
}

fn int(v: Value, key: []const u8) i64 {
    return switch (field(v, key)) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => 0,
    };
}

fn float(v: Value, key: []const u8) f64 {
    return switch (field(v, key)) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => 0,
    };
}

fn boolean(v: Value, key: []const u8) bool {
    const f = field(v, key);
    return f == .bool and f.bool;
}

/// A running `rtz` command: its pid and the read end of its stdout+stderr.
pub const Child = struct { pid: c.pid_t, fd: c.fd_t };

/// Runs `exe args...` in `cwd` with stdout and stderr on one pipe.
pub fn spawn(a: Allocator, exe: []const u8, args: []const []const u8, cwd: []const u8) !Child {
    const all = try a.alloc([]const u8, args.len + 1);
    all[0] = exe;
    @memcpy(all[1..], args);
    const argv = try sys.toArgv(a, all);
    const dir = try sys.dupeZ(a, cwd);
    var p: [2]c.fd_t = undefined;
    try sys.pipe(&p, false);
    const pid = c.fork();
    if (pid < 0) {
        sys.close(p[0]);
        sys.close(p[1]);
        return error.SysCall;
    }
    if (pid == 0) {
        const devnull = c.open("/dev/null", .{ .ACCMODE = .RDONLY });
        _ = c.dup2(devnull, 0);
        _ = c.dup2(p[1], 1);
        _ = c.dup2(p[1], 2);
        _ = c.chdir(dir.ptr);
        _ = c.execve(argv[0].?, argv, @ptrCast(sys.environ));
        c._exit(127);
    }
    sys.close(p[1]);
    sys.setNonBlocking(p[0]);
    return .{ .pid = pid, .fd = p[0] };
}

/// Reaps a child whose output reached end of file; its exit code, or 128.
pub fn wait(pid: c.pid_t) u8 {
    var st: c_int = 0;
    while (c.waitpid(pid, &st, 0) < 0 and sys.errno() == .INTR) {}
    const s: u32 = @bitCast(st);
    return if (c.W.IFEXITED(s)) c.W.EXITSTATUS(s) else 128;
}

/// The last `max_lines` lines of the file (reading at most its last 64 KiB),
/// or "" when it can't be read.
pub fn tail(a: Allocator, path: []const u8, max_lines: usize) []const u8 {
    if (path.len == 0) return "";
    const z = sys.dupeZ(a, path) catch return "";
    const fd = c.open(z.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return "";
    defer sys.close(fd);
    const end = c.lseek(fd, 0, c.SEEK.END);
    if (end < 0) return "";
    const window: c.off_t = 64 * 1024;
    const start = @max(end - window, 0);
    const len: usize = @intCast(end - start);
    const buf = a.alloc(u8, len) catch return "";
    const n = c.pread(fd, buf.ptr, len, start);
    if (n <= 0) return "";
    return lastLines(buf[0..@intCast(n)], max_lines);
}

/// The last `max_lines` lines of `text`, without its final newline.
pub fn lastLines(text: []const u8, max_lines: usize) []const u8 {
    const body = std.mem.trimEnd(u8, text, "\n");
    var i = body.len;
    var lines: usize = 0;
    while (i > 0) : (i -= 1) {
        if (body[i - 1] == '\n') {
            lines += 1;
            if (lines == max_lines) break;
        }
    }
    return body[i..];
}

/// pm2's memory column: "0b", "512kb", "42.1mb", "1.2gb".
pub fn formatMemory(buf: []u8, bytes: u64) []const u8 {
    const f: f64 = @floatFromInt(bytes);
    return (if (bytes < 1024)
        std.mem.print(buf, "{d}b", .{bytes})
    else if (bytes < 1024 * 1024)
        std.mem.print(buf, "{d:.1}kb", .{f / 1024})
    else if (bytes < 1024 * 1024 * 1024)
        std.mem.print(buf, "{d:.1}mb", .{f / (1024 * 1024)})
    else
        std.mem.print(buf, "{d:.1}gb", .{f / (1024 * 1024 * 1024)})) catch "?";
}

/// pm2's uptime column: "12s", "5m", "3h", "2D".
pub fn formatUptime(buf: []u8, ms: i64) []const u8 {
    const s = @divTrunc(@max(ms, 0), 1000);
    return (if (s < 60)
        std.mem.print(buf, "{d}s", .{s})
    else if (s < 3600)
        std.mem.print(buf, "{d}m", .{@divTrunc(s, 60)})
    else if (s < 86400)
        std.mem.print(buf, "{d}h", .{@divTrunc(s, 3600)})
    else
        std.mem.print(buf, "{d}D", .{@divTrunc(s, 86400)})) catch "?";
}

test lastLines {
    try std.testing.expectEqualStrings("b\nc", lastLines("a\nb\nc\n", 2));
    try std.testing.expectEqualStrings("a\nb\nc", lastLines("a\nb\nc", 5));
    try std.testing.expectEqualStrings("", lastLines("", 3));
}

test formatMemory {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("1023b", formatMemory(&buf, 1023));
    try std.testing.expectEqualStrings("1.5kb", formatMemory(&buf, 1536));
    try std.testing.expectEqualStrings("42.0mb", formatMemory(&buf, 42 * 1024 * 1024));
}

test formatUptime {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("59s", formatUptime(&buf, 59_999));
    try std.testing.expectEqualStrings("1m", formatUptime(&buf, 60_000));
    try std.testing.expectEqualStrings("2D", formatUptime(&buf, 2 * 86_400_000 + 5));
}

test "parseList flattens the daemon's jlist entries" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try std.json.parseFromSliceLeaky(Value, a,
        \\[{"pm_id":3,"name":"api","pid":4242,"monit":{"cpu":12,"memory":1048576.0},
        \\  "pm2_env":{"namespace":"web","status":"online","restart_time":2,"unstable_restarts":1,
        \\   "pm_uptime":1.8e12,"created_at":1700000000000,"pm_exec_path":"/srv/api.js","exec_interpreter":"node",
        \\   "pm_cwd":"/srv","exec_mode":"cluster_mode","watching":true,"autorestart":false,
        \\   "pm_out_log_path":"/l/out","pm_err_log_path":"/l/err"}},
        \\ {"pm_id":4,"name":"bare","monit":{"memory":-5},"pm2_env":"not an object"}]
    , .{});
    const ps = try parseList(a, v);
    try std.testing.expectEqual(@as(usize, 2), ps.len);
    const p = ps[0];
    try std.testing.expectEqual(@as(i64, 3), p.id);
    try std.testing.expectEqualStrings("web", p.namespace);
    try std.testing.expectEqualStrings("online", p.status);
    try std.testing.expectEqual(@as(f64, 12), p.cpu);
    try std.testing.expectEqual(@as(u64, 1 << 20), p.memory);
    try std.testing.expectEqual(@as(i64, 1_800_000_000_000), p.uptime_since);
    try std.testing.expectEqualStrings("cluster_mode", p.exec_mode);
    try std.testing.expect(p.watching and !p.autorestart);
    try std.testing.expectEqualStrings("/l/err", p.err_log);
    // Missing or mistyped fields read as empty, zero or false; memory never goes negative.
    const b = ps[1];
    try std.testing.expectEqualStrings("", b.status);
    try std.testing.expectEqual(@as(u64, 0), b.memory);
    try std.testing.expect(!b.autorestart);
    try std.testing.expectError(error.BadReply, parseList(a, .{ .object = .empty }));
}

/// A stand-in daemon: accepts one client, sends `replies`, and waits for it to hang up.
fn fakeDaemon(listen_fd: c.fd_t, replies: []const u8) void {
    var fd: c.fd_t = -1;
    while (fd < 0) : (sys.sleepMs(5)) fd = c.accept(listen_fd, null, null);
    defer sys.close(fd);
    sys.writeAll(fd, replies);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = c.read(fd, &buf, buf.len);
        if (n == 0 or (n < 0 and sys.errno() != .AGAIN)) return;
        if (n < 0) sys.sleepMs(5);
    }
}

test "Daemon.list pings once, skips events and reconnects after an error" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sock = try a.printSentinel("/tmp/rtz-desktop-{d}.sock", .{c.getpid()}, 0);
    _ = c.unlink(sock.ptr);
    const listen_fd = try sys.listenUnix(sock);
    var d: Daemon = .{ .gpa = std.testing.allocator, .sock = sock };
    defer d.deinit();
    // Event lines come between replies; both replies arrive in one read.
    const server = try std.Thread.spawn(.{}, fakeDaemon, .{
        listen_fd,
        \\{"event":"process:event","data":{}}
        \\{"id":1,"result":{"pid":4242}}
        \\{"id":2,"result":[{"pm_id":0,"name":"web","pm2_env":{"status":"online"}}]}
        \\{"id":3,"error":{"message":"boom"}}
        \\
    });
    const ps = d.list(a).?;
    try std.testing.expectEqual(@as(i64, 4242), d.pid);
    try std.testing.expectEqualStrings("web", ps[0].name);
    try std.testing.expectEqual(@as(i64, 3), d.next_id);
    // An error reply drops the connection and forgets the daemon's pid.
    try std.testing.expect(d.list(a) == null);
    try std.testing.expectEqual(@as(c.fd_t, -1), d.fd);
    try std.testing.expectEqual(@as(i64, 0), d.pid);
    server.join();
    // With no daemon listening, list answers null without blocking.
    sys.close(listen_fd);
    _ = c.unlink(sock.ptr);
    try std.testing.expect(d.list(a) == null);
}

test "spawn runs in cwd with stdin closed, and tail reads the last lines" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmpl = "/tmp/rtz-desktop-XXXXXX".*;
    const dir = std.mem.span(mkdtemp(&tmpl) orelse return error.SkipZigTest);
    defer _ = sys.captureOutput(a, &.{ "/bin/rm", "-rf", dir }) catch {};
    try sys.writeFileAtomic(a, try a.print("{s}/marker", .{dir}), "here\n");

    const child = try spawn(a, "/bin/sh", &.{ "-c", "cat marker; cat; echo err >&2; exit 3" }, dir);
    var out: std.ArrayList(u8) = .empty;
    var buf: [256]u8 = undefined;
    while (true) {
        const n = c.read(child.fd, &buf, buf.len);
        if (n > 0) try out.appendSlice(a, buf[0..@intCast(n)]) else if (n == 0) break else sys.sleepMs(5);
    }
    sys.close(child.fd);
    try std.testing.expectEqual(@as(u8, 3), wait(child.pid));
    try std.testing.expectEqualStrings("here\nerr\n", out.items);
    const killed = try spawn(a, "/bin/sh", &.{ "-c", "kill -9 $$" }, dir);
    sys.close(killed.fd);
    try std.testing.expectEqual(@as(u8, 128), wait(killed.pid));

    // 70 KiB of numbered lines: the tail comes from the last 64 KiB only.
    var log: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (log.items.len < 70 * 1024) : (i += 1) try log.print(a, "line {d}\n", .{i});
    const path = try a.print("{s}/out.log", .{dir});
    try sys.writeFileAtomic(a, path, log.items);
    try std.testing.expectEqualStrings(try a.print("line {d}\nline {d}", .{ i - 2, i - 1 }), tail(a, path, 2));
    try std.testing.expectEqualStrings("", tail(a, try a.print("{s}/missing", .{dir}), 2));
    try std.testing.expectEqualStrings("", tail(a, "", 2));
}

extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
