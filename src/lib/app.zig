//! The resolved application config the client sends to the daemon and the
//! daemon stores in its dump. Field names follow pm2's `pm2_env` so `jlist`
//! output and dump files look like pm2's.
const std = @import("std");

pub const Status = enum {
    launching,
    online,
    stopping,
    stopped,
    errored,
    @"waiting restart",
};

pub const AppConfig = struct {
    name: []const u8,
    namespace: []const u8 = "default",
    pm_exec_path: []const u8,
    pm_cwd: []const u8,
    /// Absolute interpreter path, or "none" to execute pm_exec_path directly.
    exec_interpreter: []const u8 = "none",
    node_args: []const []const u8 = &.{},
    args: []const []const u8 = &.{},
    env: std.json.ArrayHashMap([]const u8) = .{},
    autorestart: bool = true,
    max_restarts: u32 = 16,
    min_uptime: u64 = 1000,
    restart_delay: u64 = 0,
    exp_backoff_restart_delay: u64 = 0,
    kill_timeout: u64 = 1600,
    /// Milliseconds between checks that a stopped app's process group is
    /// gone (pm2's kill_retry_time).
    kill_retry_time: u64 = 100,
    kill_signal: []const u8 = "SIGINT",
    stop_exit_codes: []const i64 = &.{},
    /// Bytes of RSS above which the worker restarts the process; 0 disables.
    max_memory_restart: u64 = 0,
    /// Restart on file changes (pm2's `watch`).
    watch: bool = false,
    /// Absolute paths to watch; empty means pm_cwd.
    watch_paths: []const []const u8 = &.{},
    /// Patterns to skip; null means pm2's default (dotfiles, node_modules).
    ignore_watch: ?[]const []const u8 = null,
    /// Milliseconds between a change and the restart.
    watch_delay: u64 = 0,
    /// "fork_mode" or "cluster_mode" (Node/Bun scripts sharing a port).
    exec_mode: []const u8 = "fork_mode",
    /// How many instances `start` creates; resolved from pm2's 0/max/-N.
    instances: u32 = 1,
    /// Environment variable holding the instance number.
    instance_var: []const u8 = "NODE_APP_INSTANCE",
    /// Environment variable incremented per instance, from its env value.
    increment_var: ?[]const u8 = null,
    /// Reload waits for process.send('ready') instead of listen().
    wait_ready: bool = false,
    /// Milliseconds a reload waits for the new instance before going on.
    listen_timeout: u64 = 3000,
    /// Cron pattern (pm2's `cron_restart`); the daemon restarts the app, or
    /// starts it if stopped, each time it matches. Null when unset or "0".
    cron_restart: ?[]const u8 = null,
    log_date_format: ?[]const u8 = null,
    /// False gives each instance its own log files, suffixed with its pm_id.
    merge_logs: bool = true,
    disable_logs: bool = false,
    /// Log and pid paths; null means the daemon picks pm2's default under
    /// RTZ_HOME. "/dev/null" disables a stream.
    pm_out_log_path: ?[]const u8 = null,
    pm_err_log_path: ?[]const u8 = null,
    /// Combined out+err log (pm2's `log_file`); null means none.
    pm_log_path: ?[]const u8 = null,
    pm_pid_path: ?[]const u8 = null,
    /// "json" writes each chunk of output as one JSON object (pm2's log_type).
    log_type: ?[]const u8 = null,
    /// False adds the app stopped (pm2's autostart).
    autostart: bool = true,
    /// False signals only the app's main process, not its process group.
    treekill: bool = true,
    /// What the app inherits from the client's environment, here and on
    /// `restart --update-env`: true keeps only the base variables, a string
    /// drops that key, a list drops keys containing an entry; null keeps all.
    filter_env: ?std.json.Value = null,
    /// User and group the app runs as; the daemon must run as root.
    uid: ?u32 = null,
    gid: ?u32 = null,
    /// With watch: only changes to files with these extensions (pm2's --ext).
    watch_ext: []const []const u8 = &.{},
    /// Stop by sending "shutdown" over the IPC channel, as pm2's
    /// process.send('shutdown'), instead of kill_signal. Node/Bun apps only.
    shutdown_with_message: bool = false,
    /// "native", or "docker" or "podman": the app runs in a container of
    /// `image`, supervised through the engine's `run` client. rtz's own key;
    /// pm2 has no container runtime.
    runtime: []const u8 = "native",
    /// Container apps: absolute path of the engine's CLI.
    container_engine: ?[]const u8 = null,
    image: ?[]const u8 = null,
    /// Container apps: `run` options from volumes, container_cwd, port,
    /// uid/gid and docker_args. pm_exec_path and args are the container's
    /// command; an empty pm_exec_path runs the image's own.
    container_args: []const []const u8 = &.{},
};

pub fn isContainer(cfg: AppConfig) bool {
    return cfg.container_engine != null;
}

/// A container app whose command is node, which rtz's preload (cluster
/// mode, IPC) can be loaded into over its bind-mounted socket.
pub fn isContainerNode(cfg: AppConfig) bool {
    return isContainer(cfg) and std.mem.startsWith(u8, std.Io.Dir.path.basename(cfg.pm_exec_path), "node");
}

/// Node or Bun, the runtimes rtz's preload (cluster mode, IPC) works in.
pub fn isJsRuntime(interp: []const u8) bool {
    const base = std.Io.Dir.path.basename(interp);
    return std.mem.startsWith(u8, base, "node") or std.mem.startsWith(u8, base, "bun");
}

/// The variables `filter_env: true` keeps (pm2's BASE_ENV_KEYS, with
/// RTZ_HOME for PM2_HOME).
const base_env_keys = [_][]const u8{
    "PATH",              "HOME",           "USER",        "LOGNAME",    "SHELL",        "TZ",
    "TMPDIR",            "RTZ_HOME",       "LANG",        "LANGUAGE",   "LC_ALL",       "LC_CTYPE",
    "LC_COLLATE",        "LC_MESSAGES",    "LC_MONETARY", "LC_NUMERIC", "LC_TIME",      "LC_ADDRESS",
    "LC_IDENTIFICATION", "LC_MEASUREMENT", "LC_NAME",     "LC_PAPER",   "LC_TELEPHONE",
};

/// pm2's filterShellEnv: whether an app with this filter_env inherits `key`
/// from the shell.
pub fn keepsEnvKey(filter: ?std.json.Value, key: []const u8) bool {
    const f = filter orelse return true;
    switch (f) {
        .bool => |b| if (b) {
            for (base_env_keys) |k| if (std.mem.eql(u8, k, key)) return true;
            return false;
        },
        .string => |s| return !std.mem.eql(u8, s, key),
        .array => |arr| for (arr.items) |item| {
            if (item == .string and std.mem.find(u8, key, item.string) != null) return false;
        },
        else => {},
    }
    return true;
}

/// The @ shorthands of croner, pm2's cron library, as five-field patterns.
pub fn cronAlias(pattern: []const u8) []const u8 {
    const aliases = [_]struct { []const u8, []const u8 }{
        .{ "@yearly", "0 0 1 1 *" }, .{ "@annually", "0 0 1 1 *" }, .{ "@monthly", "0 0 1 * *" },
        .{ "@weekly", "0 0 * * 0" }, .{ "@daily", "0 0 * * *" },    .{ "@hourly", "0 * * * *" },
    };
    const t = std.mem.trim(u8, pattern, " \t");
    for (aliases) |al| if (std.ascii.eqlIgnoreCase(t, al[0])) return al[1];
    return t;
}

/// Parses durations the way pm2 accepts them: plain milliseconds, or a number
/// with ms, s, m or h.
pub fn parseDuration(s: []const u8) !u64 {
    const t = std.mem.trim(u8, s, " ");
    const units = [_]struct { []const u8, u64 }{ .{ "ms", 1 }, .{ "s", 1000 }, .{ "m", 60_000 }, .{ "h", 3_600_000 } };
    for (units) |u| {
        if (t.len > u[0].len and std.mem.endsWith(u8, t, u[0])) {
            const num = t[0 .. t.len - u[0].len];
            if (std.fmt.parseInt(u64, num, 10)) |n| return n * u[1] else |_| {}
        }
    }
    return std.fmt.parseInt(u64, t, 10);
}

/// Parses pm2 memory sizes: bytes, or a number with K, M or G (case-insensitive).
pub fn parseSize(s: []const u8) !u64 {
    const t = std.mem.trim(u8, s, " ");
    if (t.len == 0) return error.InvalidCharacter;
    const mult: u64 = switch (std.ascii.toUpper(t[t.len - 1])) {
        'K' => 1024,
        'M' => 1024 * 1024,
        'G' => 1024 * 1024 * 1024,
        else => return std.fmt.parseInt(u64, t, 10),
    };
    return mult * try std.fmt.parseInt(u64, t[0 .. t.len - 1], 10);
}

/// Splits a command-line string into words, honouring single and double
/// quotes and backslash escapes, like a shell without expansion.
pub fn splitArgs(gpa: std.mem.Allocator, s: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var in_word = false;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const ch = s[i];
        if (quote != 0) {
            if (ch == quote) {
                quote = 0;
            } else if (ch == '\\' and quote == '"' and i + 1 < s.len) {
                i += 1;
                try cur.append(gpa, s[i]);
            } else try cur.append(gpa, ch);
        } else if (ch == '\'' or ch == '"') {
            quote = ch;
            in_word = true;
        } else if (ch == '\\' and i + 1 < s.len) {
            i += 1;
            try cur.append(gpa, s[i]);
            in_word = true;
        } else if (std.ascii.isWhitespace(ch)) {
            if (in_word) try out.append(gpa, try cur.toOwnedSlice(gpa));
            in_word = false;
        } else {
            try cur.append(gpa, ch);
            in_word = true;
        }
    }
    if (in_word) try out.append(gpa, try cur.toOwnedSlice(gpa));
    return out.toOwnedSlice(gpa);
}

test "durations and sizes" {
    try std.testing.expectEqual(@as(u64, 1500), try parseDuration("1500"));
    try std.testing.expectEqual(@as(u64, 250), try parseDuration("250ms"));
    try std.testing.expectEqual(@as(u64, 5000), try parseDuration("5s"));
    try std.testing.expectEqual(@as(u64, 120_000), try parseDuration("2m"));
    try std.testing.expectError(error.InvalidCharacter, parseDuration("5x"));
    try std.testing.expectEqual(@as(u64, 300 * 1024 * 1024), try parseSize("300M"));
    try std.testing.expectEqual(@as(u64, 2048), try parseSize("2k"));
    try std.testing.expectEqual(@as(u64, 4096), try parseSize("4096"));
    try std.testing.expectEqual(@as(u64, 3 << 30), try parseSize(" 3G "));
    try std.testing.expectError(error.InvalidCharacter, parseSize(""));
    try std.testing.expectError(error.InvalidCharacter, parseSize("xM"));
    try std.testing.expectEqual(@as(u64, 3_600_000), try parseDuration(" 1h "));
    // "ms" is checked before "s" and "m": "5ms" is not five minutes.
    try std.testing.expectEqual(@as(u64, 5), try parseDuration("5ms"));
}

test "splitArgs honours quotes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const got = try splitArgs(arena.allocator(), "--port 80  'a b' \"c \\\"d\\\"\" e\\ f ''");
    const want = [_][]const u8{ "--port", "80", "a b", "c \"d\"", "e f", "" };
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
    // Single quotes keep backslashes; quotes join words; an open quote runs to the end.
    const more = try splitArgs(arena.allocator(), "'a\\b'c\"d e\" \"open quote");
    const want2 = [_][]const u8{ "a\\bcd e", "open quote" };
    try std.testing.expectEqual(want2.len, more.len);
    for (want2, more) |w, g| try std.testing.expectEqualStrings(w, g);
    try std.testing.expectEqual(@as(usize, 0), (try splitArgs(arena.allocator(), " \t ")).len);
}

test "filter_env follows pm2's filterShellEnv" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect(keepsEnvKey(null, "SECRET"));
    try std.testing.expect(keepsEnvKey(.{ .bool = true }, "PATH") and keepsEnvKey(.{ .bool = true }, "LC_TIME"));
    try std.testing.expect(!keepsEnvKey(.{ .bool = true }, "AWS_SECRET") and !keepsEnvKey(.{ .bool = true }, "LC_FOO"));
    // A string drops only that exact key.
    try std.testing.expect(!keepsEnvKey(.{ .string = "TOKEN" }, "TOKEN") and keepsEnvKey(.{ .string = "TOKEN" }, "GH_TOKEN"));
    // A list drops every key that contains one of its entries.
    var list: std.json.Array = .init(arena.allocator());
    try list.appendSlice(&.{ .{ .string = "TOKEN" }, .{ .string = "AWS_" } });
    const f: std.json.Value = .{ .array = list };
    try std.testing.expect(!keepsEnvKey(f, "GH_TOKEN") and !keepsEnvKey(f, "AWS_REGION") and keepsEnvKey(f, "PATH"));
}

test "config survives a JSON round trip" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg: AppConfig = .{ .name = "web", .pm_exec_path = "/bin/sleep", .pm_cwd = "/", .args = &.{"10"}, .max_restarts = 3 };
    try cfg.env.map.put(a, "PORT", "8080");
    const text = try std.json.Stringify.valueAlloc(a, cfg, .{});
    const back = try std.json.parseFromSliceLeaky(AppConfig, a, text, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqualStrings("web", back.name);
    try std.testing.expectEqual(@as(u32, 3), back.max_restarts);
    try std.testing.expectEqualStrings("10", back.args[0]);
    try std.testing.expectEqualStrings("8080", back.env.map.get("PORT").?);
    try std.testing.expect(back.pm_out_log_path == null);
}
