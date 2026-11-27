//! Turns pm2-style app declarations (ecosystem file entries, or the options of
//! `rtz start`) into the resolved AppConfig the daemon runs. This follows
//! pm2's Common.prepareAppConf / verifyConfs / resolveInterpreter.
const std = @import("std");
const sys = @import("sys.zig");
const app = @import("app.zig");
const paths = @import("paths.zig");
const yaml = @import("yaml.zig");
const Cron = @import("logrotate.zig").Cron;

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

pub const Context = struct {
    cwd: []const u8,
    env: *const std.process.Environ.Map,
    home: paths.Home,
    /// `--env <name>` selects the `env_<name>` block.
    env_name: ?[]const u8 = null,
};

pub const Error = error{ Invalid, OutOfMemory };

/// Error text for the last Invalid result.
pub var err_buf: [1024]u8 = undefined;
pub var err_msg: []const u8 = "";

fn invalid(comptime fmt: []const u8, args: anytype) Error {
    err_msg = std.fmt.bufPrint(&err_buf, fmt, args) catch err_buf[0..];
    return error.Invalid;
}

/// pm2's interpreter.json: extension to interpreter.
const interpreters = [_]struct { []const u8, []const u8 }{
    .{ ".sh", "bash" },  .{ ".py", "python" }, .{ ".rb", "ruby" },
    .{ ".php", "php" },  .{ ".pl", "perl" },   .{ ".js", "node" },
    .{ ".cjs", "node" }, .{ ".mjs", "node" },  .{ ".coffee", "coffee" },
    .{ ".ls", "lsc" },   .{ ".ts", "bun" },    .{ ".tsx", "bun" },
};

/// Reads the entries of an ecosystem file's parsed JSON: `{apps: [...]}`, a
/// bare array, or a single app object.
pub fn appsOf(root: Value) Error![]const Value {
    return switch (root) {
        .array => |arr| arr.items,
        .object => |obj| if (obj.get("apps")) |apps| switch (apps) {
            .array => |arr| arr.items,
            .object => @as([*]const Value, @ptrCast(obj.getPtr("apps").?))[0..1],
            else => invalid("\"apps\" must be an array", .{}),
        } else @as([*]const Value, @ptrCast(&root))[0..1],
        else => invalid("config must be an object or an array", .{}),
    };
}

fn get(obj: ObjectMap, keys: []const []const u8) ?Value {
    for (keys) |k| if (obj.get(k)) |v| {
        if (v != .null) return v;
    };
    return null;
}

fn getString(a: Allocator, obj: ObjectMap, keys: []const []const u8) Error!?[]const u8 {
    const v = get(obj, keys) orelse return null;
    return try scalarString(a, v) orelse invalid("{s} must be a string", .{keys[0]});
}

fn scalarString(a: Allocator, v: Value) Error!?[]const u8 {
    return switch (v) {
        .string, .number_string => |s| s,
        .integer => |i| try std.fmt.allocPrint(a, "{d}", .{i}),
        .float => |f| try std.fmt.allocPrint(a, "{d}", .{f}),
        .bool => |b| if (b) "true" else "false",
        else => null,
    };
}

fn getBool(obj: ObjectMap, key: []const u8) Error!?bool {
    const v = get(obj, &.{key}) orelse return null;
    return switch (v) {
        .bool => |b| b,
        .string => |s| if (std.mem.eql(u8, s, "true")) true else if (std.mem.eql(u8, s, "false")) false else invalid("{s} must be true or false", .{key}),
        .integer => |i| i != 0,
        else => invalid("{s} must be true or false", .{key}),
    };
}

fn getNum(a: Allocator, obj: ObjectMap, key: []const u8, comptime parse: fn ([]const u8) anyerror!u64) Error!?u64 {
    const v = get(obj, &.{key}) orelse return null;
    if (v == .integer) {
        if (v.integer < 0) return invalid("{s} must not be negative", .{key});
        return @intCast(v.integer);
    }
    if (v == .float) return @intFromFloat(@max(0, v.float));
    const s = try scalarString(a, v) orelse return invalid("{s} must be a number", .{key});
    return parse(s) catch invalid("invalid {s}: {s}", .{ key, s });
}

fn parseInt(s: []const u8) anyerror!u64 {
    return std.fmt.parseInt(u64, std.mem.trim(u8, s, " "), 10);
}
fn parseDuration(s: []const u8) anyerror!u64 {
    return app.parseDuration(s);
}
fn parseSize(s: []const u8) anyerror!u64 {
    return app.parseSize(s);
}

/// Args may be an array or a command-line string, as in pm2.
fn getArgs(a: Allocator, obj: ObjectMap, keys: []const []const u8) Error!?[]const []const u8 {
    const v = get(obj, keys) orelse return null;
    switch (v) {
        .array => |arr| {
            const out = try a.alloc([]const u8, arr.items.len);
            for (arr.items, out) |item, *o| o.* = try scalarString(a, item) orelse return invalid("{s} must hold strings", .{keys[0]});
            return out;
        },
        else => {
            const s = try scalarString(a, v) orelse return invalid("{s} must be a string or an array", .{keys[0]});
            return try app.splitArgs(a, s);
        },
    }
}

fn putEnv(a: Allocator, env: *std.json.ArrayHashMap([]const u8), v: Value, what: []const u8) Error!void {
    if (v != .object) return invalid("{s} must be an object", .{what});
    var it = v.object.iterator();
    while (it.next()) |e| {
        const val = try scalarString(a, e.value_ptr.*) orelse
            try std.json.Stringify.valueAlloc(a, e.value_ptr.*, .{});
        try env.map.put(a, e.key_ptr.*, val);
    }
}

/// pm2's resolveHome plus path.resolve(cwd, p).
fn resolvePath(a: Allocator, cwd: []const u8, p: []const u8, env: *const std.process.Environ.Map) Error![]const u8 {
    if (std.mem.startsWith(u8, p, "~/") or std.mem.eql(u8, p, "~")) {
        return std.fs.path.resolve(a, &.{ env.get("HOME") orelse "/", p[1..] }) catch error.OutOfMemory;
    }
    return std.fs.path.resolve(a, &.{ cwd, p }) catch error.OutOfMemory;
}

fn logPath(a: Allocator, obj: ObjectMap, key: []const u8, cwd: []const u8, ctx: Context) Error!?[]const u8 {
    const s = try getString(a, obj, &.{key}) orelse return null;
    if (std.mem.eql(u8, s, "NULL") or std.mem.eql(u8, s, "/dev/null")) return "/dev/null";
    const full = try resolvePath(a, cwd, s, ctx.env);
    if (std.fs.path.dirname(full)) |dir| sys.mkdirP(a, dir) catch return invalid("Could not create folder {s}", .{dir});
    return full;
}

fn whichZ(a: Allocator, name: []const u8, ctx: Context) Error!?[]const u8 {
    return sys.which(a, name, ctx.env.get("PATH")) catch error.OutOfMemory;
}

/// Resolves one app declaration. `obj` uses pm2's ecosystem keys.
pub fn resolve(a: Allocator, obj: ObjectMap, ctx: Context) Error!app.AppConfig {
    var script = try getString(a, obj, &.{ "script", "cmd", "command" }) orelse
        return invalid("No script path - aborting", .{});
    var args = try getArgs(a, obj, &.{"args"}) orelse &.{};

    var name = try getString(a, obj, &.{"name"});
    if (name == null) {
        const base = std.fs.path.basename(script);
        const dot = std.mem.lastIndexOfScalar(u8, base, '.');
        name = if (dot != null and dot.? > 0) base[0..dot.?] else base;
    }

    // `rtz start "python app.py --x"` runs through bash -c, named after the command.
    var interp_opt = try getString(a, obj, &.{ "interpreter", "exec_interpreter" });
    if (std.mem.indexOfScalar(u8, script, ' ') != null) {
        if (get(obj, &.{"name"}) == null) name = script;
        args = try a.dupe([]const u8, &.{ "-c", script });
        script = if (try whichZ(a, "bash", ctx) != null) "bash" else "sh";
        interp_opt = "none";
    }

    const cwd = if (try getString(a, obj, &.{"cwd"})) |d| try resolvePath(a, ctx.cwd, d, ctx.env) else ctx.cwd;

    var exec_path = try resolvePath(a, cwd, script, ctx.env);
    if (!sys.exists(try sys.dupeZ(a, exec_path))) {
        exec_path = try whichZ(a, script, ctx) orelse return invalid("Script not found: {s}", .{exec_path});
    }

    // Interpreter: explicit, by extension, "none" for executables, else node.
    var interp: []const u8 = interp_opt orelse blk: {
        const ext = std.fs.path.extension(exec_path);
        for (interpreters) |entry| if (std.mem.eql(u8, ext, entry[0])) break :blk entry[1];
        break :blk if (sys.isExecutable(try sys.dupeZ(a, exec_path))) "none" else "node";
    };
    if (!std.mem.eql(u8, interp, "none")) {
        const found = try whichZ(a, interp, ctx) orelse
            (if (std.mem.eql(u8, interp, "python")) try whichZ(a, "python3", ctx) else null) orelse
            return invalid("Interpreter {s} is NOT AVAILABLE in PATH. (type 'which {s}' to double check.)", .{ interp, interp });
        interp = found;
    }

    var cfg: app.AppConfig = .{
        .name = name.?,
        .pm_exec_path = exec_path,
        .pm_cwd = cwd,
        .exec_interpreter = interp,
        .args = args,
        .node_args = try getArgs(a, obj, &.{ "node_args", "interpreter_args" }) orelse &.{},
        .namespace = try getString(a, obj, &.{"namespace"}) orelse "default",
    };

    // Instances and exec mode, as pm2's verifyConfs and determineExecMode:
    // any `instances` on a Node/Bun script means cluster mode.
    const instances = try getInstances(a, obj);
    cfg.instances = resolveInstances(instances orelse 1);
    const js_runtime = isJsRuntime(interp);
    var cluster = if (try getString(a, obj, &.{"exec_mode"})) |m| blk: {
        if (std.mem.eql(u8, m, "cluster") or std.mem.eql(u8, m, "cluster_mode")) break :blk true;
        if (std.mem.eql(u8, m, "fork") or std.mem.eql(u8, m, "fork_mode")) break :blk false;
        return invalid("exec_mode must be fork or cluster, not {s}", .{m});
    } else instances != null and js_runtime;
    if (cluster and !js_runtime) {
        warn("Cluster mode is only available for Node.js/Bun scripts ({s} runs with interpreter '{s}'), falling back to fork mode", .{ exec_path, interp });
        cluster = false;
    }
    cfg.exec_mode = if (cluster) "cluster_mode" else "fork_mode";
    if (try getBool(obj, "wait_ready")) |b| cfg.wait_ready = b;
    if (try getNum(a, obj, "listen_timeout", parseDuration)) |n| cfg.listen_timeout = n;
    if (try getString(a, obj, &.{"instance_var"})) |s| cfg.instance_var = s;
    if (try getString(a, obj, &.{"increment_var"})) |s| cfg.increment_var = s;
    // watch: true, a path, or a list of paths, relative to cwd.
    if (get(obj, &.{"watch"})) |w| switch (w) {
        .bool => |b| cfg.watch = b,
        .string => |s| if (std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "false")) {
            cfg.watch = std.mem.eql(u8, s, "true");
        } else {
            cfg.watch = true;
            cfg.watch_paths = try resolveList(a, cwd, try splitList(a, s), ctx);
        },
        .array => {
            cfg.watch = true;
            cfg.watch_paths = try resolveList(a, cwd, try getArgs(a, obj, &.{"watch"}) orelse &.{}, ctx);
        },
        else => return invalid("watch must be a boolean, a path or a list of paths", .{}),
    };
    if (get(obj, &.{"ignore_watch"})) |v| {
        cfg.ignore_watch = if (v == .array)
            try getArgs(a, obj, &.{"ignore_watch"}) orelse &.{}
        else
            try splitList(a, try scalarString(a, v) orelse return invalid("ignore_watch must be a string or a list", .{}));
    }
    if (try getNum(a, obj, "watch_delay", parseDuration)) |n| cfg.watch_delay = n;

    if (try getBool(obj, "autorestart")) |b| cfg.autorestart = b;
    if (try getNum(a, obj, "max_restarts", parseInt)) |n| cfg.max_restarts = std.math.cast(u32, n) orelse std.math.maxInt(u32);
    if (try getNum(a, obj, "min_uptime", parseDuration)) |n| cfg.min_uptime = n;
    if (try getNum(a, obj, "restart_delay", parseDuration)) |n| cfg.restart_delay = n;
    if (try getNum(a, obj, "exp_backoff_restart_delay", parseDuration)) |n| cfg.exp_backoff_restart_delay = n;
    if (try getNum(a, obj, "kill_timeout", parseDuration)) |n| cfg.kill_timeout = n;
    if (try getNum(a, obj, "max_memory_restart", parseSize)) |n| cfg.max_memory_restart = n;
    // pm2's determineCron: "0" disables, anything else must parse.
    if (try getString(a, obj, &.{ "cron_restart", "cron" })) |s| {
        const t = std.mem.trim(u8, s, " ");
        if (t.len > 0 and !std.mem.eql(u8, t, "0")) {
            _ = Cron.parse(app.cronAlias(t)) catch |e| return invalid("Cron pattern error: {s} in '{s}'", .{ switch (e) {
                error.WrongFieldCount => "expected 5 or 6 fields",
                error.BadField => "invalid field",
            }, t });
            cfg.cron_restart = t;
        }
    }
    if (try getString(a, obj, &.{"kill_signal"})) |s| {
        if (sys.signalFromName(s) == null) return invalid("unknown kill_signal {s}", .{s});
        cfg.kill_signal = s;
    } else if (ctx.env.get("PM2_KILL_SIGNAL")) |s| {
        if (sys.signalFromName(s) != null) cfg.kill_signal = s;
    }
    if (get(obj, &.{"stop_exit_codes"})) |v| {
        const items: []const Value = if (v == .array) v.array.items else @as([*]const Value, @ptrCast(&v))[0..1];
        const codes = try a.alloc(i64, items.len);
        for (items, codes) |item, *code| code.* = switch (item) {
            .integer => |i| i,
            .string => |s| std.fmt.parseInt(i64, s, 10) catch return invalid("invalid stop_exit_codes entry {s}", .{s}),
            else => return invalid("stop_exit_codes must be numbers", .{}),
        };
        cfg.stop_exit_codes = codes;
    }

    if (try getBool(obj, "time") orelse false) cfg.log_date_format = "YYYY-MM-DDTHH:mm:ss";
    if (try getString(a, obj, &.{"log_date_format"})) |f| cfg.log_date_format = f;
    // pm2 merges logs only for a fork-mode app started without `instances`.
    cfg.merge_logs = try getBool(obj, "merge_logs") orelse try getBool(obj, "combine_logs") orelse (!cluster and instances == null);

    cfg.pm_out_log_path = try logPath(a, obj, "out_file", cwd, ctx) orelse try logPath(a, obj, "output", cwd, ctx);
    cfg.pm_err_log_path = try logPath(a, obj, "error_file", cwd, ctx) orelse try logPath(a, obj, "error", cwd, ctx);
    cfg.pm_pid_path = try logPath(a, obj, "pid_file", cwd, ctx);
    if (get(obj, &.{"log_file"})) |v| {
        if (v == .bool) {
            if (v.bool) cfg.pm_log_path = try std.fmt.allocPrint(a, "{s}/{s}.log", .{ ctx.home.logs, try paths.fileSafeName(a, cfg.name) });
        } else cfg.pm_log_path = try logPath(a, obj, "log_file", cwd, ctx);
    }
    if (try getBool(obj, "disable_logs") orelse false) {
        cfg.disable_logs = true;
        cfg.pm_out_log_path = "/dev/null";
        cfg.pm_err_log_path = "/dev/null";
        cfg.pm_log_path = null;
    }

    // Environment: the client's environment, then env, then env_<name>.
    var it = ctx.env.iterator();
    while (it.next()) |e| try cfg.env.map.put(a, e.key_ptr.*, e.value_ptr.*);
    if (get(obj, &.{"env"})) |v| try putEnv(a, &cfg.env, v, "env");
    if (ctx.env_name) |en| {
        const key = try std.fmt.allocPrint(a, "env_{s}", .{en});
        if (obj.get(key)) |v| try putEnv(a, &cfg.env, v, key) else warn("Environment [{s}] is not defined in process file", .{en});
    }
    if (try getString(a, obj, &.{"port"})) |port| try cfg.env.map.put(a, "PORT", port);
    try cfg.env.map.put(a, "RTZ_HOME", ctx.home.root);
    return cfg;
}

fn getInstances(a: Allocator, obj: ObjectMap) Error!?i64 {
    const v = get(obj, &.{"instances"}) orelse return null;
    if (v == .integer) return v.integer;
    if (v == .float) return @intFromFloat(v.float);
    const s = std.mem.trim(u8, try scalarString(a, v) orelse return invalid("instances must be a number or \"max\"", .{}), " ");
    if (std.mem.eql(u8, s, "max")) return 0;
    return std.fmt.parseInt(i64, s, 10) catch invalid("invalid instances: {s}", .{s});
}

/// pm2's God.prepare: 0 means one per CPU, -N means N fewer than the CPUs.
pub fn resolveInstances(n: i64) u32 {
    const cpus: i64 = sys.cpuCount();
    var r = if (n == 0) cpus else if (n < 0) cpus + n else n;
    if (r <= 0) r = 1;
    return @intCast(@min(r, 4096));
}

fn isJsRuntime(interp: []const u8) bool {
    const base = std.fs.path.basename(interp);
    return std.mem.startsWith(u8, base, "node") or std.mem.startsWith(u8, base, "bun");
}

/// Splits "a,b c" into ["a", "b", "c"].
fn splitList(a: Allocator, s: []const u8) Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, s, ", ");
    while (it.next()) |item| try out.append(a, item);
    return out.toOwnedSlice(a);
}

fn resolveList(a: Allocator, cwd: []const u8, items: []const []const u8, ctx: Context) Error![]const []const u8 {
    const out = try a.alloc([]const u8, items.len);
    for (items, out) |item, *o| o.* = try resolvePath(a, cwd, item, ctx.env);
    return out;
}

pub fn warn(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    sys.writeAll(2, std.fmt.bufPrint(&buf, "{s}" ++ fmt ++ "\n", .{sys.tag(.warn)} ++ args) catch return);
}

/// pm2's isConfigFile.
pub fn isConfigFile(name: []const u8) bool {
    for ([_][]const u8{ ".json", ".yml", ".yaml", ".config.js", ".config.cjs", ".config.mjs" }) |ext| {
        if (std.mem.indexOf(u8, name, ext) != null) return true;
    }
    return false;
}

/// Loads an ecosystem file: JSON directly, JavaScript through node.
pub fn loadFile(a: Allocator, path: []const u8, ctx: Context) Error!Value {
    const full = try resolvePath(a, ctx.cwd, path, ctx.env);
    if (std.mem.indexOf(u8, path, ".yml") != null or std.mem.indexOf(u8, path, ".yaml") != null) {
        const text = sys.readFileAlloc(a, full, 16 * 1024 * 1024) catch return invalid("File {s} not found", .{full});
        var diag: yaml.Diag = .{};
        return yaml.parse(a, text, &diag) catch |e| switch (e) {
            error.Invalid => invalid("File {s} malformated: line {d}: {s}", .{ full, diag.line, diag.msg }),
            else => e,
        };
    }
    const text = if (std.mem.indexOf(u8, path, ".json") != null)
        sys.readFileAlloc(a, full, 16 * 1024 * 1024) catch return invalid("File {s} not found", .{full})
    else
        try evalJsConfig(a, full, ctx);
    return std.json.parseFromSliceLeaky(Value, a, text, .{}) catch invalid("File {s} malformated", .{full});
}

/// Evaluates an ecosystem.config.js with node and returns its JSON.
fn evalJsConfig(a: Allocator, full: []const u8, ctx: Context) Error![]const u8 {
    const node = try whichZ(a, "node", ctx) orelse
        return invalid("{s} needs node to evaluate; install node or use a JSON config", .{full});
    const script = "const m=require(process.argv[1]);" ++
        "Promise.resolve(m&&m.__esModule&&m.default?m.default:m).then(c=>process.stdout.write(JSON.stringify(c)))";
    return sys.captureOutput(a, &.{ node, "-e", script, full }) catch invalid("Failed to evaluate {s} with node", .{full});
}

fn testCtx(a: Allocator, env: *std.process.Environ.Map) !Context {
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("HOME", "/home/t");
    return .{ .cwd = "/tmp", .env = env, .home = try paths.Home.init(a, env) };
}

fn parseObj(a: Allocator, text: []const u8) !ObjectMap {
    return (try std.json.parseFromSliceLeaky(Value, a, text, .{})).object;
}

test "resolve applies pm2 naming, interpreter and env rules" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    const ctx = try testCtx(a, &env);

    const sh = try resolve(a, try parseObj(a,
        \\{"script":"/bin/sh","args":"-c 'echo hi'","max_memory_restart":"10M","min_uptime":"2s",
        \\ "env":{"A":1,"B":"x"},"env_production":{"B":"prod"},"stop_exit_codes":[0,"3"]}
    ), .{ .cwd = ctx.cwd, .env = ctx.env, .home = ctx.home, .env_name = "production" });
    try std.testing.expectEqualStrings("sh", sh.name);
    try std.testing.expectEqualStrings("none", sh.exec_interpreter);
    try std.testing.expectEqualStrings("echo hi", sh.args[1]);
    try std.testing.expectEqual(@as(u64, 10 * 1024 * 1024), sh.max_memory_restart);
    try std.testing.expectEqual(@as(u64, 2000), sh.min_uptime);
    try std.testing.expectEqualStrings("1", sh.env.map.get("A").?);
    try std.testing.expectEqualStrings("prod", sh.env.map.get("B").?);
    try std.testing.expectEqualStrings("/usr/bin:/bin", sh.env.map.get("PATH").?);
    try std.testing.expectEqualSlices(i64, &.{ 0, 3 }, sh.stop_exit_codes);

    // A command with spaces runs through bash -c and is named after itself.
    const cmd = try resolve(a, try parseObj(a, "{\"script\":\"sleep 30\"}"), ctx);
    try std.testing.expectEqualStrings("sleep 30", cmd.name);
    try std.testing.expect(std.mem.endsWith(u8, cmd.pm_exec_path, "sh"));
    try std.testing.expectEqualStrings("-c", cmd.args[0]);
    try std.testing.expectEqualStrings("sleep 30", cmd.args[1]);

    // Names drop the extension; relative logs resolve against cwd.
    const named = try resolve(a, try parseObj(a, "{\"script\":\"true\",\"cwd\":\"/usr\",\"out_file\":\"NULL\",\"error_file\":\"/dev/null\",\"autorestart\":\"false\"}"), ctx);
    try std.testing.expectEqualStrings("true", named.name);
    try std.testing.expectEqualStrings("/usr", named.pm_cwd);
    try std.testing.expectEqualStrings("/dev/null", named.pm_out_log_path.?);
    try std.testing.expect(!named.autorestart);

    // instances: "max" is one per CPU; a non-Node script falls back to fork
    // mode but keeps its instances, each with its own logs.
    const many = try resolve(a, try parseObj(a, "{\"script\":\"/bin/sh\",\"instances\":\"max\",\"exec_mode\":\"cluster\"}"), ctx);
    try std.testing.expectEqualStrings("fork_mode", many.exec_mode);
    try std.testing.expectEqual(sys.cpuCount(), many.instances);
    try std.testing.expect(!many.merge_logs);
    const fewer = try resolve(a, try parseObj(a, "{\"script\":\"/bin/sh\",\"instances\":-1}"), ctx);
    try std.testing.expectEqual(@max(1, sys.cpuCount() - 1), fewer.instances);
    try std.testing.expect(sh.merge_logs and sh.instances == 1);
    try std.testing.expect(isJsRuntime("/usr/local/bin/node") and isJsRuntime("bun") and !isJsRuntime("none"));

    // watch accepts a boolean, a path or a list; paths resolve against cwd.
    const w = try resolve(a, try parseObj(a, "{\"script\":\"true\",\"cwd\":\"/srv\",\"watch\":[\"src\",\"/etc/app\"],\"ignore_watch\":\"logs, *.tmp\",\"watch_delay\":\"2s\"}"), ctx);
    try std.testing.expect(w.watch);
    try std.testing.expectEqualStrings("/srv/src", w.watch_paths[0]);
    try std.testing.expectEqualStrings("/etc/app", w.watch_paths[1]);
    try std.testing.expectEqualStrings("*.tmp", w.ignore_watch.?[1]);
    try std.testing.expectEqual(@as(u64, 2000), w.watch_delay);
    const off = try resolve(a, try parseObj(a, "{\"script\":\"true\",\"watch\":false}"), ctx);
    try std.testing.expect(!off.watch and off.ignore_watch == null);

    // cron_restart (or pm2's alias cron): "0" disables, bad patterns fail.
    const cr = try resolve(a, try parseObj(a, "{\"script\":\"true\",\"cron\":\"@Daily\"}"), ctx);
    try std.testing.expectEqualStrings("@Daily", cr.cron_restart.?);
    try std.testing.expectEqualStrings("0 0 * * *", app.cronAlias(cr.cron_restart.?));
    try std.testing.expectEqual(null, (try resolve(a, try parseObj(a, "{\"script\":\"true\",\"cron_restart\":0}"), ctx)).cron_restart);
    try std.testing.expectError(error.Invalid, resolve(a, try parseObj(a, "{\"script\":\"true\",\"cron_restart\":\"* * *\"}"), ctx));
    try std.testing.expectEqualStrings("Cron pattern error: expected 5 or 6 fields in '* * *'", err_msg);

    try std.testing.expectError(error.Invalid, resolve(a, try parseObj(a, "{\"script\":\"no-such-binary-xyz\"}"), ctx));
    try std.testing.expect(std.mem.startsWith(u8, err_msg, "Script not found"));
    try std.testing.expectError(error.Invalid, resolve(a, try parseObj(a, "{\"name\":\"x\"}"), ctx));
}

test "appsOf accepts the three ecosystem shapes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "{\"apps\":[{\"script\":\"a\"},{\"script\":\"b\"}]}", "[{\"script\":\"a\"},{\"script\":\"b\"}]" }) |text| {
        const root = try std.json.parseFromSliceLeaky(Value, a, text, .{});
        try std.testing.expectEqual(@as(usize, 2), (try appsOf(root)).len);
    }
    const one = try std.json.parseFromSliceLeaky(Value, a, "{\"script\":\"a\"}", .{});
    try std.testing.expectEqualStrings("a", (try appsOf(one))[0].object.get("script").?.string);
    try std.testing.expect(isConfigFile("ecosystem.config.js"));
    try std.testing.expect(!isConfigFile("server.js"));
}
