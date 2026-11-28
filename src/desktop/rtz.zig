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
        const req = try std.fmt.allocPrint(a, "{{\"id\":{d},\"method\":\"{s}\",\"params\":{{}}}}\n", .{ d.next_id, method });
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
        std.fmt.bufPrint(buf, "{d}b", .{bytes})
    else if (bytes < 1024 * 1024)
        std.fmt.bufPrint(buf, "{d:.1}kb", .{f / 1024})
    else if (bytes < 1024 * 1024 * 1024)
        std.fmt.bufPrint(buf, "{d:.1}mb", .{f / (1024 * 1024)})
    else
        std.fmt.bufPrint(buf, "{d:.1}gb", .{f / (1024 * 1024 * 1024)})) catch "?";
}

/// pm2's uptime column: "12s", "5m", "3h", "2D".
pub fn formatUptime(buf: []u8, ms: i64) []const u8 {
    const s = @divTrunc(@max(ms, 0), 1000);
    return (if (s < 60)
        std.fmt.bufPrint(buf, "{d}s", .{s})
    else if (s < 3600)
        std.fmt.bufPrint(buf, "{d}m", .{@divTrunc(s, 60)})
    else if (s < 86400)
        std.fmt.bufPrint(buf, "{d}h", .{@divTrunc(s, 3600)})
    else
        std.fmt.bufPrint(buf, "{d}D", .{@divTrunc(s, 86400)})) catch "?";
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
