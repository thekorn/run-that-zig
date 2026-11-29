//! The `rtz` command line: pm2's process-management commands and options,
//! driving the daemon over RTZ_HOME/rtz.sock (started on first use).
const std = @import("std");
const c = std.c;
const lib = @import("lib");
const sys = lib.sys;
const app = lib.app;
const paths = lib.paths;
const config = lib.config;
const daemon = lib.daemon;
const timefmt = lib.timefmt;
const dashboard = @import("monit.zig");
const modconf = lib.modconf;
const logrotate = lib.logrotate;
const startup = lib.startup;
const serve = @import("serve.zig");
const sysmetrics = @import("sysmetrics.zig");
const regex = @import("regex.zig");
const deploy = @import("deploy.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

pub const Failed = error{Reported};

pub fn printErr(comptime fmt: []const u8, args: anytype) Failed {
    var buf: [2048]u8 = undefined;
    sys.writeAll(2, std.mem.print(&buf, "{s}" ++ fmt ++ "\n", .{sys.tag(.err)} ++ args) catch "[RTZ][ERROR]\n");
    return error.Reported;
}

// ------------------------------------------------------------------ client

pub const Client = struct {
    a: Allocator,
    fd: c.fd_t,
    next_id: i64 = 1,
    buf: std.ArrayList(u8) = .empty,
    /// Where requests and parsed replies go, when not `a`: a long-running
    /// client such as monit resets it instead of growing forever.
    msg_a: ?Allocator = null,

    pub fn call(cl: *Client, method: []const u8, params: anytype) !Value {
        var aw: std.Io.Writer.Allocating = .init(cl.msg_a orelse cl.a);
        try aw.writer.print("{{\"id\":{d},\"method\":\"{s}\",\"params\":", .{ cl.next_id, method });
        try std.json.Stringify.value(params, .{}, &aw.writer);
        try aw.writer.writeAll("}\n");
        cl.next_id += 1;
        sys.writeAll(cl.fd, aw.written());
        while (true) {
            const reply = try cl.readMessage() orelse return printErr("daemon closed the connection", .{});
            if (reply != .object) continue;
            if (reply.object.get("event") != null) continue;
            if (reply.object.get("error")) |e| return printErr("{s}", .{if (e == .string) e.string else "unknown error"});
            return reply.object.get("result") orelse .null;
        }
    }

    pub fn readMessage(cl: *Client) !?Value {
        while (true) {
            if (std.mem.findScalar(u8, cl.buf.items, '\n')) |nl| {
                const ma = cl.msg_a orelse cl.a;
                const line = try ma.dupe(u8, cl.buf.items[0..nl]);
                std.mem.copyForwards(u8, cl.buf.items, cl.buf.items[nl + 1 ..]);
                cl.buf.shrinkRetainingCapacity(cl.buf.items.len - nl - 1);
                return try std.json.parseFromSliceLeaky(Value, ma, line, .{});
            }
            var tmp: [65536]u8 = undefined;
            const n = c.read(cl.fd, &tmp, tmp.len);
            if (n < 0 and sys.errno() == .INTR) continue;
            if (n <= 0) return null;
            try cl.buf.appendSlice(cl.a, tmp[0..@intCast(n)]);
        }
    }
};

pub fn connect(a: Allocator, home: paths.Home, autostart: bool) !?Client {
    if (try sys.connectUnix(home.sock)) |fd| return .{ .a = a, .fd = fd };
    if (!autostart) return null;
    if (opts.no_daemon) {
        msg("rtz launched in no-daemon mode", .{});
    } else msg("Spawning RTZ daemon with rtz_home={s}", .{home.root});
    try spawnDaemon(a, home, !opts.no_daemon);
    var tries: usize = 0;
    while (tries < 100) : (tries += 1) {
        if (try sys.connectUnix(home.sock)) |fd| {
            if (!opts.no_daemon) msg("RTZ Successfully daemonized", .{});
            return .{ .a = a, .fd = fd };
        }
        sys.sleepMs(50);
    }
    return printErr("daemon did not start; see {s}", .{home.log_file});
}

/// Double-forks a detached `rtz __daemon` with output appended to rtz.log.
/// Without `detach` (--no-daemon) the daemon stays this process's child, in
/// its process group, so Ctrl-C stops it with the client.
fn spawnDaemon(a: Allocator, home: paths.Home, detach: bool) !void {
    try sys.mkdirP(a, home.root);
    var exe_buf: [4096]u8 = undefined;
    const argv = try sys.toArgv(a, &.{ try sys.selfExe(&exe_buf), "__daemon" });
    const log_fd = sys.openAppend(home.log_file);
    const devnull = c.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true });
    const root = try sys.dupeZ(a, home.root);
    const pid = c.fork();
    if (pid < 0) return error.SysCall;
    if (pid == 0) {
        if (detach) {
            _ = c.setsid();
            if (c.fork() != 0) c._exit(0);
        }
        _ = c.dup2(devnull, 0);
        _ = c.dup2(log_fd, 1);
        _ = c.dup2(log_fd, 2);
        _ = c.chdir(root.ptr);
        _ = c.execve(argv[0].?, argv, @ptrCast(sys.environ));
        c._exit(127);
    }
    if (detach) _ = c.waitpid(pid, null, 0);
    sys.close(log_fd);
    sys.close(devnull);
}

// ---------------------------------------------------------------- options

/// Options that apply to the whole invocation rather than one command.
var opts: struct {
    no_daemon: bool = false,
    attach: bool = false,
    sort: ?[]const u8 = null,
    mini: bool = false,
    /// pm_ids a command acted on, for --attach.
    acted: [256]i64 = undefined,
    n_acted: usize = 0,

    fn act(o: *@This(), id: i64) void {
        if (o.n_acted < o.acted.len) {
            o.acted[o.n_acted] = id;
            o.n_acted += 1;
        }
    }
} = .{};

/// `optional` is a flag that also takes an inline value: `--watch=src,lib`.
/// optional takes a value only as --opt=value; optional_next also takes the
/// next argument unless it is an option, as commander's `[value]` does.
const Kind = enum { string, flag, negate, optional, optional_next };
const Spec = struct { long: []const u8, short: ?u8 = null, key: []const u8, kind: Kind = .string };

/// pm2 CLI options, mapped to ecosystem keys.
const specs = [_]Spec{
    .{ .long = "name", .short = 'n', .key = "name" },
    .{ .long = "namespace", .key = "namespace" },
    .{ .long = "interpreter", .key = "interpreter" },
    .{ .long = "interpreter-args", .key = "node_args" },
    .{ .long = "node-args", .key = "node_args" },
    .{ .long = "cwd", .key = "cwd" },
    .{ .long = "max-restarts", .key = "max_restarts" },
    .{ .long = "min-uptime", .key = "min_uptime" },
    .{ .long = "restart-delay", .key = "restart_delay" },
    .{ .long = "exp-backoff-restart-delay", .key = "exp_backoff_restart_delay" },
    .{ .long = "kill-timeout", .short = 'k', .key = "kill_timeout" },
    .{ .long = "max-memory-restart", .key = "max_memory_restart" },
    .{ .long = "stop-exit-codes", .key = "stop_exit_codes" },
    .{ .long = "log-date-format", .key = "log_date_format" },
    .{ .long = "output", .short = 'o', .key = "out_file" },
    .{ .long = "error", .short = 'e', .key = "error_file" },
    .{ .long = "log", .short = 'l', .key = "log_file", .kind = .optional_next },
    .{ .long = "pid", .short = 'p', .key = "pid_file" },
    .{ .long = "instances", .short = 'i', .key = "instances" },
    .{ .long = "time", .key = "time", .kind = .flag },
    .{ .long = "merge-logs", .key = "merge_logs", .kind = .flag },
    .{ .long = "disable-logs", .key = "disable_logs", .kind = .flag },
    .{ .long = "watch", .key = "watch", .kind = .optional },
    .{ .long = "ext", .key = "ext" },
    .{ .long = "ignore-watch", .key = "ignore_watch" },
    .{ .long = "watch-delay", .key = "watch_delay" },
    .{ .long = "no-autorestart", .key = "autorestart", .kind = .negate },
    .{ .long = "wait-ready", .key = "wait_ready", .kind = .flag },
    .{ .long = "listen-timeout", .key = "listen_timeout" },
    .{ .long = "instance-var", .key = "instance_var" },
    .{ .long = "cron", .short = 'c', .key = "cron_restart" },
    .{ .long = "cron-restart", .key = "cron_restart" },
    .{ .long = "log-type", .key = "log_type" },
    .{ .long = "port", .key = "port" },
    .{ .long = "filter-env", .key = "filter_env", .kind = .optional_next },
    .{ .long = "no-autostart", .key = "autostart", .kind = .negate },
    .{ .long = "no-treekill", .key = "treekill", .kind = .negate },
    .{ .long = "uid", .key = "uid" },
    .{ .long = "gid", .key = "gid" },
    .{ .long = "execute-command", .short = 'x', .key = "execute_command", .kind = .flag },
    .{ .long = "shutdown-with-message", .key = "shutdown_with_message", .kind = .flag },
    .{ .long = "runtime", .key = "runtime" },
    .{ .long = "image", .key = "image" },
    // Options of rtz itself rather than of an app.
    .{ .long = "env", .key = "@env" },
    .{ .long = "user", .short = 'u', .key = "@user" },
    .{ .long = "hp", .key = "@hp" },
    .{ .long = "service-name", .key = "@service_name" },
    .{ .long = "wait-ip", .key = "@wait_ip", .kind = .flag },
    .{ .long = "only", .key = "@only" },
    .{ .long = "lines", .key = "@lines" },
    .{ .long = "force", .short = 'f', .key = "@force", .kind = .flag },
    .{ .long = "update-env", .short = 'a', .key = "@update_env", .kind = .flag },
    .{ .long = "write", .short = 'w', .key = "@write", .kind = .flag },
    .{ .long = "attach", .key = "@attach", .kind = .flag },
    .{ .long = "no-daemon", .key = "@no_daemon", .kind = .flag },
    .{ .long = "sort", .key = "@sort" },
    .{ .long = "mini-list", .short = 'm', .key = "@mini", .kind = .flag },
    .{ .long = "no-color", .key = "@no_color", .kind = .flag },
    .{ .long = "tree", .short = 't', .key = "@tree", .kind = .flag },
    // rtz serve
    .{ .long = "spa", .key = "@spa", .kind = .flag },
    .{ .long = "ftp", .key = "@ftp", .kind = .flag },
    .{ .long = "basic-auth-username", .key = "@basic_auth_username" },
    .{ .long = "basic-auth-password", .key = "@basic_auth_password" },
    .{ .long = "monitor", .key = "@noop", .kind = .optional_next },
    // pm2 options for Node.js and PM2+ features rtz does not have; accepted
    // so pm2 command lines keep working.
    .{ .long = "parallel", .key = "@noop" },
    .{ .long = "source-map-support", .key = "@noop", .kind = .flag },
    .{ .long = "disable-source-map-support", .key = "@noop", .kind = .flag },
    .{ .long = "no-vizion", .key = "@noop", .kind = .flag },
    .{ .long = "no-pmx", .key = "@noop", .kind = .flag },
    .{ .long = "no-automation", .key = "@noop", .kind = .flag },
    .{ .long = "trace", .key = "@noop", .kind = .flag },
    .{ .long = "disable-trace", .key = "@noop", .kind = .flag },
    .{ .long = "v8", .key = "@noop", .kind = .flag },
    .{ .long = "event-loop-inspector", .key = "@noop", .kind = .flag },
    .{ .long = "deep-monitoring", .key = "@noop", .kind = .flag },
    .{ .long = "raw", .key = "@raw", .kind = .flag },
    .{ .long = "nostream", .key = "@nostream", .kind = .flag },
    .{ .long = "json", .key = "@json", .kind = .flag },
    .{ .long = "format", .key = "@format", .kind = .flag },
    .{ .long = "timestamp", .key = "@timestamp", .kind = .optional_next },
    .{ .long = "highlight", .key = "@highlight", .kind = .optional_next },
    .{ .long = "out", .key = "@out", .kind = .flag },
    .{ .long = "err", .key = "@err", .kind = .flag },
    .{ .long = "silent", .short = 's', .key = "@silent", .kind = .flag },
};

const Parsed = struct {
    positional: std.ArrayList([]const u8) = .empty,
    /// Everything after `--`: the script's arguments.
    script_args: ?[]const []const u8 = null,
    /// App options under ecosystem keys; rtz options under "@" keys.
    opts: ObjectMap = .empty,

    fn has(p: Parsed, key: []const u8) bool {
        const v = p.opts.get(key) orelse return false;
        return v != .bool or v.bool;
    }
    fn str(p: Parsed, key: []const u8) ?[]const u8 {
        const v = p.opts.get(key) orelse return null;
        return if (v == .string) v.string else null;
    }
};

fn parseArgs(a: Allocator, args: []const []const u8) !Parsed {
    var p: Parsed = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--")) {
            p.script_args = args[i + 1 ..];
            break;
        }
        // Negative numbers are values, as in `rtz scale web -1`.
        if (arg.len < 2 or arg[0] != '-' or (std.fmt.parseInt(i64, arg, 10) catch null) != null) {
            try p.positional.append(a, arg);
            continue;
        }
        var name = arg[1..];
        var inline_val: ?[]const u8 = null;
        var spec: ?Spec = null;
        if (arg[1] == '-') {
            name = arg[2..];
            if (std.mem.findScalar(u8, name, '=')) |eq| {
                inline_val = name[eq + 1 ..];
                name = name[0..eq];
            }
            for (specs) |s| if (std.mem.eql(u8, s.long, name)) {
                spec = s;
            };
        } else if (arg.len == 2) {
            for (specs) |s| if (s.short == arg[1]) {
                spec = s;
            };
        }
        const s = spec orelse return printErr("unknown option '{s}'", .{arg});
        switch (s.kind) {
            .flag => try p.opts.put(a, s.key, .{ .bool = true }),
            .negate => try p.opts.put(a, s.key, .{ .bool = false }),
            .optional => try p.opts.put(a, s.key, if (inline_val) |v| .{ .string = v } else .{ .bool = true }),
            .optional_next => if (inline_val) |v| {
                try p.opts.put(a, s.key, .{ .string = v });
            } else if (i + 1 < args.len and args[i + 1].len > 0 and args[i + 1][0] != '-') {
                i += 1;
                try p.opts.put(a, s.key, .{ .string = args[i] });
            } else try p.opts.put(a, s.key, .{ .bool = true }),
            .string => {
                const val = inline_val orelse blk: {
                    i += 1;
                    if (i >= args.len) return printErr("option '{s}' argument missing", .{arg});
                    break :blk args[i];
                };
                try p.opts.put(a, s.key, .{ .string = val });
            },
        }
    }
    // On the command line pm2 reads --watch-delay in seconds unless it ends in "ms".
    if (p.str("watch_delay")) |wd| {
        const ms: u64 = if (std.mem.endsWith(u8, wd, "ms"))
            std.fmt.parseInt(u64, wd[0 .. wd.len - 2], 10) catch return printErr("invalid --watch-delay {s}", .{wd})
        else
            @intFromFloat(1000 * (std.fmt.parseFloat(f64, wd) catch return printErr("invalid --watch-delay {s}", .{wd})));
        try p.opts.put(a, "watch_delay", .{ .integer = @intCast(ms) });
    }
    // --filter-env alone keeps only the base variables; with values it drops
    // keys containing them; "false" keeps everything.
    if (p.str("filter_env")) |v| {
        if (std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "false")) {
            try p.opts.put(a, "filter_env", .{ .bool = std.mem.eql(u8, v, "true") });
        } else {
            var arr: std.json.Array = .init(a);
            var it = std.mem.tokenizeAny(u8, v, ", ");
            while (it.next()) |item| try arr.append(.{ .string = item });
            try p.opts.put(a, "filter_env", .{ .array = arr });
        }
    }
    // pm2 takes stop exit codes as a list.
    if (p.str("stop_exit_codes")) |codes| {
        var arr: std.json.Array = .init(a);
        var it = std.mem.tokenizeAny(u8, codes, ", ");
        while (it.next()) |code| try arr.append(.{ .string = code });
        try p.opts.put(a, "stop_exit_codes", .{ .array = arr });
    }
    return p;
}

// ------------------------------------------------------------------ output

const Out = struct {
    aw: std.Io.Writer.Allocating,

    fn w(o: *Out) *std.Io.Writer {
        return &o.aw.writer;
    }
    fn flush(o: *Out) void {
        sys.writeAll(1, o.aw.written());
        o.aw.clearRetainingCapacity();
    }
};

fn msg(comptime fmt: []const u8, args: anytype) void {
    var buf: [2048]u8 = undefined;
    sys.writeAll(1, std.mem.print(&buf, "{s}" ++ fmt ++ "\n", .{sys.tag(.msg)} ++ args) catch return);
}

pub fn field(v: Value, key: []const u8) Value {
    if (v != .object) return .null;
    return v.object.get(key) orelse .null;
}
pub fn fstr(v: Value, key: []const u8) []const u8 {
    const f = field(v, key);
    return if (f == .string) f.string else "";
}
pub fn fint(v: Value, key: []const u8) i64 {
    const f = field(v, key);
    return switch (f) {
        .integer => |i| i,
        .float => |x| @intFromFloat(x),
        else => 0,
    };
}

/// Codepoints shown, not counting ANSI color sequences.
fn displayWidth(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b and i + 1 < s.len and s[i + 1] == '[') {
            i += 2;
            while (i < s.len and !std.ascii.isAlphabetic(s[i])) i += 1;
            i += 1;
            continue;
        }
        if (s[i] & 0xc0 != 0x80) n += 1;
        i += 1;
    }
    return n;
}

/// ANSI styles with the codes ansis (pm2's chalk) emits.
pub const Style = struct {
    open: []const u8,
    close: []const u8,

    const bold: Style = .{ .open = "\x1b[1m", .close = "\x1b[22m" };
    const gray: Style = .{ .open = "\x1b[90m", .close = "\x1b[39m" };
    const green: Style = .{ .open = "\x1b[32m", .close = "\x1b[39m" };
    const red: Style = .{ .open = "\x1b[31m", .close = "\x1b[39m" };
    const blue: Style = .{ .open = "\x1b[34m", .close = "\x1b[39m" };
    const cyan: Style = .{ .open = "\x1b[36m", .close = "\x1b[39m" };
    const bold_gray: Style = .{ .open = "\x1b[1m\x1b[90m", .close = "\x1b[39m\x1b[22m" };
    const bold_cyan: Style = .{ .open = "\x1b[1m\x1b[36m", .close = "\x1b[39m\x1b[22m" };
    const bold_green: Style = .{ .open = "\x1b[1m\x1b[32m", .close = "\x1b[39m\x1b[22m" };
    const bold_red: Style = .{ .open = "\x1b[1m\x1b[31m", .close = "\x1b[39m\x1b[22m" };
    const bold_blue: Style = .{ .open = "\x1b[1m\x1b[34m", .close = "\x1b[39m\x1b[22m" };
    const inverse_bold: Style = .{ .open = "\x1b[7m\x1b[1m", .close = "\x1b[22m\x1b[27m" };
    const bold_inverse: Style = .{ .open = "\x1b[1m\x1b[7m", .close = "\x1b[27m\x1b[22m" };

    /// `s` wrapped in the style when colors are on.
    fn paint(st: Style, a: Allocator, on: bool, s: []const u8) ![]const u8 {
        return if (on) a.print("{s}{s}{s}", .{ st.open, s, st.close }) else s;
    }
};

/// pm2's UxHelpers.colorStatus.
fn statusStyle(status: []const u8) Style {
    if (std.mem.eql(u8, status, "online")) return .bold_green;
    if (std.mem.eql(u8, status, "launching")) return .bold_blue;
    return .bold_red;
}

/// Draws a pm2-style box table. `header` may be empty for key/value tables.
fn table(w: *std.Io.Writer, header: []const []const u8, rows: []const []const []const u8, color: bool) !void {
    const g: Style = if (color) .gray else .{ .open = "", .close = "" };
    const ncols = if (header.len > 0) header.len else rows[0].len;
    var widths: [16]usize = @splat(0);
    for (header, 0..) |h, i| widths[i] = displayWidth(h);
    for (rows) |row| for (row, 0..) |cell, i| {
        widths[i] = @max(widths[i], displayWidth(cell));
    };
    const rule = struct {
        fn f(wr: *std.Io.Writer, st: Style, wd: []const usize, l: []const u8, m: []const u8, r: []const u8) !void {
            try wr.writeAll(st.open);
            try wr.writeAll(l);
            for (wd, 0..) |n, i| {
                if (i > 0) try wr.writeAll(m);
                for (0..n + 2) |_| try wr.writeAll("─");
            }
            try wr.writeAll(r);
            try wr.writeAll(st.close);
            try wr.writeAll("\n");
        }
    }.f;
    const line = struct {
        fn f(wr: *std.Io.Writer, st: Style, first_st: Style, rest_st: Style, wd: []const usize, cells: []const []const u8) !void {
            for (cells, 0..) |cell, i| {
                const cell_st = if (i == 0) first_st else rest_st;
                try wr.print("{s}│{s} {s}{s}{s}", .{ st.open, st.close, cell_st.open, cell, cell_st.close });
                for (0..wd[i] - displayWidth(cell) + 1) |_| try wr.writeByte(' ');
            }
            try wr.print("{s}│{s}\n", .{ st.open, st.close });
        }
    }.f;
    const plain: Style = .{ .open = "", .close = "" };
    try rule(w, g, widths[0..ncols], "┌", "┬", "┐");
    if (header.len > 0) {
        const head: Style = if (color) .bold_cyan else plain;
        try line(w, g, head, head, widths[0..ncols], header);
        try rule(w, g, widths[0..ncols], "├", "┼", "┤");
    }
    // Key/value tables style their keys as headers, as cli-table does.
    const key: Style = if (color and header.len == 0) .bold_cyan else plain;
    for (rows) |row| try line(w, g, key, plain, widths[0..ncols], row);
    try rule(w, g, widths[0..ncols], "└", "┴", "┘");
}

/// pm2's timeSince.
pub fn since(a: Allocator, ms: i64) ![]const u8 {
    const s = @divFloor(@max(ms, 0), 1000);
    if (s < 60) return a.print("{d}s", .{s});
    if (s < 3600) return a.print("{d}m", .{@divFloor(s, 60)});
    if (s < 86400) return a.print("{d}h", .{@divFloor(s, 3600)});
    if (s < 86400 * 30) return a.print("{d}D", .{@divFloor(s, 86400)});
    if (s < 86400 * 365) return a.print("{d}M", .{@divFloor(s, 86400 * 30)});
    return a.print("{d}Y", .{@divFloor(s, 86400 * 365)});
}

/// pm2's bytesToSize with one decimal.
fn bytes(a: Allocator, n: i64) ![]const u8 {
    if (n <= 0) return "0b";
    const units = [_][]const u8{ "b", "kb", "mb", "gb", "tb" };
    var v: f64 = @floatFromInt(n);
    var u: usize = 0;
    while (v >= 1024 and u + 1 < units.len) : (u += 1) v /= 1024;
    if (u == 0) return a.print("{d}b", .{n});
    return a.print("{d:.1}{s}", .{ v, units[u] });
}

fn printList(a: Allocator, out: *Out, list: Value, env: *const std.process.Environ.Map) !void {
    const header = [_][]const u8{ "id", "name", "namespace", "mode", "pid", "uptime", "↺", "status", "cpu", "mem", "user", "watching" };
    const items: []Value = if (list == .array) list.array.items else &.{};
    if (opts.mini) return printMini(a, out, items);
    sortList(items, opts.sort orelse "name");
    if (items.len == 0) {
        try out.w().writeAll("No process found. Use `rtz start <script>` to start one.\n");
        return;
    }
    const now = sys.realtimeMs();
    const user = env.get("USER") orelse "N/A";
    const color = sys.color;
    var rows: std.ArrayList([]const []const u8) = .empty;
    for (items) |p| {
        const e = field(p, "pm2_env");
        const status = fstr(e, "status");
        const online = std.mem.eql(u8, status, "online");
        const monit = field(p, "monit");
        const cpu = field(monit, "cpu");
        const cpu_f: f64 = switch (cpu) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            else => 0,
        };
        const row = try a.dupe([]const u8, &.{
            try Style.bold_cyan.paint(a, color, try a.print("{d}", .{fint(p, "pm_id")})),
            fstr(p, "name"),
            fstr(e, "namespace"),
            if (std.mem.eql(u8, fstr(e, "exec_mode"), "cluster_mode")) try Style.bold_blue.paint(a, color, "cluster") else try Style.inverse_bold.paint(a, color, "fork"),
            try a.print("{d}", .{fint(p, "pid")}),
            if (online) try since(a, now - fint(e, "pm_uptime")) else "0",
            try a.print("{d}", .{fint(e, "restart_time")}),
            try statusStyle(status).paint(a, color, status),
            try a.print("{d}%", .{@round(cpu_f)}),
            try bytes(a, fint(monit, "memory")),
            try Style.bold.paint(a, color, user),
            if (field(e, "watching") == .bool and field(e, "watching").bool) try Style.bold_green.paint(a, color, "enabled") else try Style.gray.paint(a, color, "disabled"),
        });
        try rows.append(a, row);
    }
    try table(out.w(), &header, rows.items, color);
}

/// pm2's --sort field[:asc|desc]; unknown fields sort by name.
fn sortList(items: []Value, spec: []const u8) void {
    const SortBy = struct {
        field: []const u8,
        desc: bool,
        fn key(cx: @This(), p: Value) union(enum) { s: []const u8, n: f64 } {
            const e = field(p, "pm2_env");
            const eq = std.mem.eql;
            if (eq(u8, cx.field, "namespace")) return .{ .s = fstr(e, "namespace") };
            if (eq(u8, cx.field, "status")) return .{ .s = fstr(e, "status") };
            if (eq(u8, cx.field, "pid")) return .{ .n = @floatFromInt(fint(p, "pid")) };
            if (eq(u8, cx.field, "id")) return .{ .n = @floatFromInt(fint(p, "pm_id")) };
            if (eq(u8, cx.field, "memory")) return .{ .n = @floatFromInt(fint(field(p, "monit"), "memory")) };
            if (eq(u8, cx.field, "uptime")) return .{ .n = @floatFromInt(fint(e, "pm_uptime")) };
            if (eq(u8, cx.field, "cpu")) return .{ .n = switch (field(field(p, "monit"), "cpu")) {
                .float => |f| f,
                .integer => |i| @floatFromInt(i),
                else => 0,
            } };
            return .{ .s = fstr(p, "name") };
        }
        fn less(cx: @This(), l: Value, r: Value) bool {
            const kl = cx.key(l);
            const kr = cx.key(r);
            const order: std.math.Order = switch (kl) {
                .s => |s| std.mem.order(u8, s, kr.s),
                .n => |n| std.math.order(n, kr.n),
            };
            return order == @as(std.math.Order, if (cx.desc) .gt else .lt);
        }
    };
    var it = std.mem.splitScalar(u8, spec, ':');
    var f = it.first();
    var lower: [16]u8 = undefined;
    if (f.len <= lower.len) f = std.ascii.lowerString(&lower, f);
    const known = [_][]const u8{ "name", "namespace", "pid", "id", "cpu", "memory", "uptime", "status" };
    var ok = false;
    for (known) |k| ok = ok or std.mem.eql(u8, k, f);
    const cx: SortBy = if (ok) .{ .field = f, .desc = std.mem.eql(u8, it.rest(), "desc") } else .{ .field = "name", .desc = false };
    std.sort.insertion(Value, items, cx, SortBy.less);
}

/// pm2's `ls -m`: one plain block per process.
fn printMini(a: Allocator, out: *Out, items: []const Value) !void {
    const now = sys.realtimeMs();
    const w = out.w();
    for (items) |p| {
        const e = field(p, "pm2_env");
        const status = fstr(e, "status");
        const mode = fstr(e, "exec_mode");
        try w.print("+--- {s}\n", .{fstr(p, "name")});
        try w.print("namespace : {s}\n", .{fstr(e, "namespace")});
        try w.print("version : N/A\n", .{});
        try w.print("pid : {d}\n", .{fint(p, "pid")});
        try w.print("pm2 id : {d}\n", .{fint(p, "pm_id")});
        try w.print("status : {s}\n", .{status});
        try w.print("mode : {s}\n", .{if (std.mem.endsWith(u8, mode, "_mode")) mode[0 .. mode.len - 5] else mode});
        try w.print("restarted : {d}\n", .{fint(e, "restart_time")});
        try w.print("uptime : {s}\n", .{if (std.mem.eql(u8, status, "online")) try since(a, now - fint(e, "pm_uptime")) else "0"});
        try w.print("memory usage : {s}\n", .{try bytes(a, fint(field(p, "monit"), "memory"))});
        try w.print("error log : {s}\n", .{fstr(e, "pm_err_log_path")});
        try w.print("watching : {s}\n", .{if (field(e, "watch") == .bool and field(e, "watch").bool) "yes" else "no"});
        try w.print("PID file : {s}\n\n", .{fstr(e, "pm_pid_path")});
    }
}

fn printDescribe(a: Allocator, out: *Out, list: Value) !void {
    const now = sys.realtimeMs();
    for (list.array.items) |p| {
        const e = field(p, "pm2_env");
        const color = sys.color;
        const title = try a.print(" Describing process with id {d} - name {s} ", .{ fint(p, "pm_id"), fstr(p, "name") });
        try out.w().print("{s}\n", .{try Style.bold_inverse.paint(a, color, title)});
        const args = field(e, "args");
        var args_text: []const u8 = "N/A";
        if (args == .array and args.array.items.len > 0) args_text = try std.json.Stringify.valueAlloc(a, args, .{});
        const nargs = field(e, "node_args");
        var nargs_text: []const u8 = "N/A";
        if (nargs == .array and nargs.array.items.len > 0) nargs_text = try std.json.Stringify.valueAlloc(a, nargs, .{});
        var tb: [64]u8 = undefined;
        const online = std.mem.eql(u8, fstr(e, "status"), "online");
        const watching = field(e, "watching") == .bool and field(e, "watching").bool;
        var rows: std.ArrayList([]const []const u8) = .empty;
        try rows.appendSlice(a, &.{
            &.{ "status", try statusStyle(fstr(e, "status")).paint(a, color, fstr(e, "status")) },
            &.{ "name", fstr(p, "name") },
            &.{ "namespace", fstr(e, "namespace") },
            &.{ "restarts", try a.print("{d}", .{fint(e, "restart_time")}) },
        });
        // As pm2, these rows appear only for apps that set them.
        if (fint(e, "max_memory_restart") > 0) try rows.append(a, &.{ "max memory restart", try a.print("{d}", .{fint(e, "max_memory_restart")}) });
        const cron = fstr(e, "cron_restart");
        if (cron.len > 0) try rows.append(a, &.{ "cron restart", cron });
        try rows.appendSlice(a, &.{
            &.{ "uptime", if (online) try since(a, now - fint(e, "pm_uptime")) else "0" },
            &.{ "pid", try a.print("{d}", .{fint(p, "pid")}) },
            &.{ "script path", fstr(e, "pm_exec_path") },
            &.{ "script args", args_text },
            &.{ "error log path", fstr(e, "pm_err_log_path") },
            &.{ "out log path", fstr(e, "pm_out_log_path") },
            &.{ "pid path", fstr(e, "pm_pid_path") },
            &.{ "interpreter", fstr(e, "exec_interpreter") },
            &.{ "interpreter args", nargs_text },
            &.{ "script id", try a.print("{d}", .{fint(p, "pm_id")}) },
            &.{ "exec cwd", fstr(e, "pm_cwd") },
            &.{ "exec mode", fstr(e, "exec_mode") },
            &.{ "watch & reload", if (watching) try Style.bold_green.paint(a, color, "✔") else "✘" },
            &.{ "unstable restarts", try a.print("{d}", .{fint(e, "unstable_restarts")}) },
            &.{ "created at", if (fint(e, "created_at") > 0) try a.dupe(u8, timefmt.isoUtc(&tb, fint(e, "created_at"))) else "N/A" },
        });
        try table(out.w(), &.{}, rows.items, color);
    }
}

// ---------------------------------------------------------------- commands

const Ctx = struct {
    a: Allocator,
    env: *const std.process.Environ.Map,
    home: paths.Home,
    cwd: []const u8,
    p: Parsed,
    out: *Out,

    fn configCtx(x: Ctx) config.Context {
        return .{ .cwd = x.cwd, .env = x.env, .home = x.home, .env_name = x.p.str("@env") };
    }

    fn client(x: Ctx) !Client {
        return (try connect(x.a, x.home, true)).?;
    }
};

/// pm2's ecosystem.tpl and ecosystem-simple.tpl.
const ecosystem_sample =
    \\module.exports = {
    \\  apps : [{
    \\    script: 'index.js',
    \\    watch: '.'
    \\  }, {
    \\    script: './service-worker/',
    \\    watch: ['./service-worker']
    \\  }],
    \\
    \\  deploy : {
    \\    production : {
    \\      user : 'SSH_USERNAME',
    \\      host : 'SSH_HOSTMACHINE',
    \\      ref  : 'origin/master',
    \\      repo : 'GIT_REPOSITORY',
    \\      path : 'DESTINATION_PATH',
    \\      'pre-deploy-local': '',
    \\      'post-deploy' : 'npm install && rtz reload ecosystem.config.js --env production',
    \\      'pre-setup': ''
    \\    }
    \\  }
    \\};
    \\
;
const ecosystem_simple =
    \\module.exports = {
    \\  apps : [{
    \\    name   : "app1",
    \\    script : "./app.js"
    \\  }]
    \\}
    \\
;

const usage =
    \\Usage: rtz <command> [options]
    \\
    \\Commands (as in pm2):
    \\  start <script|config|name|id...>   start an app, or restart an existing one
    \\  stop|restart|reload|delete <target...>
    \\  startOrRestart|startOrReload|startOrGracefulReload <config>
    \\                                     start a config's new apps, restart or reload the rest
    \\                                     target: id, name, namespace, all, or a config file
    \\  list|ls|l|ps|status                list processes
    \\  jlist|prettylist                   list processes as JSON
    \\  describe|desc|show|info <target>   show one process
    \\  logs [target] [--lines N] [--raw] [--nostream] [--out|--err] [--json|--format]
    \\                                     [--timestamp [format]] [--highlight <text>]
    \\  flush [target]                     empty log files
    \\  reloadLogs                         reopen log files
    \\  save|dump                          save the process list
    \\  resurrect                          start the saved process list
    \\  cleardump                          empty the saved process list
    \\  update                             save, restart the daemon (after upgrading rtz), resurrect
    \\  scale <name> <N|+N|-N>             set, add or remove instances
    \\  reset <target>                     reset restart counters
    \\  sendSignal <signal> <target>       send a signal to processes
    \\  send <pm_id> <line>                write a line to a fork-mode app's stdin
    \\  attach <pm_id> [separator]         show an app's output and send it what you type
    \\  pid [name]                         print pids
    \\  monit|dashboard|dash [--lines N]    terminal dashboard of processes, logs and metadata
    \\  id <name>                          print the pm_ids of an app
    \\  env <id>                           print a process's environment
    \\  serve|expose [path] [port]          serve a directory over http (--port, --spa, --ftp,
    \\                                     --basic-auth-username, --basic-auth-password)
    \\  examples                           show usage examples
    \\  report                             print a report to paste in an issue
    \\  slist|sysinfos [-t|--tree]         print the host's metrics
    \\  ecosystem|init [simple]            write a sample ecosystem.config.js here
    \\  deploy [file] <env> [command]      deploy an app from git with the file's deploy section
    \\                                     (setup, update, revert [n], curr, prev, exec <cmd>, list)
    \\  startup [systemd|openrc|launchd]   run `rtz resurrect` at boot
    \\  unstartup [systemd|openrc|launchd] remove the boot script
    \\  ping                               ping the daemon, starting it if needed
    \\  kill                               stop all processes and the daemon
    \\  install|uninstall pm2-logrotate    turn the built-in log rotation on or off
    \\  set <module:key> <value>           change a module setting
    \\  multiset "<key> <value> ..."       set several module settings at once
    \\  unset <key>                        remove a setting ("all" for every one)
    \\  get [key]|conf|config <key> [value]
    \\                                     show or change module settings
    \\
    \\Start options: --name, --namespace, --interpreter, --interpreter-args, --cwd,
    \\  --max-restarts, --min-uptime, --restart-delay, --exp-backoff-restart-delay,
    \\  --kill-timeout, --max-memory-restart, --stop-exit-codes, --no-autorestart,
    \\  --time, --log-date-format, -o/--output, -e/--error, -l/--log, -p/--pid,
    \\  --merge-logs, --disable-logs, --log-type json, --env, --only, -f/--force,
    \\  --no-autostart, --no-treekill, --filter-env [keys], --uid, --gid,
    \\  --shutdown-with-message, -x/--execute-command, -w/--write, --attach, --no-daemon, -- <script args>
    \\  --watch[=paths], --ext <exts>, --ignore-watch <patterns>, --watch-delay <secs|Nms>
    \\  -i/--instances <N|max|-N>, --wait-ready, --listen-timeout, --instance-var
    \\  -c/--cron/--cron-restart <pattern>  restart on a cron schedule ("0" turns it off)
    \\  (Node/Bun scripts with instances run in cluster mode; `reload` is rolling)
    \\  --runtime docker|podman --image <image>  run the script as a container's command
    \\
    \\Startup options: -u/--user <name>, --hp <home>, --service-name <name>, --wait-ip
    \\  (`stop --watch` stops watching; `restart --watch` starts it)
    \\Restart and reload: -a/--update-env applies the shell's environment
    \\List options: --sort <name|namespace|pid|id|cpu|memory|uptime|status>[:desc], -m/--mini-list
    \\
    \\Files live in $RTZ_HOME (default ~/.rtz).
    \\
;

pub fn run(a: Allocator, argv: []const []const u8, env: *const std.process.Environ.Map) !void {
    try runCommand(a, argv, env);
    if (!opts.no_daemon and !(opts.attach and opts.n_acted > 0)) return;
    const home = try paths.Home.init(a, env);
    if (opts.no_daemon) {
        // As pm2's --no-daemon: stream every app's logs until the daemon exits.
        msg("[--no-daemon] Continue to stream logs", .{});
        const pid = sys.readFileAlloc(a, home.pid_file, 64) catch "";
        msg("[--no-daemon] Exit on target RTZ exit pid={s}", .{std.mem.trim(u8, pid, " \n")});
        return streamLogs(a, home, null, "HH:mm:ss");
    }
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    for (opts.acted[0..opts.n_acted], 0..) |id, i| w.print("{s}{d}", .{ if (i > 0) " " else "", id }) catch {};
    msg("Log streaming apps id: {s}, exit with Ctrl-C", .{try Style.cyan.paint(a, sys.color, w.buffered())});
    return streamLogs(a, home, opts.acted[0..opts.n_acted], null);
}

/// Streams new log lines of the apps with these pm_ids (all when null)
/// until the daemon closes the connection.
fn streamLogs(a: Allocator, home: paths.Home, ids: ?[]const i64, timestamp: ?[]const u8) !void {
    var cl = (try connect(a, home, false)) orelse return;
    _ = try cl.call("subscribe", .{});
    var out: Out = .{ .aw = .init(a) };
    while (try cl.readMessage()) |ev| {
        if (!std.mem.eql(u8, fstr(ev, "event"), "log")) continue;
        const id = fint(ev, "pm_id");
        if (ids) |list| if (std.mem.findScalar(i64, list, id) == null) continue;
        const name = fstr(ev, "name");
        const is_err = std.mem.eql(u8, fstr(ev, "stream"), "err");
        var data = fstr(ev, "data");
        if (data.len > 0 and data[data.len - 1] == '\n') data = data[0 .. data.len - 1];
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |line| {
            if (timestamp) |ts| {
                try timefmt.format(out.w(), ts, timefmt.localParts(sys.realtimeMs()));
                try out.w().writeByte(' ');
            }
            try writeLogLine(out.w(), false, id, name, name.len, line, .{ .color = sys.color }, is_err);
        }
        out.flush();
    }
}

fn runCommand(a: Allocator, argv: []const []const u8, env: *const std.process.Environ.Map) !void {
    if (argv.len == 0 or std.mem.eql(u8, argv[0], "help") or std.mem.eql(u8, argv[0], "-h") or std.mem.eql(u8, argv[0], "--help")) {
        sys.writeAll(1, usage);
        return;
    }
    sys.color = useColor(env);
    const home = try paths.Home.init(a, env);
    const cmd = argv[0];
    if (std.mem.eql(u8, cmd, "-v") or std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "-V")) {
        sys.writeAll(1, daemon.version ++ "\n");
        return;
    }
    if (std.mem.eql(u8, cmd, "__daemon")) return daemon.run(std.heap.c_allocator, home);
    if (std.mem.eql(u8, cmd, "__serve")) return serve.run(a, argv[1..], env);

    var cwd_buf: [4096]u8 = undefined;
    const cwd = if (c.getcwd(&cwd_buf, cwd_buf.len)) |p| try a.dupe(u8, std.mem.span(@as([*:0]u8, @ptrCast(p)))) else "/";
    // pm2 hands deploy its arguments unparsed.
    if (std.mem.eql(u8, cmd, "deploy")) return deploy.run(a, argv[1..], .{ .cwd = cwd, .env = env, .home = home });
    var out: Out = .{ .aw = .init(a) };
    defer out.flush();
    const x: Ctx = .{ .a = a, .env = env, .home = home, .cwd = cwd, .p = try parseArgs(a, argv[1..]), .out = &out };
    const pos = x.p.positional.items;
    if (x.p.has("@no_color")) sys.color = false;
    opts.no_daemon = x.p.has("@no_daemon");
    opts.attach = x.p.has("@attach");
    opts.sort = x.p.str("@sort");
    opts.mini = x.p.has("@mini");

    const eq = std.mem.eql;
    if (eq(u8, cmd, "start")) return cmdStart(x);
    if (eq(u8, cmd, "stop")) return cmdAction(x, "stop", "stopProcessId");
    if (eq(u8, cmd, "restart")) return cmdAction(x, "restart", "restartProcessId");
    if (eq(u8, cmd, "reload")) return cmdAction(x, "reload", "reloadProcessId");
    if (eq(u8, cmd, "delete") or eq(u8, cmd, "del")) return cmdAction(x, "delete", "deleteProcessId");
    if (eq(u8, cmd, "list") or eq(u8, cmd, "ls") or eq(u8, cmd, "l") or eq(u8, cmd, "ps") or eq(u8, cmd, "status")) {
        var cl = try x.client();
        return printList(a, &out, try cl.call("list", .{}), env);
    }
    if (eq(u8, cmd, "jlist") or eq(u8, cmd, "prettylist")) {
        var cl = try x.client();
        const list = try cl.call("list", .{});
        try std.json.Stringify.value(list, .{ .whitespace = if (eq(u8, cmd, "jlist")) .minified else .indent_2 }, out.w());
        try out.w().writeByte('\n');
        return;
    }
    if (eq(u8, cmd, "describe") or eq(u8, cmd, "desc") or eq(u8, cmd, "show") or eq(u8, cmd, "info")) {
        if (pos.len == 0) return printErr("missing required argument 'id'", .{});
        var cl = try x.client();
        return printDescribe(a, &out, try cl.call("describe", .{ .target = pos[0] }));
    }
    if (eq(u8, cmd, "logs") or eq(u8, cmd, "log")) return cmdLogs(x);
    if (eq(u8, cmd, "flush")) {
        var cl = try x.client();
        const list = try cl.call("flush", .{ .target = if (pos.len > 0) pos[0] else "all" });
        for (list.array.items) |p| {
            const e = field(p, "pm2_env");
            msg("Flushing {s}", .{fstr(e, "pm_out_log_path")});
            msg("Flushing {s}", .{fstr(e, "pm_err_log_path")});
        }
        msg("Logs flushed", .{});
        return;
    }
    if (eq(u8, cmd, "reloadLogs")) {
        var cl = try x.client();
        _ = try cl.call("reloadLogs", .{});
        msg("Reloading all logs...", .{});
        msg("All logs reloaded", .{});
        return;
    }
    if (eq(u8, cmd, "save") or eq(u8, cmd, "dump")) {
        var cl = try x.client();
        msg("Saving current process list...", .{});
        const path = try cl.call("save", .{});
        msg("Successfully saved in {s}", .{if (path == .string) path.string else home.dump});
        return;
    }
    if (eq(u8, cmd, "resurrect")) {
        var cl = try x.client();
        // As pm2, a missing dump is reported but is not a failure, so a boot
        // service before the first `rtz save` still starts the daemon.
        if (!sys.exists(try sys.dupeZ(a, home.dump))) {
            sys.writeAll(2, sys.tag(.err));
            sys.writeAll(2, "No processes saved; DUMP file doesn't exist\n");
            return printList(a, &out, try cl.call("list", .{}), env);
        }
        msg("Resurrecting", .{});
        _ = try cl.call("resurrect", .{});
        return printList(a, &out, try cl.call("list", .{}), env);
    }
    if (eq(u8, cmd, "startOrRestart") or eq(u8, cmd, "startOrReload") or eq(u8, cmd, "startOrGracefulReload")) {
        if (pos.len == 0) return printErr("missing required argument 'json'", .{});
        return startConfig(x, pos[0], cmd);
    }
    if (eq(u8, cmd, "cleardump")) {
        try sys.writeFileAtomic(a, home.dump, "[]");
        msg("Successfully created {s}", .{home.dump});
        return;
    }
    if (eq(u8, cmd, "update")) {
        msg("Be sure to have the latest version of rtz installed before doing this procedure.", .{});
        if (try connect(a, home, false)) |running| {
            var cl = running;
            _ = try cl.call("save", .{});
            _ = try cl.call("kill", .{});
            while (try cl.readMessage()) |_| {}
        }
        var cl = try x.client();
        if (sys.exists(try sys.dupeZ(a, home.dump))) _ = try cl.call("resurrect", .{});
        msg(">>>>>>>>>> RTZ updated", .{});
        return printList(a, &out, try cl.call("list", .{}), env);
    }
    if (eq(u8, cmd, "id")) {
        if (pos.len == 0) return printErr("missing required argument 'name'", .{});
        var cl = try x.client();
        const list = try cl.call("list", .{});
        // Printed like Node's console.log of an array, as pm2 does.
        var n: usize = 0;
        for (list.array.items) |p| if (eq(u8, fstr(p, "name"), pos[0])) {
            try out.w().print("{s}{d}", .{ if (n == 0) "[ " else ", ", fint(p, "pm_id") });
            n += 1;
        };
        try out.w().writeAll(if (n == 0) "[]\n" else " ]\n");
        return;
    }
    if (eq(u8, cmd, "env")) {
        if (pos.len == 0) return printErr("missing required argument 'id'", .{});
        var cl = try x.client();
        const list = try cl.call("list", .{});
        const id = std.fmt.parseInt(i64, pos[0], 10) catch -1;
        for (list.array.items) |p| if (fint(p, "pm_id") == id) return printEnv(&out, field(p, "pm2_env"));
        return printErr("Modules with id {s} not found", .{pos[0]});
    }
    if (eq(u8, cmd, "serve") or eq(u8, cmd, "expose")) return cmdServe(x);
    if (eq(u8, cmd, "report")) return cmdReport(x, argv);
    if (eq(u8, cmd, "examples")) {
        // pm2's displayExamples.
        msg("{s}", .{try Style.gray.paint(a, sys.color, "rtz usage examples:\n")});
        const examples = [_]struct { []const u8, []const []const u8 }{
            .{ "Start and add a process to the rtz process list:", &.{"rtz start app.js --name app"} },
            .{ "Show the process list:", &.{"rtz ls"} },
            .{ "Stop and delete a process from the rtz process list:", &.{"rtz delete app"} },
            .{ "Stop, start and restart a process from the process list:", &.{ "rtz stop app", "rtz start app", "rtz restart app" } },
            .{ "Clusterize an app to all CPU cores available:", &.{"rtz start -i max"} },
            .{ "Update rtz:", &.{"rtz update   # after installing the new rtz binary"} },
        };
        const w = out.w();
        for (examples) |ex| {
            try w.print("- {s}\n\n", .{ex[0]});
            for (ex[1]) |cmd_line| try w.print("{s}\n", .{try Style.cyan.paint(a, sys.color, try a.print("  $ {s}", .{cmd_line}))});
            try w.writeByte('\n');
        }
        try w.writeAll("Check the full documentation on https://github.com/thekorn/run-that-zig\n\n");
        return;
    }
    if (eq(u8, cmd, "slist") or eq(u8, cmd, "sysinfos")) {
        const metrics = try sysmetrics.collect(a, env);
        if (x.p.has("@tree")) {
            try sysmetrics.writeTree(out.w(), metrics);
        } else try sysmetrics.writeInspect(out.w(), metrics);
        try out.w().writeByte('\n');
        return;
    }
    if (eq(u8, cmd, "ecosystem") or eq(u8, cmd, "init")) {
        // pm2's generateSample: overwrites ecosystem.config.js in $PWD.
        const simple = pos.len > 0 and eq(u8, pos[0], "simple");
        const dst = try std.Io.Dir.path.join(a, &.{ env.get("PWD") orelse cwd, "ecosystem.config.js" });
        sys.writeFileAtomic(a, dst, if (simple) ecosystem_simple else ecosystem_sample) catch |e|
            return printErr("Could not write {s}: {s}", .{ dst, @errorName(e) });
        msg("File {s} generated", .{dst});
        return;
    }
    if (eq(u8, cmd, "startup")) return cmdStartup(x, true);
    if (eq(u8, cmd, "unstartup")) return cmdStartup(x, false);
    if (eq(u8, cmd, "scale")) {
        if (pos.len < 2) return printErr("usage: rtz scale <app_name> <number|+number|-number>", .{});
        var cl = try x.client();
        _ = try cl.call("scale", .{ .target = pos[0], .number = pos[1] });
        msg("Scaling application {s} to {s}", .{ pos[0], pos[1] });
        return printList(a, &out, try cl.call("list", .{}), env);
    }
    if (eq(u8, cmd, "reset")) {
        if (pos.len == 0) return printErr("missing required argument 'name|id|all'", .{});
        var cl = try x.client();
        _ = try cl.call("reset", .{ .target = pos[0] });
        msg("Resetting meta for process {s}", .{pos[0]});
        return printList(a, &out, try cl.call("list", .{}), env);
    }
    if (eq(u8, cmd, "sendSignal")) {
        if (pos.len < 2) return printErr("usage: rtz sendSignal <signal> <target>", .{});
        var cl = try x.client();
        const list = try cl.call("sendSignal", .{ .signal = pos[0], .target = pos[1] });
        for (list.array.items) |p| msg("successfully sent signal {s} to process id {d}", .{ pos[0], fint(p, "pm_id") });
        return;
    }
    if (eq(u8, cmd, "send")) {
        if (pos.len < 2) return printErr("usage: rtz send <pm_id> <line>", .{});
        var cl = try x.client();
        const line = try a.print("{s}\n", .{pos[1]});
        _ = try cl.call("sendLine", .{ .pm_id = pos[0], .line = line });
        return printList(a, &out, try cl.call("list", .{}), env);
    }
    if (eq(u8, cmd, "attach")) return cmdAttach(x);
    if (eq(u8, cmd, "monit") or eq(u8, cmd, "dashboard") or eq(u8, cmd, "dash")) return dashboard.run(home, x.p.str("@lines"));
    if (eq(u8, cmd, "pid")) {
        var cl = try x.client();
        const list = try cl.call("list", .{});
        for (list.array.items) |p| {
            if (pos.len > 0 and !eq(u8, fstr(p, "name"), pos[0])) continue;
            try out.w().print("{d}\n", .{fint(p, "pid")});
        }
        return;
    }
    if (eq(u8, cmd, "ping")) {
        var cl = try x.client();
        _ = try cl.call("ping", .{});
        try out.w().writeAll("{ msg: 'pong' }\n");
        return;
    }
    if (eq(u8, cmd, "kill")) {
        var cl = (try connect(a, home, false)) orelse {
            msg("RTZ daemon is not running", .{});
            return;
        };
        _ = try cl.call("kill", .{});
        // The daemon closes the socket once it has exited.
        while (try cl.readMessage()) |_| {}
        msg("[v] All Applications Stopped", .{});
        msg("[v] RTZ Daemon Stopped", .{});
        return;
    }
    for ([_][]const u8{ "set", "multiset", "unset", "get", "conf", "config", "install", "module:install", "uninstall", "module:uninstall" }) |name| {
        if (eq(u8, cmd, name)) return cmdModuleConf(x, cmd);
    }
    return printErr("unknown command '{s}'. Run `rtz help`.", .{cmd});
}

/// pm2's attach: prints the app's output as it comes and sends every line
/// typed on stdin, followed by the separator (a newline by default). One
/// connection receives the log events, another sends the lines, so replies
/// and events never mix. Ends at end of input, as pm2's readline does.
fn cmdAttach(x: Ctx) !void {
    const pos = x.p.positional.items;
    if (pos.len == 0) return printErr("missing required argument 'pm_id'", .{});
    const id = std.fmt.parseInt(i64, pos[0], 10) catch return printErr("pm_id must be a process number (not a process name)", .{});
    const sep = if (pos.len > 1) pos[1] else "\n";
    var events = try x.client();
    var sender = try x.client();
    _ = try events.call("subscribe", .{});

    var input: std.ArrayList(u8) = .empty;
    var fds = [_]c.pollfd{
        .{ .fd = 0, .events = c.POLL.IN, .revents = 0 },
        .{ .fd = events.fd, .events = c.POLL.IN, .revents = 0 },
    };
    while (true) {
        if (c.poll(&fds, fds.len, -1) < 0) {
            if (sys.errno() == .INTR) continue;
            return error.SysCall;
        }
        if (fds[1].revents != 0) {
            var tmp: [65536]u8 = undefined;
            const n = c.read(events.fd, &tmp, tmp.len);
            if (n <= 0) return printErr("daemon closed the connection", .{});
            try events.buf.appendSlice(x.a, tmp[0..@intCast(n)]);
            while (std.mem.findScalar(u8, events.buf.items, '\n') != null) {
                const ev = (try events.readMessage()).?;
                if (!std.mem.eql(u8, fstr(ev, "event"), "log") or fint(ev, "pm_id") != id) continue;
                sys.writeAll(1, fstr(ev, "data"));
            }
        }
        if (fds[0].revents != 0) {
            var tmp: [4096]u8 = undefined;
            const n = c.read(0, &tmp, tmp.len);
            if (n < 0 and sys.errno() == .INTR) continue;
            if (n <= 0) return;
            try input.appendSlice(x.a, tmp[0..@intCast(n)]);
            while (std.mem.findScalar(u8, input.items, '\n')) |nl| {
                const line = try x.a.print("{s}{s}", .{ input.items[0..nl], sep });
                _ = sender.call("sendLine", .{ .pm_id = id, .line = line }) catch {};
                input.replaceRangeAssumeCapacity(0, nl + 1, &.{});
            }
        }
    }
}

/// pm2's env: every pm2_env key as `key: value`, with the app's environment
/// variables among them, since pm2 merges them into pm2_env. Values print as
/// JavaScript would turn them into strings.
fn printEnv(out: *Out, env: Value) !void {
    const w = out.w();
    var it = env.object.iterator();
    while (it.next()) |e| {
        if (std.mem.eql(u8, e.key_ptr.*, "env") and e.value_ptr.* == .object) {
            var vars = e.value_ptr.object.iterator();
            while (vars.next()) |v| try w.print("{s}: {s}\n", .{ v.key_ptr.*, if (v.value_ptr.* == .string) v.value_ptr.string else "" });
            continue;
        }
        try w.print("{s}: ", .{e.key_ptr.*});
        try writeJsString(w, e.value_ptr.*);
        try w.writeByte('\n');
    }
}

fn writeJsString(w: *std.Io.Writer, v: Value) !void {
    switch (v) {
        .string, .number_string => |s| try w.writeAll(s),
        .integer => |i| try w.print("{d}", .{i}),
        .float => |f| try w.print("{d}", .{f}),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .null => try w.writeAll("null"),
        .array => |arr| for (arr.items, 0..) |item, i| {
            if (i > 0) try w.writeByte(',');
            try writeJsString(w, item);
        },
        .object => try w.writeAll("[object Object]"),
    }
}

/// pm2's module commands for the built-in pm2-logrotate, editing
/// module_conf.json and telling a running daemon to reread it.
fn cmdModuleConf(x: Ctx, cmd: []const u8) !void {
    const a = x.a;
    const eq = std.mem.eql;
    const pos = x.p.positional.items;
    const w = x.out.w();
    var root = modconf.load(a, x.home.module_conf) catch return printErr("{s} is not valid JSON", .{x.home.module_conf});

    if (eq(u8, cmd, "install") or eq(u8, cmd, "module:install") or eq(u8, cmd, "uninstall") or eq(u8, cmd, "module:uninstall")) {
        if (pos.len == 0) return printErr("missing required argument 'module'", .{});
        if (!eq(u8, pos[0], logrotate.module_name)) return printErr("Unknown module {s}: rtz has only the built-in {s}", .{ pos[0], logrotate.module_name });
        const installing = eq(u8, cmd, "install") or eq(u8, cmd, "module:install");
        if (installing) {
            try modconf.install(a, &root);
        } else if (!try modconf.uninstall(a, &root)) {
            return printErr("Unknown module", .{});
        }
        try sys.mkdirP(a, x.home.root);
        try modconf.save(a, x.home.module_conf, root);
        if (installing) {
            var cl = try x.client();
            _ = try cl.call("reloadModuleConf", .{});
            msg("[Module] Module successfully installed and launched", .{});
            msg("[Module] Checkout module options: `$ rtz conf`", .{});
        } else {
            notifyDaemon(x);
            msg("[Module] Module {s} uninstalled", .{logrotate.module_name});
        }
        return;
    }

    if (eq(u8, cmd, "multiset")) {
        // pm2's multiset "key1 val1 key2 val2": set for each pair, then the
        // first key's module is shown.
        if (pos.len == 0) return printErr("missing required argument 'value'", .{});
        const words = try splitSerial(a, pos[0]);
        if (words.len == 0 or words.len % 2 != 0) return printErr("multiset needs key value pairs, as in \"key1 val1 key2 val2\"", .{});
        var i: usize = 0;
        while (i < words.len) : (i += 2) {
            _ = modconf.splitKey(a, words[i]) catch return printErr("invalid key {s}", .{words[i]});
            try modconf.set(a, &root, words[i], .{ .string = words[i + 1] });
        }
        try sys.mkdirP(a, x.home.root);
        try modconf.save(a, x.home.module_conf, root);
        notifyDaemon(x);
        const first = try modconf.splitKey(a, words[0]);
        return modconf.display(a, w, root, if (first.len > 1) first[0] else null);
    }

    const is_set = eq(u8, cmd, "set") or (eq(u8, cmd, "config") and pos.len >= 2);
    if (is_set or eq(u8, cmd, "unset")) {
        if (pos.len == 0) return printErr("missing required argument 'key'", .{});
        if (is_set and pos.len < 2) return printErr("missing required argument 'value'", .{});
        const parts = modconf.splitKey(a, pos[0]) catch return printErr("invalid key {s}", .{pos[0]});
        if (is_set) {
            if (try modconf.get(a, root, pos[0])) |old| if (old == .string and parts.len == 1)
                msg("Replacing current value key {s} by {s}", .{ pos[0], pos[1] });
            try modconf.set(a, &root, pos[0], .{ .string = pos[1] });
        } else _ = try modconf.unset(a, &root, pos[0]);
        try sys.mkdirP(a, x.home.root);
        try modconf.save(a, x.home.module_conf, root);
        notifyDaemon(x);
        if (is_set and parts.len > 1) msg("Setting changed", .{});
        return modconf.display(a, w, root, if (is_set and parts.len > 1) parts[0] else null);
    }

    // get, conf, config <key>: `conf` shows everything, as in pm2.
    const key: ?[]const u8 = if (pos.len > 0 and !eq(u8, cmd, "conf") and !eq(u8, pos[0], "all")) pos[0] else null;
    if (eq(u8, cmd, "config") and pos.len == 0) return printErr("missing required argument 'key'", .{});
    const k = key orelse return modconf.display(a, w, root, null);
    const parts = modconf.splitKey(a, k) catch return printErr("invalid key {s}", .{k});
    const value = try modconf.get(a, root, k) orelse return printErr("Unknown key", .{});
    if (parts.len == 1) {
        try modconf.display(a, w, root, k);
        return w.writeAll("Modules configuration. Copy/Paste line to edit values.\n");
    }
    msg("Value for module {s} key {s}: {s}", .{ parts[0], parts[1], try modconf.valueText(a, value) });
}

/// Splits multiset's argument as pm2's `(?:[^ "]+|"[^"]*")+` does: on
/// spaces, except inside double quotes, which are then removed (pm2 keeps
/// them in the stored value).
fn splitSerial(a: Allocator, s: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var quoted = false;
    var in_word = false;
    for (s) |ch| {
        if (ch == '"') {
            quoted = !quoted;
            in_word = true;
        } else if (ch == ' ' and !quoted) {
            if (in_word) try out.append(a, try cur.toOwnedSlice(a));
            in_word = false;
        } else {
            try cur.append(a, ch);
            in_word = true;
        }
    }
    if (in_word) try out.append(a, try cur.toOwnedSlice(a));
    return out.toOwnedSlice(a);
}

test "multiset splits pairs like pm2" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const got = try splitSerial(arena.allocator(), "pm2-logrotate:retain 5  app:msg \"a b\" x:\"\"");
    const want = [_][]const u8{ "pm2-logrotate:retain", "5", "app:msg", "a b", "x:" };
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |wv, g| try std.testing.expectEqualStrings(wv, g);
}

/// Makes a running daemon reread module_conf.json; one that is not running
/// reads it when it starts.
fn notifyDaemon(x: Ctx) void {
    var cl = (connect(x.a, x.home, false) catch return) orelse return;
    _ = cl.call("reloadModuleConf", .{}) catch {};
}

/// pm2's startup / uninstallStartup for systemd, openrc and launchd.
fn cmdStartup(x: Ctx, install: bool) !void {
    const a = x.a;
    const verb = if (install) "startup" else "unstartup";
    const path_env = x.env.get("PATH");
    const detected = try startup.detect(a, path_env);
    if (detected) |p| msg("Init System found: {s}", .{@tagName(p)}) else {
        sys.writeAll(2, sys.tag(.err));
        sys.writeAll(2, "Init system not found\n");
    }
    const pos = x.p.positional.items;
    const platform: startup.Platform = if (pos.len > 0) blk: {
        if (std.meta.stringToEnum(startup.Platform, pos[0])) |p| break :blk p;
        for (startup.unsupported) |u| if (std.mem.eql(u8, u, pos[0]))
            return printErr("Init system {s} is not supported by rtz yet; use systemd, openrc or launchd", .{pos[0]});
        return printErr("Unknown platform / init system name {s}", .{pos[0]});
    } else detected orelse return printErr("Init system not found", .{});
    if (detected != null and detected.? != platform) {
        msg("-----------------------------------------------------------", .{});
        msg(" RTZ detected {s} but you precised {s}", .{ @tagName(detected.?), @tagName(platform) });
        msg(" Please verify that your choice is indeed your init system", .{});
        msg(" If you arent sure, just run : rtz {s}", .{verb});
        msg("-----------------------------------------------------------", .{});
    }

    var exe_buf: [4096]u8 = undefined;
    const exe = try sys.selfExe(&exe_buf);
    const user = x.p.str("@user") orelse x.env.get("USER") orelse x.env.get("LOGNAME") orelse return printErr("cannot tell the user; pass -u <user>", .{});
    const user_home = x.env.get("HOME") orelse "/";
    const exe_dir = std.Io.Dir.path.dirname(exe) orelse "/";

    // systemd and openrc scripts live in /etc: print the command to rerun
    // with sudo, as pm2.
    if (platform != .launchd and c.getuid() != 0) {
        msg("To {s} the Startup Script, copy/paste the following command:", .{if (install) "setup" else "unsetup"});
        try x.out.w().print("sudo env PATH=$PATH:{s} {s} {s} {s} -u {s} --hp {s}{s}{s}\n", .{
            exe_dir,                                                          exe,                                verb, @tagName(platform), user, x.p.str("@hp") orelse user_home,
            if (x.p.str("@service_name") != null) " --service-name " else "", x.p.str("@service_name") orelse "",
        });
        x.out.flush();
        return printErr("You have to run this with elevated rights", .{});
    }

    const o: startup.Options = .{
        .user = user,
        // --hp names the user's home; the service uses its .rtz, as pm2's .pm2.
        .home = if (x.p.str("@hp")) |hp| try std.Io.Dir.path.resolveAlloc(a, &.{ x.cwd, hp, ".rtz" }) else x.home.root,
        .rtz = exe,
        .path_env = if (path_env) |p| (if (std.mem.find(u8, p, exe_dir) != null) p else try a.print("{s}:{s}", .{ p, exe_dir })) else exe_dir,
        .service_name = x.p.str("@service_name") orelse try startup.defaultServiceName(a, platform, user),
        .wait_ip = x.p.has("@wait_ip"),
    };
    const dest = try startup.destination(a, platform, o, x.p.str("@hp") orelse user_home);
    const cmds = try startup.commands(a, platform, install, o, dest);

    if (install) {
        const template = try startup.render(a, platform, o);
        try x.out.w().print("Platform {s}\nTemplate\n{s}\nTarget path\n{s}\nCommand list\n", .{ @tagName(platform), template, dest });
        for (cmds) |cmd| try x.out.w().print("  {s}\n", .{cmd});
        x.out.flush();
        msg("Writing init configuration in {s}", .{dest});
        if (std.Io.Dir.path.dirname(dest)) |dir| sys.mkdirP(a, dir) catch {};
        sys.writeFileAtomic(a, dest, template) catch return printErr("Failure when trying to write startup script {s}", .{dest});
        msg("Making script booting at startup...", .{});
    }
    for (cmds) |cmd| {
        msg("[-] Executing: {s}...", .{cmd});
        const code = try sys.runShell(a, cmd);
        if (code != 0) {
            if (install) return printErr("{s} failed with exit code {d}, see error above.", .{ cmd, code });
            sys.writeAll(2, sys.tag(.warn));
            sys.writeAll(2, "command failed, continuing\n");
            continue;
        }
        msg("[v] Command successfully executed.", .{});
    }
    if (install) {
        msg("+---------------------------------------+", .{});
        msg("Freeze a process list on reboot via:", .{});
        try x.out.w().writeAll("$ rtz save\n\n");
        x.out.flush();
        msg("Remove init script via:", .{});
        try x.out.w().print("$ rtz unstartup {s}\n", .{@tagName(platform)});
    } else msg("Init file disabled.", .{});
}

fn isNumber(s: []const u8) bool {
    _ = std.fmt.parseInt(u32, s, 10) catch return false;
    return true;
}

fn appOptions(x: Ctx, script: []const u8) !ObjectMap {
    var obj: ObjectMap = .empty;
    var it = x.p.opts.iterator();
    while (it.next()) |e| if (e.key_ptr.*[0] != '@') try obj.put(x.a, e.key_ptr.*, e.value_ptr.*);
    try obj.put(x.a, "script", .{ .string = script });
    if (x.p.script_args) |sa| {
        var arr: std.json.Array = .init(x.a);
        for (sa) |s| try arr.append(.{ .string = s });
        try obj.put(x.a, "args", .{ .array = arr });
    }
    return obj;
}

fn resolveOrReport(x: Ctx, obj: ObjectMap) !app.AppConfig {
    return config.resolve(x.a, obj, x.configCtx()) catch |e| switch (e) {
        error.Invalid => printErr("{s}", .{config.err_msg}),
        else => e,
    };
}

fn reportIds(action: []const u8, target: []const u8, list: Value) void {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    for (list.array.items, 0..) |p, i| w.print("{s}{d}", .{ if (i > 0) ", " else "", fint(p, "pm_id") }) catch {};
    msg("Applying action {s} on app [{s}](ids: [ {s} ])", .{ action, target, w.buffered() });
    for (list.array.items) |p| {
        msg("[{s}]({d}) ✓", .{ fstr(p, "name"), fint(p, "pm_id") });
        opts.act(fint(p, "pm_id"));
    }
    // As pm2: the cron still starts a stopped app.
    if (std.mem.eql(u8, action, "stopProcessId")) for (list.array.items) |p| {
        const cron = fstr(field(p, "pm2_env"), "cron_restart");
        if (cron.len > 0) config.warn("App {s} stopped but CRON RESTART is still UP {s}", .{ fstr(p, "name"), cron });
    };
}

/// Params of a restart or reload by name or id. With --update-env they carry
/// the client's environment, which the daemon merges into the app's, and a
/// --filter-env that replaces the one the app was started with.
const RestartParams = struct { target: []const u8, watch: bool, update_env: ?Value = null, filter_env: ?Value = null };

fn restartParams(x: Ctx, target: []const u8) !RestartParams {
    var r: RestartParams = .{ .target = target, .watch = x.p.has("watch") };
    if (!x.p.has("@update_env")) return r;
    var env: ObjectMap = .empty;
    var it = x.env.iterator();
    while (it.next()) |e| try env.put(x.a, e.key_ptr.*, .{ .string = e.value_ptr.* });
    r.update_env = .{ .object = env };
    if (x.p.opts.get("filter_env") != null)
        r.filter_env = (config.getFilterEnv(x.p.opts) catch return printErr("{s}", .{config.err_msg})) orelse .{ .bool = false };
    return r;
}

/// Records the started processes for --attach.
fn started(list: Value) void {
    if (list == .array) for (list.array.items) |p| opts.act(fint(p, "pm_id"));
}

fn cmdStart(x: Ctx) !void {
    const pos = x.p.positional.items;
    if (pos.len == 0) {
        // pm2 falls back to ecosystem.config.js in the current directory.
        for ([_][]const u8{ "ecosystem.config.js", "ecosystem.config.cjs", "ecosystem.json", "ecosystem.yml", "ecosystem.yaml" }) |f| {
            const full = try std.Io.Dir.path.join(x.a, &.{ x.cwd, f });
            if (sys.exists(try sys.dupeZ(x.a, full))) return startConfig(x, f, "start");
        }
        return printErr("missing required argument 'name|namespace|file|ecosystem|id'", .{});
    }
    var cl = try x.client();
    for (pos) |target| {
        if (config.isConfigFile(target) or std.mem.eql(u8, target, "-")) {
            try startConfig(x, target, "start");
            continue;
        }
        const list = try cl.call("list", .{});
        const looks_like_script = std.mem.findScalar(u8, target, '/') != null or std.Io.Dir.path.extension(target).len > 0;
        if (isNumber(target) or (!looks_like_script and existsTarget(list, target))) {
            const res = try cl.call("restart", try restartParams(x, target));
            reportIds("restartProcessId", target, res);
            msg("Process successfully started", .{});
            continue;
        }
        const cfg = try resolveOrReport(x, try appOptions(x, target));
        var managed: ?Value = null;
        for (list.array.items) |p| {
            const e = field(p, "pm2_env");
            if (std.mem.eql(u8, fstr(e, "pm_exec_path"), cfg.pm_exec_path) and std.mem.eql(u8, fstr(p, "name"), cfg.name)) managed = p;
        }
        if (managed) |p| {
            const status = fstr(field(p, "pm2_env"), "status");
            if (std.mem.eql(u8, status, "stopped") or std.mem.eql(u8, status, "stopping") or std.mem.eql(u8, status, "errored")) {
                const res = try cl.call("restart", try restartParams(x, try x.a.print("{d}", .{fint(p, "pm_id")})));
                reportIds("restartProcessId", cfg.name, res);
                msg("Process successfully started", .{});
                continue;
            }
            if (!x.p.has("@force")) return printErr("Script already launched, add -f option to force re-execution", .{});
        }
        if (x.p.has("@write")) {
            // pm2's -w/--write: the resolved config as <name>-pm2.json.
            const dst = try std.Io.Dir.path.join(x.a, &.{ x.env.get("PWD") orelse x.cwd, try x.a.print("{s}-pm2.json", .{cfg.name}) });
            msg("Writing configuration to {s}", .{try Style.blue.paint(x.a, sys.color, dst)});
            try sys.writeFileAtomic(x.a, dst, try std.json.Stringify.valueAlloc(x.a, cfg, .{ .whitespace = .indent_2 }));
        }
        msg("Starting {s} in {s} ({d} instance{s})", .{ cfg.pm_exec_path, cfg.exec_mode, cfg.instances, if (cfg.instances > 1) "s" else "" });
        started(try cl.call("start", .{ .config = cfg }));
        msg("Done.", .{});
    }
    if (!x.p.has("@silent")) try printList(x.a, x.out, try cl.call("list", .{}), x.env);
}

/// pm2's serve: a static file server for [path] (default .) on [port]
/// (default 8080), run as an app named static-page-server-<port>.
fn cmdServe(x: Ctx) !void {
    const pos = x.p.positional.items;
    const port = x.env.get("PM2_SERVE_PORT") orelse (if (pos.len > 1) pos[1] else null) orelse x.p.str("port") orelse "8080";
    _ = std.fmt.parseInt(u16, port, 10) catch return printErr("invalid port {s}", .{port});
    const dir = try std.Io.Dir.path.resolveAlloc(x.a, &.{ x.cwd, x.env.get("PM2_SERVE_PATH") orelse (if (pos.len > 0) pos[0] else ".") });
    var exe_buf: [4096]u8 = undefined;
    var obj = try appOptions(x, try sys.selfExe(&exe_buf));
    _ = obj.orderedRemove("port");
    var args: std.json.Array = .init(x.a);
    try args.append(.{ .string = "__serve" });
    try obj.put(x.a, "args", .{ .array = args });
    try obj.put(x.a, "interpreter", .{ .string = "none" });
    try obj.put(x.a, "cwd", .{ .string = dir });
    if (x.p.str("name") == null) try obj.put(x.a, "name", .{ .string = try x.a.print("static-page-server-{s}", .{port}) });
    var env: ObjectMap = .empty;
    if (obj.get("env")) |e| if (e == .object) {
        env = e.object;
    };
    try env.put(x.a, "PM2_SERVE_PORT", .{ .string = port });
    try env.put(x.a, "PM2_SERVE_PATH", .{ .string = dir });
    try env.put(x.a, "PM2_SERVE_SPA", .{ .string = if (x.p.has("@spa")) "true" else "false" });
    try env.put(x.a, "PM2_SERVE_FTP", .{ .string = if (x.p.has("@ftp")) "true" else "false" });
    if (x.p.str("@basic_auth_username")) |u| if (x.p.str("@basic_auth_password")) |pw| {
        try env.put(x.a, "PM2_SERVE_BASIC_AUTH", .{ .string = "true" });
        try env.put(x.a, "PM2_SERVE_BASIC_AUTH_USERNAME", .{ .string = u });
        try env.put(x.a, "PM2_SERVE_BASIC_AUTH_PASSWORD", .{ .string = pw });
    };
    try obj.put(x.a, "env", .{ .object = env });
    const cfg = try resolveOrReport(x, obj);
    var cl = try x.client();
    const list = try cl.call("list", .{});
    if (existsTarget(list, cfg.name)) {
        // As pm2's start of a known name: restart it, here with the new options.
        reportIds("restartProcessId", cfg.name, try cl.call("restart", .{ .target = cfg.name, .config = cfg }));
    } else {
        msg("Starting {s} in {s} ({d} instance{s})", .{ cfg.pm_exec_path, cfg.exec_mode, cfg.instances, if (cfg.instances > 1) "s" else "" });
        started(try cl.call("start", .{ .config = cfg }));
        msg("Done.", .{});
    }
    msg("Serving {s} on port {s}", .{ dir, port });
    if (!x.p.has("@silent")) try printList(x.a, x.out, try cl.call("list", .{}), x.env);
}

/// pm2's report: daemon, client and system facts, the process list and the
/// end of the daemon log, between ``` fences for a GitHub issue.
fn cmdReport(x: Ctx, argv: []const []const u8) !void {
    const a = x.a;
    const color = sys.color;
    const w = x.out.w();
    var cl = try x.client();
    const rep = cl.call("getReport", .{}) catch null;
    var tb: [64]u8 = undefined;
    try w.writeAll("\n\n\n```\n");
    try fmtTitle(w, "RTZ report");
    try fmtField(w, "Date", timefmt.isoUtc(&tb, sys.realtimeMs()));
    try w.writeAll(fmt_sep ++ "\n");
    if (rep) |r| {
        try fmtTitle(w, try Style.bold_blue.paint(a, color, "Daemon"));
        try fmtField(w, "rtzd version", fstr(r, "version"));
        try fmtField(w, "rtz path", fstr(r, "path"));
        try fmtField(w, "argv", try jsArray(a, field(r, "argv")));
        try fmtField(w, "user", fstr(r, "user"));
        try fmtField(w, "uid", try a.print("{d}", .{fint(r, "uid")}));
        try fmtField(w, "gid", try a.print("{d}", .{fint(r, "gid")}));
        try fmtField(w, "pid", try a.print("{d}", .{fint(r, "pid")}));
        try fmtField(w, "uptime", try a.print("{d}min", .{@divFloor(sys.realtimeMs() - fint(r, "started_at"), 60_000)}));
    }
    try w.writeAll(fmt_sep ++ "\n");
    try fmtTitle(w, try Style.bold_blue.paint(a, color, "CLI"));
    var exe_buf: [4096]u8 = undefined;
    const exe = try sys.selfExe(&exe_buf);
    try fmtField(w, "local rtz", daemon.version);
    try fmtField(w, "rtz path", exe);
    var args: std.json.Array = .init(a);
    try args.append(.{ .string = exe });
    for (argv) |s| try args.append(.{ .string = s });
    try fmtField(w, "argv", try jsArray(a, .{ .array = args }));
    try fmtField(w, "user", x.env.get("USER") orelse x.env.get("LNAME") orelse x.env.get("USERNAME") orelse "");
    try fmtField(w, "uid", try a.print("{d}", .{c.geteuid()}));
    try fmtField(w, "gid", try a.print("{d}", .{c.getegid()}));
    try w.writeAll(fmt_sep ++ "\n");
    try fmtTitle(w, try Style.bold_blue.paint(a, color, "System info"));
    var uts: c.utsname = undefined;
    _ = c.uname(&uts);
    const machine = std.mem.sliceTo(&uts.machine, 0);
    try fmtField(w, "arch", if (std.mem.eql(u8, machine, "x86_64")) "x64" else if (std.mem.eql(u8, machine, "aarch64")) "arm64" else machine);
    try fmtField(w, "platform", @tagName(@import("builtin").os.tag));
    try fmtField(w, "type", std.mem.sliceTo(&uts.sysname, 0));
    try fmtField(w, "cpus", cpuModel(a) orelse "unknown");
    try fmtField(w, "cpus nb", try a.print("{d}", .{sys.cpuCount()}));
    if (sysmetrics.ram(a, x.env)) |r| {
        try fmtField(w, "freemem", try a.print("{d}", .{r.available}));
        try fmtField(w, "totalmem", try a.print("{d}", .{r.total}));
    }
    try fmtField(w, "home", x.env.get("HOME") orelse "");
    try fmtField(w, "rtz home", x.home.root);
    try w.writeAll(fmt_sep ++ "\n");
    try fmtTitle(w, try Style.bold_blue.paint(a, color, "RTZ list"));
    try printList(a, x.out, try cl.call("list", .{}), x.env);
    try w.writeAll(fmt_sep ++ "\n");
    try fmtTitle(w, try Style.bold_blue.paint(a, color, "Daemon logs"));
    const log = try tail(a, x.home.log_file, 20);
    if (log.len > 0) {
        try w.print("{s}\n", .{try Style.gray.paint(a, color, try a.print("{s} last 20 lines:", .{x.home.log_file}))});
        var it = std.mem.splitScalar(u8, log, '\n');
        while (it.next()) |line| try w.print("{s}{s}\n", .{ try Style.blue.paint(a, color, "RTZ        | "), line });
        try w.writeByte('\n');
    }
    try w.writeAll("```\n\n");
    try w.print("{s}\n\n", .{try Style.bold_green.paint(a, color, "Please copy/paste the above report in your issue on https://github.com/thekorn/run-that-zig/issues")});
}

/// pm2's lib/tools/fmt.js.
const fmt_sep = "===============================================================================";
const fmt_line = "-------------------------------------------------------------------------------";

fn fmtTitle(w: *std.Io.Writer, title: []const u8) !void {
    // As pm2, the title's color codes count toward its length.
    const len = title.len + 5;
    try w.print("--- {s} {s}\n", .{ title, if (len < fmt_line.len) fmt_line[len..] else "" });
}

fn fmtField(w: *std.Io.Writer, key: []const u8, value: []const u8) !void {
    try w.writeAll(key);
    for (key.len..20) |_| try w.writeByte(' ');
    try w.print(" : {s}\n", .{value});
}

/// An array as console.log prints one inside a string: items joined by ",".
fn jsArray(a: Allocator, v: Value) ![]const u8 {
    if (v != .array) return "";
    var aw: std.Io.Writer.Allocating = .init(a);
    for (v.array.items, 0..) |item, i| try aw.writer.print("{s}{s}", .{ if (i > 0) "," else "", if (item == .string) item.string else "" });
    return aw.written();
}

fn cpuModel(a: Allocator) ?[]const u8 {
    if (@import("builtin").os.tag == .linux) {
        const text = sys.readFileAlloc(a, "/proc/cpuinfo", 1 << 20) catch return null;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| if (std.mem.startsWith(u8, line, "model name")) {
            const colon = std.mem.findScalar(u8, line, ':') orelse continue;
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        };
        return null;
    }
    const exe = (sys.which(a, "sysctl", "/usr/sbin:/usr/bin:/sbin") catch return null) orelse return null;
    return std.mem.trim(u8, sys.captureOutput(a, &.{ exe, "-n", "machdep.cpu.brand_string" }) catch return null, " \n");
}

fn existsTarget(list: Value, target: []const u8) bool {
    if (std.mem.eql(u8, target, "all")) return list.array.items.len > 0;
    for (list.array.items) |p| {
        if (std.mem.eql(u8, fstr(p, "name"), target)) return true;
        if (std.mem.eql(u8, fstr(field(p, "pm2_env"), "namespace"), target)) return true;
    }
    return false;
}

/// start/restart/reload/stop/delete with an ecosystem file.
/// `file` "-" reads the JSON from stdin, as pm2's start/restart/stop/delete -.
fn startConfig(x: Ctx, file: []const u8, action: []const u8) !void {
    const from_stdin = std.mem.eql(u8, file, "-");
    const root = if (from_stdin) blk: {
        const text = sys.readFileAlloc(x.a, "/dev/stdin", 16 * 1024 * 1024) catch return printErr("Could not read stdin", .{});
        break :blk std.json.parseFromSliceLeaky(Value, x.a, text, .{}) catch return printErr("stdin is not valid JSON", .{});
    } else config.loadFile(x.a, file, x.configCtx()) catch |e| switch (e) {
        error.Invalid => return printErr("{s}", .{config.err_msg}),
        else => return e,
    };
    const apps = config.appsOf(&root) catch return printErr("{s}", .{config.err_msg});
    // Unlike pm2, a relative `cwd` in the file resolves against the file's
    // folder, so the file starts the same from any directory (or the Finder).
    const dir = std.Io.Dir.path.dirname(try std.Io.Dir.path.resolveAlloc(x.a, &.{ x.cwd, file })) orelse "/";
    var only: ?[]const u8 = x.p.str("@only");
    var cl = try x.client();
    const list = try cl.call("list", .{});
    const eq = std.mem.eql;
    const reload = eq(u8, action, "reload") or eq(u8, action, "startOrReload") or eq(u8, action, "startOrGracefulReload");
    for (apps) |entry| {
        if (entry != .object) return printErr("each app must be an object", .{});
        var obj = entry.object;
        if (obj.get("cwd")) |v| {
            if (v == .string and !std.Io.Dir.path.isAbsolute(v.string) and !std.mem.startsWith(u8, v.string, "~"))
                try obj.put(x.a, "cwd", .{ .string = try std.Io.Dir.path.join(x.a, &.{ dir, v.string }) });
        }
        // CLI options apply on top of the file, as in pm2.
        var it = x.p.opts.iterator();
        while (it.next()) |e| if (e.key_ptr.*[0] != '@') try obj.put(x.a, e.key_ptr.*, e.value_ptr.*);
        const cfg = try resolveOrReport(x, obj);
        if (only) |o| {
            var keep = false;
            var names = std.mem.tokenizeAny(u8, o, ", ");
            while (names.next()) |n| keep = keep or eq(u8, n, cfg.name);
            if (!keep) continue;
        }
        const running = existsTarget(list, cfg.name);
        // As pm2's actionFromJson, a restart from stdin skips apps not running.
        if (from_stdin and !running and (eq(u8, action, "restart") or eq(u8, action, "reload"))) continue;
        if (eq(u8, action, "stop") or eq(u8, action, "delete")) {
            if (!running) {
                config.warn("Process {s} not found", .{cfg.name});
                continue;
            }
            const res = try cl.call(action, .{ .target = cfg.name });
            reportIds(if (eq(u8, action, "stop")) "stopProcessId" else "deleteProcessId", cfg.name, res);
        } else if (running) {
            const res = try cl.call(if (reload) "reload" else "restart", .{ .target = cfg.name, .config = cfg });
            reportIds(if (reload) "reloadProcessId" else "restartProcessId", cfg.name, res);
        } else {
            if (eq(u8, action, "restart") or eq(u8, action, "reload")) config.warn("Applications {s} not running, starting...", .{cfg.name});
            started(try cl.call("start", .{ .config = cfg }));
            msg("App [{s}] launched ({d} instances)", .{ cfg.name, cfg.instances });
        }
    }
    only = null;
    try printList(x.a, x.out, try cl.call("list", .{}), x.env);
}

fn cmdAction(x: Ctx, method: []const u8, action: []const u8) !void {
    const pos = x.p.positional.items;
    if (pos.len == 0) return printErr("missing required argument 'id|name|namespace|all|json|stdin'", .{});
    var cl = try x.client();
    for (pos) |target| {
        if (config.isConfigFile(target) or std.mem.eql(u8, target, "-")) {
            try startConfig(x, target, method);
            return;
        }
        const restart = std.mem.eql(u8, method, "restart") or std.mem.eql(u8, method, "reload");
        if (restart and x.p.str("@env") != null)
            return printErr("Using --env [env] without passing the ecosystem.config.js does not work", .{});
        if (restart and !x.p.has("@update_env")) {
            try x.out.w().print("{s}\n", .{try Style.bold_blue.paint(x.a, sys.color, "Use --update-env to update environment variables")});
            x.out.flush();
        }
        // `stop --watch` stops watching; `restart --watch` starts watching.
        const res = try cl.call(method, try restartParams(x, target));
        reportIds(action, target, res);
    }
    try printList(x.a, x.out, try cl.call("list", .{}), x.env);
}

/// The last `n` lines of a file.
pub fn tail(a: Allocator, path: []const u8, n: usize) ![]const u8 {
    const z = try sys.dupeZ(a, path);
    const fd = c.open(z.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return "";
    defer sys.close(fd);
    const size = c.lseek(fd, 0, c.SEEK.END);
    if (size <= 0) return "";
    const want: usize = @intCast(@min(size, @as(c.off_t, @intCast(@max(n, 1) * 4096))));
    _ = c.lseek(fd, size - @as(c.off_t, @intCast(want)), c.SEEK.SET);
    const buf = try a.alloc(u8, want);
    var got: usize = 0;
    while (got < want) {
        const r = c.read(fd, buf[got..].ptr, want - got);
        if (r <= 0) break;
        got += @intCast(r);
    }
    var data = buf[0..got];
    if (data.len > 0 and data[data.len - 1] == '\n') data = data[0 .. data.len - 1];
    var count: usize = 0;
    var i = data.len;
    while (i > 0) : (i -= 1) {
        if (data[i - 1] == '\n') {
            count += 1;
            if (count == n) return data[i..];
        }
    }
    return data;
}

fn cmdLogs(x: Ctx) !void {
    const pos = x.p.positional.items;
    const target = if (pos.len > 0) pos[0] else "all";
    const lines = if (x.p.str("@lines")) |l| std.fmt.parseInt(usize, l, 10) catch return printErr("invalid --lines {s}", .{l}) else 15;
    const raw = x.p.has("@raw");
    const want_out = !x.p.has("@err");
    const want_err = !x.p.has("@out");
    // As pm2, both only apply to streamed lines.
    const timestamp: ?[]const u8 = if (x.p.opts.get("@timestamp")) |v| switch (v) {
        .string => |s| s,
        .bool => |b| if (b) "YYYY-MM-DD-HH:mm:ss" else null,
        else => null,
    } else null;
    const hl: Highlight = .{ .text = x.p.str("@highlight"), .color = sys.color };
    // As pm2: --nostream wins, and --json/--format only stream new output.
    if (!x.p.has("@nostream") and (x.p.has("@json") or x.p.has("@format")))
        return streamStructured(x, target, x.p.has("@json"), want_out, want_err, hl);
    var cl = try x.client();
    // pm2's `/pattern/` target: every app whose name matches.
    const re = regex.fromTarget(x.a, target);
    var procs = if (std.mem.eql(u8, target, "all") or re != null) try cl.call("list", .{}) else try cl.call("describe", .{ .target = target });
    if (re) |r| {
        var kept: std.json.Array = .init(x.a);
        for (procs.array.items) |p| if (r.matches(x.a, fstr(p, "name"))) try kept.append(p);
        procs = .{ .array = kept };
    }

    var name_w: usize = 0;
    for (procs.array.items) |p| name_w = @max(name_w, fstr(p, "name").len);
    if (!raw and lines > 0) {
        const head = try x.a.print("[TAILING] Tailing last {d} lines for [{s}] process{s} (change the value with --lines option)", .{ lines, target, if (std.mem.eql(u8, target, "all")) "es" else "" });
        try x.out.w().print("{s}\n", .{try Style.bold_gray.paint(x.a, hl.color, head)});
    }
    for (procs.array.items) |p| {
        const e = field(p, "pm2_env");
        for ([_]struct { bool, []const u8 }{ .{ want_out, "pm_out_log_path" }, .{ want_err, "pm_err_log_path" } }) |s| {
            if (!s[0] or lines == 0) continue;
            const path = fstr(e, s[1]);
            if (!raw) try x.out.w().print("{s}\n", .{try Style.gray.paint(x.a, hl.color, try x.a.print("{s} last {d} lines:", .{ path, lines }))});
            const text = try tail(x.a, path, lines);
            if (text.len == 0) continue;
            var it = std.mem.splitScalar(u8, text, '\n');
            const is_err = std.mem.eql(u8, s[1], "pm_err_log_path");
            while (it.next()) |line| try writeLogLine(x.out.w(), raw, fint(p, "pm_id"), fstr(p, "name"), name_w, line, .{ .color = hl.color }, is_err);
        }
    }
    x.out.flush();
    if (x.p.has("@nostream")) return;

    var ids: std.ArrayList(i64) = .empty;
    for (procs.array.items) |p| try ids.append(x.a, fint(p, "pm_id"));
    _ = try cl.call("subscribe", .{});
    var partial: std.ArrayList(u8) = .empty;
    while (try cl.readMessage()) |ev| {
        if (!std.mem.eql(u8, fstr(ev, "event"), "log")) continue;
        const id = fint(ev, "pm_id");
        if (re) |r| {
            // As pm2's stream, apps started later match too.
            if (!r.matches(x.a, fstr(ev, "name"))) continue;
        } else if (!std.mem.eql(u8, target, "all") and std.mem.findScalar(i64, ids.items, id) == null) continue;
        const is_err = std.mem.eql(u8, fstr(ev, "stream"), "err");
        if ((is_err and !want_err) or (!is_err and !want_out)) continue;
        partial.clearRetainingCapacity();
        try partial.appendSlice(x.a, fstr(ev, "data"));
        var data = partial.items;
        if (data.len > 0 and data[data.len - 1] == '\n') data = data[0 .. data.len - 1];
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |line| {
            if (!raw) if (timestamp) |ts| {
                const w = x.out.w();
                if (hl.color) try w.writeAll("\x1b[2m\x1b[90m");
                try timefmt.format(w, ts, timefmt.localParts(sys.realtimeMs()));
                try w.writeAll(if (hl.color) "\x1b[39m\x1b[22m " else " ");
            };
            try writeLogLine(x.out.w(), raw, id, fstr(ev, "name"), @max(name_w, fstr(ev, "name").len), line, if (raw) .{} else hl, is_err);
        }
        x.out.flush();
    }
}

/// pm2's Log.jsonStream and Log.formatStream. Apps match by name or pm_id
/// when each event arrives, so apps started later are included.
fn streamStructured(x: Ctx, target: []const u8, json: bool, want_out: bool, want_err: bool, hl: Highlight) !void {
    var cl = try x.client();
    _ = try cl.call("subscribe", .{});
    const w = x.out.w();
    const eq = std.mem.eql;
    const re = regex.fromTarget(x.a, target);
    var tb: [64]u8 = undefined;
    while (try cl.readMessage()) |ev| {
        const at = if (field(ev, "at") == .integer) fint(ev, "at") else sys.realtimeMs();
        const name = fstr(ev, "name");
        const kind = fstr(ev, "event");
        if (json and eq(u8, kind, "process")) {
            // Status changes of every app, as pm2 prints them unfiltered.
            var js: std.json.Stringify = .{ .writer = w };
            try js.beginObject();
            try js.objectField("timestamp");
            try js.write(timefmt.isoUtc(&tb, at));
            try js.objectField("type");
            try js.write("process_event");
            try js.objectField("status");
            try js.write(fstr(ev, "type"));
            try js.objectField("app_name");
            try js.write(name);
            try js.endObject();
            try w.writeByte('\n');
            x.out.flush();
            continue;
        }
        if (!eq(u8, kind, "log")) continue;
        const id = fint(ev, "pm_id");
        if (re) |r| {
            if (!r.matches(x.a, name)) continue;
        } else if (!eq(u8, target, "all") and !eq(u8, target, name) and (std.fmt.parseInt(i64, target, 10) catch -1) != id) continue;
        const is_err = eq(u8, fstr(ev, "stream"), "err");
        const data = fstr(ev, "data");
        if (json) {
            // One object per chunk with its line breaks removed, as pm2 does.
            var message: std.ArrayList(u8) = .empty;
            for (data) |ch| if (ch != '\n' and ch != '\r') try message.append(x.a, ch);
            var js: std.json.Stringify = .{ .writer = w };
            try js.beginObject();
            try js.objectField("message");
            try js.write(message.items);
            try js.objectField("timestamp");
            try js.write(timefmt.isoUtc(&tb, at));
            try js.objectField("type");
            try js.write(if (is_err) "err" else "out");
            try js.objectField("process_id");
            try js.write(id);
            try js.objectField("app_name");
            try js.write(name);
            try js.endObject();
            try w.writeByte('\n');
        } else {
            if ((is_err and !want_err) or (!is_err and !want_out)) continue;
            var it = std.mem.splitScalar(u8, data, '\n');
            while (it.next()) |line| {
                if (line.len == 0) continue;
                try w.writeAll("timestamp=");
                try timefmt.format(w, "YYYY-MM-DD-HH:mm:ssZZ", timefmt.localParts(at));
                try w.print(" app={s} id={d} type={s} message=", .{ name, id, if (is_err) "error" else "out" });
                try hl.write(w, line);
                try w.writeByte('\n');
            }
        }
        x.out.flush();
    }
}

/// pm2's --highlight: the first occurrence gets a bright black background
/// (ansis' bgBlackBright), only when colors are on, as ansis decides.
const Highlight = struct {
    text: ?[]const u8 = null,
    color: bool = false,

    fn write(hl: Highlight, w: *std.Io.Writer, line: []const u8) !void {
        const t = hl.text orelse return w.writeAll(line);
        const i = (if (hl.color and t.len > 0) std.mem.find(u8, line, t) else null) orelse return w.writeAll(line);
        try w.print("{s}\x1b[100m{s}\x1b[49m{s}", .{ line[0..i], t, line[i + t.len ..] });
    }
};

/// Colors as ansis turns them on: NO_COLOR disables, FORCE_COLOR (other
/// than 0) enables, otherwise only on a terminal.
fn useColor(env: *const std.process.Environ.Map) bool {
    if (env.get("NO_COLOR")) |v| if (v.len > 0) return false;
    if (env.get("FORCE_COLOR")) |v| return !std.mem.eql(u8, v, "0") and !std.mem.eql(u8, v, "false");
    return c.isatty(1) != 0;
}

/// `hl.color` also colors the prefix, green for stdout and red for stderr,
/// as pm2 does; `hl.text` set to null highlights nothing.
fn writeLogLine(w: *std.Io.Writer, raw: bool, id: i64, name: []const u8, name_w: usize, line: []const u8, hl: Highlight, is_err: bool) !void {
    if (!raw) {
        const st: Style = if (!hl.color) .{ .open = "", .close = "" } else if (is_err) .red else .green;
        try w.print("{s}{d}|{s}", .{ st.open, id, name });
        for (name.len..name_w) |_| try w.writeByte(' ');
        try w.print(" | {s}", .{st.close});
    }
    try hl.write(w, line);
    try w.writeByte('\n');
}

test "parseArgs maps pm2 options and script args" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try parseArgs(a, &.{ "app.js", "-n", "web", "--max-restarts=3", "--no-autorestart", "--time", "--stop-exit-codes", "0,2", "--", "--port", "80" });
    try std.testing.expectEqualStrings("app.js", p.positional.items[0]);
    try std.testing.expectEqualStrings("web", p.str("name").?);
    try std.testing.expectEqualStrings("3", p.str("max_restarts").?);
    try std.testing.expect(!p.opts.get("autorestart").?.bool);
    try std.testing.expect(p.has("time"));
    try std.testing.expectEqual(@as(usize, 2), p.opts.get("stop_exit_codes").?.array.items.len);
    try std.testing.expectEqualStrings("--port", p.script_args.?[0]);
    try std.testing.expectError(error.Reported, parseArgs(a, &.{"--bogus"}));
    const sc = try parseArgs(a, &.{ "web", "-1", "-i", "max" });
    try std.testing.expectEqualStrings("-1", sc.positional.items[1]);
    try std.testing.expectEqualStrings("max", sc.str("instances").?);
    const w = try parseArgs(a, &.{ "app.js", "--watch=src,lib", "--watch-delay", "1.5", "--ignore-watch", "logs" });
    try std.testing.expectEqualStrings("src,lib", w.str("watch").?);
    try std.testing.expectEqual(@as(i64, 1500), w.opts.get("watch_delay").?.integer);
    try std.testing.expect((try parseArgs(a, &.{ "--watch", "x" })).has("watch"));
    try std.testing.expectEqual(@as(i64, 250), (try parseArgs(a, &.{"--watch-delay=250ms"})).opts.get("watch_delay").?.integer);
}

test "parseArgs handles each option kind and post-processing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // optional_next: inline value, the next word, or true before another option.
    const l = try parseArgs(a, &.{ "-l", "all.log", "--filter-env=NODE_,SECRET", "-x" });
    try std.testing.expectEqualStrings("all.log", l.str("log_file").?);
    try std.testing.expect(l.opts.get("execute_command").?.bool);
    const fe = l.opts.get("filter_env").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), fe.len);
    try std.testing.expectEqualStrings("SECRET", fe[1].string);
    const bare = try parseArgs(a, &.{ "--log", "--time", "--filter-env", "-" });
    try std.testing.expect(bare.opts.get("log_file").?.bool);
    try std.testing.expect(bare.has("time"));
    try std.testing.expect(bare.opts.get("filter_env").?.bool);
    try std.testing.expectEqualStrings("-", bare.positional.items[0]);
    try std.testing.expect(!(try parseArgs(a, &.{"--filter-env=false"})).has("filter_env"));
    try std.testing.expect((try parseArgs(a, &.{"--filter-env=true"})).opts.get("filter_env").?.bool);
    // optional: a bare flag is true, an inline value is kept.
    try std.testing.expect((try parseArgs(a, &.{"--watch"})).opts.get("watch").?.bool);
    // Short options are single letters; a cluster like -fx is unknown.
    try std.testing.expectError(error.Reported, parseArgs(a, &.{"-fx"}));
    try std.testing.expectError(error.Reported, parseArgs(a, &.{ "app.js", "--name" }));
    try std.testing.expectError(error.Reported, parseArgs(a, &.{"--watch-delay=soon"}));
    try std.testing.expectError(error.Reported, parseArgs(a, &.{"--watch-delay=xms"}));
    // A lone "-" and "--" end handling differently: "-" is positional.
    const end = try parseArgs(a, &.{ "--", "-n", "x" });
    try std.testing.expectEqual(@as(usize, 0), end.positional.items.len);
    try std.testing.expectEqual(@as(usize, 2), end.script_args.?.len);
    try std.testing.expect(end.str("name") == null);
}

test "field, fstr and fint read loosely typed JSON" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const v = try std.json.parseFromSliceLeaky(Value, arena.allocator(), "{\"id\": 3, \"up\": 12.9, \"name\": \"web\", \"n\": null}", .{});
    try std.testing.expectEqual(@as(i64, 3), fint(v, "id"));
    try std.testing.expectEqual(@as(i64, 12), fint(v, "up"));
    try std.testing.expectEqual(@as(i64, 0), fint(v, "name"));
    try std.testing.expectEqual(@as(i64, 0), fint(v, "missing"));
    try std.testing.expectEqualStrings("web", fstr(v, "name"));
    try std.testing.expectEqualStrings("", fstr(v, "id"));
    try std.testing.expect(field(.{ .integer = 1 }, "id") == .null);
    try std.testing.expect(field(v, "n") == .null);
}

test "pm2 number formatting" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("59s", try since(a, 59_999));
    try std.testing.expectEqualStrings("2m", try since(a, 150_000));
    try std.testing.expectEqualStrings("3D", try since(a, 3 * 86_400_000 + 5));
    try std.testing.expectEqualStrings("0s", try since(a, -5));
    try std.testing.expectEqualStrings("5h", try since(a, 5 * 3_600_000));
    try std.testing.expectEqualStrings("2M", try since(a, 61 * 86_400_000));
    try std.testing.expectEqualStrings("1Y", try since(a, 400 * 86_400_000));
    try std.testing.expectEqualStrings("0b", try bytes(a, 0));
    try std.testing.expectEqualStrings("512b", try bytes(a, 512));
    try std.testing.expectEqualStrings("1.5kb", try bytes(a, 1536));
    try std.testing.expectEqualStrings("30.0mb", try bytes(a, 30 * 1024 * 1024));
}
