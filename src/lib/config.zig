//! Turns pm2-style app declarations (ecosystem file entries, or the options of
//! `rtz start`) into the resolved AppConfig the daemon runs. This follows
//! pm2's Common.prepareAppConf / verifyConfs / resolveInterpreter.
const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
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
    err_msg = std.mem.print(&err_buf, fmt, args) catch err_buf[0..];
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
/// bare array, or a single app object. A single object is returned as a
/// slice of `root` itself, so it must outlive the result.
pub fn appsOf(root: *const Value) Error![]const Value {
    return switch (root.*) {
        .array => |arr| arr.items,
        .object => |obj| if (obj.get("apps")) |apps| switch (apps) {
            .array => |arr| arr.items,
            .object => @as([*]const Value, @ptrCast(obj.getPtr("apps").?))[0..1],
            else => invalid("\"apps\" must be an array", .{}),
        } else root[0..1],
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
        .integer => |i| try a.print("{d}", .{i}),
        .float => |f| try a.print("{d}", .{f}),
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
        // As pm2's path.join: "~/app" is HOME/app, not "/app" on its own.
        return std.Io.Dir.path.resolveAlloc(a, &.{ env.get("HOME") orelse "/", std.mem.trimStart(u8, p[1..], "/") }) catch error.OutOfMemory;
    }
    return std.Io.Dir.path.resolveAlloc(a, &.{ cwd, p }) catch error.OutOfMemory;
}

fn logPath(a: Allocator, obj: ObjectMap, key: []const u8, cwd: []const u8, ctx: Context) Error!?[]const u8 {
    const s = try getString(a, obj, &.{key}) orelse return null;
    if (std.mem.eql(u8, s, "NULL") or std.mem.eql(u8, s, "/dev/null")) return "/dev/null";
    const full = try resolvePath(a, cwd, s, ctx.env);
    if (std.Io.Dir.path.dirname(full)) |dir| sys.mkdirP(a, dir) catch return invalid("Could not create folder {s}", .{dir});
    return full;
}

fn whichZ(a: Allocator, name: []const u8, ctx: Context) Error!?[]const u8 {
    return sys.which(a, name, ctx.env.get("PATH")) catch error.OutOfMemory;
}

/// Resolves one app declaration. `obj` uses pm2's ecosystem keys.
pub fn resolve(a: Allocator, obj: ObjectMap, ctx: Context) Error!app.AppConfig {
    const runtime = try getString(a, obj, &.{"runtime"}) orelse "native";
    const container = !std.mem.eql(u8, runtime, "native");
    if (container and !std.mem.eql(u8, runtime, "docker") and !std.mem.eql(u8, runtime, "podman"))
        return invalid("runtime must be native, docker or podman, not {s}", .{runtime});
    const image = try getString(a, obj, &.{"image"});
    if (container and image == null) return invalid("A {s} app needs an image", .{runtime});

    // A container app's script is the container's command, run as is; without
    // one the image's own command runs.
    var script = try getString(a, obj, &.{ "script", "cmd", "command" }) orelse
        if (container) "" else return invalid("No script path - aborting", .{});
    var args = try getArgs(a, obj, &.{"args"}) orelse &.{};

    var name = try getString(a, obj, &.{"name"});
    if (name == null) {
        const base = std.Io.Dir.path.basename(if (script.len > 0) script else image.?);
        const dot = std.mem.findScalarLast(u8, base, if (script.len > 0) '.' else ':');
        name = if (dot != null and dot.? > 0) base[0..dot.?] else base;
    }

    // `rtz start "python app.py --x"` runs through bash -c, named after the
    // command; in a container it is split into the command and its arguments.
    var interp_opt = try getString(a, obj, &.{ "interpreter", "exec_interpreter" });
    if (std.mem.findScalar(u8, script, ' ') != null) {
        if (get(obj, &.{"name"}) == null) name = script;
        if (container) {
            const words = try app.splitArgs(a, script);
            script = if (words.len > 0) words[0] else "";
            args = try std.mem.concat(a, []const u8, &.{ words[@min(1, words.len)..], args });
        } else {
            args = try a.dupe([]const u8, &.{ "-c", script });
            script = if (try whichZ(a, "bash", ctx) != null) "bash" else "sh";
        }
        interp_opt = "none";
    }

    const cwd = if (try getString(a, obj, &.{"cwd"})) |d| try resolvePath(a, ctx.cwd, d, ctx.env) else ctx.cwd;

    var exec_path = script;
    if (!container) {
        exec_path = try resolvePath(a, cwd, script, ctx.env);
        if (!sys.exists(try sys.dupeZ(a, exec_path))) {
            exec_path = try whichZ(a, script, ctx) orelse return invalid("Script not found: {s}", .{exec_path});
        }
    }

    // Interpreter: explicit, by extension, "none" for executables, else node.
    // A container's command runs directly.
    if (container) interp_opt = "none";
    var interp: []const u8 = interp_opt orelse blk: {
        const ext = std.Io.Dir.path.extension(exec_path);
        for (interpreters) |entry| if (std.mem.eql(u8, ext, entry[0])) break :blk entry[1];
        break :blk if (sys.isExecutable(try sys.dupeZ(a, exec_path))) "none" else "node";
    };
    if (!std.mem.eql(u8, interp, "none")) {
        const found = try whichZ(a, interp, ctx) orelse
            (if (std.mem.eql(u8, interp, "python")) try whichZ(a, "python3", ctx) else null) orelse
            return invalid("Interpreter {s} is NOT AVAILABLE in PATH. (type 'which {s}' to double check.)", .{ interp, interp });
        interp = found;
    }

    // pm2's append_env_to_name: `--env production` runs "api-production".
    if (ctx.env_name) |en| if (try getBool(obj, "append_env_to_name") orelse false) {
        name = try a.print("{s}-{s}", .{ name.?, en });
    };
    // pm2's name_prefix: "<prefix>:<name>", unless the name has it already.
    if (try getString(a, obj, &.{"name_prefix"})) |prefix| if (prefix.len > 0 and std.mem.find(u8, name.?, prefix) == null) {
        name = try a.print("{s}:{s}", .{ prefix, name.? });
    };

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
    // A container's command is the runtime: node gets rtz's preload.
    const js_runtime = if (container)
        std.mem.startsWith(u8, std.Io.Dir.path.basename(exec_path), "node")
    else
        app.isJsRuntime(interp);
    var cluster = if (try getString(a, obj, &.{"exec_mode"})) |m| blk: {
        if (std.mem.eql(u8, m, "cluster") or std.mem.eql(u8, m, "cluster_mode")) break :blk true;
        if (std.mem.eql(u8, m, "fork") or std.mem.eql(u8, m, "fork_mode")) break :blk false;
        return invalid("exec_mode must be fork or cluster, not {s}", .{m});
    } else instances != null and js_runtime;
    // -x / execute_command: always fork mode.
    if (try getBool(obj, "execute_command") orelse false) cluster = false;
    if (cluster and !js_runtime) {
        warn("Cluster mode is only available for Node.js/Bun scripts ({s} runs with interpreter '{s}'), falling back to fork mode", .{ exec_path, interp });
        cluster = false;
    }
    // The shared socket reaches a container over a unix socket with
    // SCM_RIGHTS, which Docker Desktop's VM does not pass on.
    if (cluster and container and builtin.os.tag != .linux)
        return invalid("Cluster mode for {s} apps needs Linux", .{runtime});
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
    // --ext js,json: only these files trigger a watch restart.
    if (try getString(a, obj, &.{"ext"})) |s| {
        const exts = try a.dupe([]const u8, try splitList(a, s));
        for (exts) |*e| e.* = std.mem.trimStart(u8, e.*, ".");
        cfg.watch_ext = exts;
    }
    if (try getBool(obj, "autostart")) |b| cfg.autostart = b;
    if (try getBool(obj, "treekill")) |b| cfg.treekill = b;
    cfg.log_type = try getString(a, obj, &.{"log_type"});
    cfg.filter_env = try getFilterEnv(obj);
    // A container's user is the image's: uid/gid become `run --user`.
    const user_home = if (container) null else try resolveUser(a, obj, &cfg);

    if (try getBool(obj, "autorestart")) |b| cfg.autorestart = b;
    if (try getNum(a, obj, "max_restarts", parseInt)) |n| cfg.max_restarts = std.math.cast(u32, n) orelse std.math.maxInt(u32);
    if (try getNum(a, obj, "min_uptime", parseDuration)) |n| cfg.min_uptime = n;
    if (try getNum(a, obj, "restart_delay", parseDuration)) |n| cfg.restart_delay = n;
    if (try getNum(a, obj, "exp_backoff_restart_delay", parseDuration)) |n| cfg.exp_backoff_restart_delay = n;
    if (try getNum(a, obj, "kill_timeout", parseDuration)) |n| cfg.kill_timeout = n;
    if (try getNum(a, obj, "kill_retry_time", parseDuration)) |n| cfg.kill_retry_time = @max(n, 1);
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
    // pm2's shutdown_with_message, or PM2_KILL_USE_MESSAGE for every app.
    cfg.shutdown_with_message = try getBool(obj, "shutdown_with_message") orelse
        (if (ctx.env.get("PM2_KILL_USE_MESSAGE")) |v| v.len > 0 and !std.mem.eql(u8, v, "false") else false);
    if (cfg.shutdown_with_message and !js_runtime)
        warn("shutdown_with_message needs a Node.js/Bun script ({s} runs with interpreter '{s}'); it will be stopped with {s}", .{ exec_path, interp, "kill_signal" });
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
            if (v.bool) cfg.pm_log_path = try a.print("{s}/{s}.log", .{ ctx.home.logs, try paths.fileSafeName(a, cfg.name) });
        } else cfg.pm_log_path = try logPath(a, obj, "log_file", cwd, ctx);
    }
    if (try getBool(obj, "disable_logs") orelse false) {
        cfg.disable_logs = true;
        cfg.pm_out_log_path = "/dev/null";
        cfg.pm_err_log_path = "/dev/null";
        cfg.pm_log_path = null;
    }

    // Environment: the client's environment as filter_env allows, then env,
    // then env_<name>.
    // Containers get only the declared variables: the client's would
    // replace the image's PATH, HOME and so on.
    var it = ctx.env.iterator();
    if (!container) while (it.next()) |e| if (app.keepsEnvKey(cfg.filter_env, e.key_ptr.*)) try cfg.env.map.put(a, e.key_ptr.*, e.value_ptr.*);
    if (get(obj, &.{"env"})) |v| try putEnv(a, &cfg.env, v, "env");
    if (ctx.env_name) |en| {
        const key = try a.print("env_{s}", .{en});
        if (obj.get(key)) |v| try putEnv(a, &cfg.env, v, key) else warn("Environment [{s}] is not defined in process file", .{en});
    }
    if (try getString(a, obj, &.{"port"})) |port| try cfg.env.map.put(a, "PORT", port);
    if (user_home) |h| try cfg.env.map.put(a, "HOME", h);
    try cfg.env.map.put(a, "RTZ_HOME", ctx.home.root);
    if (container) try resolveContainer(a, obj, &cfg, runtime, image.?, ctx);
    return cfg;
}

/// The engine and `run` options of a docker or podman app.
fn resolveContainer(a: Allocator, obj: ObjectMap, cfg: *app.AppConfig, runtime: []const u8, image: []const u8, ctx: Context) Error!void {
    cfg.runtime = runtime;
    cfg.image = image;
    cfg.container_engine = try whichZ(a, runtime, ctx) orelse
        return invalid("{s} is NOT AVAILABLE in PATH. (type 'which {s}' to double check.)", .{ runtime, runtime });
    var opts: std.ArrayList([]const u8) = .empty;
    // "host:container[:mode]"; a host path (not a named volume) is relative to cwd.
    const volumes = try getArgs(a, obj, &.{"volumes"}) orelse &.{};
    for (volumes) |v| {
        const colon = std.mem.findScalar(u8, v, ':') orelse return invalid("volume {s} must be host:container", .{v});
        const host = v[0..colon];
        const is_path = host.len > 0 and (host[0] == '.' or host[0] == '/' or host[0] == '~');
        const full = if (is_path) try resolvePath(a, cfg.pm_cwd, host, ctx.env) else host;
        try opts.appendSlice(a, &.{ "-v", try a.print("{s}{s}", .{ full, v[colon..] }) });
    }
    if (try getString(a, obj, &.{"container_cwd"})) |w| try opts.appendSlice(a, &.{ "-w", w });
    // Cluster instances serve the daemon's socket on the host's port, so
    // they need a port and publish none.
    if (std.mem.eql(u8, cfg.exec_mode, "cluster_mode")) {
        if (cfg.env.map.get("PORT") == null) return invalid("Cluster mode for {s} apps needs a port", .{runtime});
    } else if (try getString(a, obj, &.{"port"})) |port| try opts.appendSlice(a, &.{ "-p", try a.print("{s}:{s}", .{ port, port }) });
    const user = try getString(a, obj, &.{ "uid", "user" });
    const group = try getString(a, obj, &.{"gid"});
    if (user) |u| {
        try opts.appendSlice(a, &.{ "--user", if (group) |g| try a.print("{s}:{s}", .{ u, g }) else u });
    } else if (group != null) return invalid("gid needs uid for {s} apps", .{runtime});
    try opts.appendSlice(a, try getArgs(a, obj, &.{"docker_args"}) orelse &.{});
    cfg.container_args = try opts.toOwnedSlice(a);
    // The watcher sees the host's files, which only matter mounted.
    if (cfg.watch and volumes.len == 0)
        warn("{s} watches host files but mounts no volumes; changes there do not reach the container", .{cfg.name});
}

/// filter_env as pm2 accepts it, normalized: true, a key, or a non-empty list
/// of substrings; false, "false" and [] mean none.
pub fn getFilterEnv(obj: ObjectMap) Error!?Value {
    const v = get(obj, &.{"filter_env"}) orelse return null;
    switch (v) {
        .bool => |b| return if (b) v else null,
        .string => |s| return if (std.mem.eql(u8, s, "true")) .{ .bool = true } else if (s.len == 0 or std.mem.eql(u8, s, "false")) null else v,
        .array => |arr| {
            for (arr.items) |item| if (item != .string) return invalid("filter_env must hold strings", .{});
            return if (arr.items.len > 0) v else null;
        },
        else => return invalid("filter_env must be a boolean, a string or a list of strings", .{}),
    }
}

/// pm2's uid/gid (alias user) resolution: needs root, takes names or ids,
/// and gives the app the user's home and, without gid, primary group.
/// Returns the user's home directory.
fn resolveUser(a: Allocator, obj: ObjectMap, cfg: *app.AppConfig) Error!?[]const u8 {
    const user = try getString(a, obj, &.{ "uid", "user" });
    const group = try getString(a, obj, &.{"gid"});
    if (user == null and group == null) return null;
    if (c.geteuid() != 0) return invalid("To use --uid and --gid please run rtz as root", .{});
    var home: ?[]const u8 = null;
    if (user) |u| {
        const z = try sys.dupeZ(a, u);
        const pw = (if (std.fmt.parseInt(c.uid_t, u, 10)) |id| c.getpwuid(id) else |_| c.getpwnam(z.ptr)) orelse
            return invalid("User {s} cannot be found", .{u});
        cfg.uid = pw.uid;
        cfg.gid = pw.gid;
        if (pw.dir) |d| home = try a.dupe(u8, std.mem.span(d));
    }
    if (group) |g| {
        const z = try sys.dupeZ(a, g);
        const gr = (if (std.fmt.parseInt(c.gid_t, g, 10)) |id| c.getgrgid(id) else |_| c.getgrnam(z.ptr)) orelse
            return invalid("Group {s} cannot be found", .{g});
        cfg.gid = gr.gid;
    }
    return home;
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
    sys.writeAll(2, std.mem.print(&buf, "{s}" ++ fmt ++ "\n", .{sys.tag(.warn)} ++ args) catch return);
}

/// pm2's isConfigFile.
pub fn isConfigFile(name: []const u8) bool {
    for ([_][]const u8{ ".json", ".yml", ".yaml", ".config.js", ".config.cjs", ".config.mjs" }) |ext| {
        if (std.mem.find(u8, name, ext) != null) return true;
    }
    return false;
}

/// Loads an ecosystem file: JSON directly, JavaScript through node.
pub fn loadFile(a: Allocator, path: []const u8, ctx: Context) Error!Value {
    const full = try resolvePath(a, ctx.cwd, path, ctx.env);
    if (std.mem.find(u8, path, ".yml") != null or std.mem.find(u8, path, ".yaml") != null) {
        const text = sys.readFileAlloc(a, full, 16 * 1024 * 1024) catch return invalid("File {s} not found", .{full});
        var diag: yaml.Diag = .{};
        return yaml.parse(a, text, &diag) catch |e| switch (e) {
            error.Invalid => invalid("File {s} malformated: line {d}: {s}", .{ full, diag.line, diag.msg }),
            else => e,
        };
    }
    const text = if (std.mem.find(u8, path, ".json") != null)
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
    try std.testing.expect(app.isJsRuntime("/usr/local/bin/node") and app.isJsRuntime("bun") and !app.isJsRuntime("none"));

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

test "resolve builds docker apps without the host's script or environment" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    var ctx = try testCtx(a, &env);
    // A stand-in engine on PATH.
    const bin = try a.print("/tmp/rtz-config-test-{d}", .{c.getpid()});
    try sys.mkdirP(a, bin);
    defer _ = sys.runArgv(a, &.{ "/bin/rm", "-rf", bin }) catch {};
    _ = c.symlink("/bin/sh", try a.printSentinel("{s}/docker", .{bin}, 0));
    try env.put("PATH", bin);
    try env.put("SHELL_ONLY", "leak");
    ctx.cwd = "/srv";

    const api = try resolve(a, try parseObj(a,
        \\{"runtime":"docker","image":"ghcr.io/acme/api:1.2","script":"no-such-host-cmd --x","args":["--y"],
        \\ "volumes":[".:/app:ro","data:/data"],"container_cwd":"/app","port":3000,"uid":"1000","gid":"50",
        \\ "docker_args":["--memory","64m"],"env":{"A":"1"},"instances":2}
    ), ctx);
    try std.testing.expectEqualStrings("no-such-host-cmd --x", api.name);
    try std.testing.expectEqualStrings("no-such-host-cmd", api.pm_exec_path);
    try std.testing.expectEqual(@as(usize, 2), api.args.len);
    try std.testing.expectEqualStrings("--x", api.args[0]);
    try std.testing.expectEqualStrings("--y", api.args[1]);
    try std.testing.expectEqualStrings("none", api.exec_interpreter);
    try std.testing.expectEqualStrings("fork_mode", api.exec_mode);
    try std.testing.expect(std.mem.endsWith(u8, api.container_engine.?, "/docker"));
    const want = [_][]const u8{ "-v", "/srv:/app:ro", "-v", "data:/data", "-w", "/app", "-p", "3000:3000", "--user", "1000:50", "--memory", "64m" };
    try std.testing.expectEqual(want.len, api.container_args.len);
    for (want, api.container_args) |w, g| try std.testing.expectEqualStrings(w, g);
    // Only declared variables: the shell's would replace the image's.
    try std.testing.expectEqualStrings("1", api.env.map.get("A").?);
    try std.testing.expectEqualStrings("3000", api.env.map.get("PORT").?);
    try std.testing.expect(api.env.map.get("SHELL_ONLY") == null and api.env.map.get("PATH") == null);
    try std.testing.expect(api.uid == null);

    // Without a script the image's command runs, and the app is named after the image.
    const plain = try resolve(a, try parseObj(a, "{\"runtime\":\"docker\",\"image\":\"ghcr.io/acme/api:1.2\"}"), ctx);
    try std.testing.expectEqualStrings("api", plain.name);
    try std.testing.expectEqualStrings("", plain.pm_exec_path);

    // A node command with instances runs in cluster mode on the daemon's
    // socket: it needs a port and publishes none.
    const web = try resolve(a, try parseObj(a, "{\"runtime\":\"docker\",\"image\":\"node:22\",\"script\":\"node server.js\",\"instances\":2,\"port\":8080}"), ctx);
    try std.testing.expectEqualStrings("cluster_mode", web.exec_mode);
    try std.testing.expectEqual(@as(u32, 2), web.instances);
    try std.testing.expectEqual(@as(usize, 0), web.container_args.len);
    try std.testing.expectError(error.Invalid, resolve(a, try parseObj(a, "{\"runtime\":\"docker\",\"image\":\"x\",\"script\":\"node\",\"exec_mode\":\"cluster\"}"), ctx));
    try std.testing.expectEqualStrings("Cluster mode for docker apps needs a port", err_msg);
    // Any other command falls back to fork mode, as a native non-Node script.
    const sh = try resolve(a, try parseObj(a, "{\"runtime\":\"docker\",\"image\":\"x\",\"script\":\"sh\",\"exec_mode\":\"cluster\",\"port\":80}"), ctx);
    try std.testing.expectEqualStrings("fork_mode", sh.exec_mode);
    try std.testing.expectEqualStrings("80:80", sh.container_args[1]);
    try std.testing.expectError(error.Invalid, resolve(a, try parseObj(a, "{\"runtime\":\"docker\",\"script\":\"x\"}"), ctx));
    try std.testing.expectError(error.Invalid, resolve(a, try parseObj(a, "{\"runtime\":\"podman\",\"image\":\"x\"}"), ctx));
    try std.testing.expect(std.mem.startsWith(u8, err_msg, "podman is NOT AVAILABLE"));
}

test "resolve checks option types and reports the bad key" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    const ctx = try testCtx(a, &env);
    for ([_][2][]const u8{
        .{ "{\"script\":\"true\",\"autorestart\":\"yes\"}", "autorestart must be true or false" },
        .{ "{\"script\":\"true\",\"treekill\":[]}", "treekill must be true or false" },
        .{ "{\"script\":\"true\",\"max_restarts\":-2}", "max_restarts must not be negative" },
        .{ "{\"script\":\"true\",\"min_uptime\":\"soon\"}", "invalid min_uptime: soon" },
        .{ "{\"script\":\"true\",\"kill_timeout\":{}}", "kill_timeout must be a number" },
        .{ "{\"script\":\"true\",\"args\":[\"a\",{}]}", "args must hold strings" },
        .{ "{\"script\":\"true\",\"node_args\":{}}", "node_args must be a string or an array" },
        .{ "{\"script\":\"true\",\"name\":[]}", "name must be a string" },
        .{ "{\"script\":\"true\",\"instances\":\"lots\"}", "invalid instances: lots" },
        .{ "{\"script\":\"true\",\"instances\":[]}", "instances must be a number or \"max\"" },
        .{ "{\"script\":\"true\",\"exec_mode\":\"thread\"}", "exec_mode must be fork or cluster, not thread" },
        .{ "{\"script\":\"true\",\"watch\":1}", "watch must be a boolean, a path or a list of paths" },
        .{ "{\"script\":\"true\",\"ignore_watch\":{}}", "ignore_watch must be a string or a list" },
        .{ "{\"script\":\"true\",\"filter_env\":[1]}", "filter_env must hold strings" },
        .{ "{\"script\":\"true\",\"filter_env\":3}", "filter_env must be a boolean, a string or a list of strings" },
        .{ "{\"script\":\"true\",\"kill_signal\":\"SIGNOPE\"}", "unknown kill_signal SIGNOPE" },
        .{ "{\"script\":\"true\",\"stop_exit_codes\":\"x\"}", "invalid stop_exit_codes entry x" },
        .{ "{\"script\":\"true\",\"stop_exit_codes\":[true]}", "stop_exit_codes must be numbers" },
        .{ "{\"script\":\"true\",\"env\":[]}", "env must be an object" },
        .{ "{\"script\":\"true\",\"interpreter\":\"no-such-interp\"}", "Interpreter no-such-interp is NOT AVAILABLE in PATH. (type 'which no-such-interp' to double check.)" },
    }) |case| {
        try std.testing.expectError(error.Invalid, resolve(a, try parseObj(a, case[0]), ctx));
        try std.testing.expectEqualStrings(case[1], err_msg);
    }
    // uid/gid need root; as root, an unknown user is reported instead.
    try std.testing.expectError(error.Invalid, resolve(a, try parseObj(a, "{\"script\":\"true\",\"uid\":\"no-such-user-xyz\"}"), ctx));
    try std.testing.expectEqualStrings(if (c.geteuid() == 0) "User no-such-user-xyz cannot be found" else "To use --uid and --gid please run rtz as root", err_msg);
}

test "resolve reads loosely typed values as pm2 does" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    const ctx0 = try testCtx(a, &env);
    try env.put("PM2_KILL_SIGNAL", "SIGINT");
    try env.put("SECRET_TOKEN", "s");
    var ctx = ctx0;
    ctx.env_name = "staging";
    ctx.cwd = "/srv";
    const r = try resolve(a, try parseObj(a,
        \\{"script":"/bin/sh","cwd":"~/app","autorestart":"false","treekill":0,"wait_ready":true,
        \\ "max_restarts":5e9,"kill_retry_time":0,"restart_delay":1.9,"listen_timeout":"3s",
        \\ "watch":"lib","ext":".js,.json","stop_exit_codes":"7","port":8080,"name_prefix":"team",
        \\ "append_env_to_name":true,"filter_env":"SECRET_TOKEN","env":{"N":2.5,"J":{"k":[1]}},"time":true}
    ), ctx);
    try std.testing.expectEqualStrings("team:sh-staging", r.name);
    try std.testing.expectEqualStrings("/home/t/app", r.pm_cwd);
    try std.testing.expect(!r.autorestart and !r.treekill and r.wait_ready);
    try std.testing.expectEqual(std.math.maxInt(u32), r.max_restarts);
    try std.testing.expectEqual(@as(u64, 1), r.kill_retry_time);
    try std.testing.expectEqual(@as(u64, 1), r.restart_delay);
    try std.testing.expectEqual(@as(u64, 3000), r.listen_timeout);
    try std.testing.expectEqualStrings("/home/t/app/lib", r.watch_paths[0]);
    try std.testing.expectEqualSlices(u8, "js", r.watch_ext[0]);
    try std.testing.expectEqualStrings("json", r.watch_ext[1]);
    try std.testing.expectEqualSlices(i64, &.{7}, r.stop_exit_codes);
    try std.testing.expectEqualStrings("SIGINT", r.kill_signal);
    try std.testing.expectEqualStrings("YYYY-MM-DDTHH:mm:ss", r.log_date_format.?);
    // Env: a filter_env string drops that one client key; values become strings.
    try std.testing.expectEqualStrings("8080", r.env.map.get("PORT").?);
    try std.testing.expectEqualStrings("2.5", r.env.map.get("N").?);
    try std.testing.expectEqualStrings("{\"k\":[1]}", r.env.map.get("J").?);
    try std.testing.expect(r.env.map.get("SECRET_TOKEN") == null);
    try std.testing.expectEqualStrings("/usr/bin:/bin", r.env.map.get("PATH").?);
    try std.testing.expectEqualStrings(ctx.home.root, r.env.map.get("RTZ_HOME").?);
    // A prefix already in the name is not added twice; an unknown PM2_KILL_SIGNAL is ignored.
    try env.put("PM2_KILL_SIGNAL", "NOPE");
    const p = try resolve(a, try parseObj(a, "{\"script\":\"/bin/sh\",\"name\":\"team:api\",\"name_prefix\":\"team\",\"filter_env\":true}"), ctx0);
    try std.testing.expectEqualStrings("team:api", p.name);
    try std.testing.expectEqualStrings("SIGINT", p.kill_signal);
    // filter_env true keeps only base variables such as PATH.
    try std.testing.expect(p.env.map.get("SECRET_TOKEN") == null);
    try std.testing.expectEqualStrings("/usr/bin:/bin", p.env.map.get("PATH").?);
}

test "resolve places log files and creates their folders" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmpl = "/tmp/rtz-config-XXXXXX".*;
    const dir = std.mem.span(mkdtemp(&tmpl) orelse return error.SkipZigTest);
    defer _ = sys.captureOutput(a, &.{ "/bin/rm", "-rf", dir }) catch {};
    var env: std.process.Environ.Map = .init(a);
    var ctx = try testCtx(a, &env);
    ctx.cwd = dir;
    const r = try resolve(a, try parseObj(a, "{\"script\":\"/bin/sh\",\"name\":\"my app\",\"output\":\"logs/out.log\",\"error\":\"NULL\",\"pid_file\":\"run/app.pid\",\"log_file\":true}"), ctx);
    try std.testing.expectEqualStrings(try a.print("{s}/logs/out.log", .{dir}), r.pm_out_log_path.?);
    try std.testing.expect(sys.exists(try a.printSentinel("{s}/logs", .{dir}, 0)));
    try std.testing.expectEqualStrings("/dev/null", r.pm_err_log_path.?);
    try std.testing.expectEqualStrings(try a.print("{s}/run/app.pid", .{dir}), r.pm_pid_path.?);
    try std.testing.expectEqualStrings("/home/t/.rtz/logs/my-app.log", r.pm_log_path.?);
    const own = try resolve(a, try parseObj(a, "{\"script\":\"/bin/sh\",\"log_file\":\"all.log\"}"), ctx);
    try std.testing.expectEqualStrings(try a.print("{s}/all.log", .{dir}), own.pm_log_path.?);
    const off = try resolve(a, try parseObj(a, "{\"script\":\"/bin/sh\",\"log_file\":true,\"out_file\":\"o.log\",\"disable_logs\":\"true\"}"), ctx);
    try std.testing.expect(off.disable_logs and off.pm_log_path == null);
    try std.testing.expectEqualStrings("/dev/null", off.pm_out_log_path.?);
    // A file where a parent folder should be.
    try sys.writeFileAtomic(a, try a.print("{s}/taken", .{dir}), "");
    try std.testing.expectError(error.Invalid, resolve(a, try parseObj(a, "{\"script\":\"/bin/sh\",\"out_file\":\"taken/sub/out.log\"}"), ctx));
    try std.testing.expectEqualStrings(try a.print("Could not create folder {s}/taken/sub", .{dir}), err_msg);
}

test "loadFile reads JSON and YAML files and names the failing file" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmpl = "/tmp/rtz-config-XXXXXX".*;
    const dir = std.mem.span(mkdtemp(&tmpl) orelse return error.SkipZigTest);
    defer _ = sys.captureOutput(a, &.{ "/bin/rm", "-rf", dir }) catch {};
    var env: std.process.Environ.Map = .init(a);
    var ctx = try testCtx(a, &env);
    ctx.cwd = dir;
    try sys.writeFileAtomic(a, try a.print("{s}/eco.json", .{dir}), "{\"apps\":[{\"script\":\"a.js\"}]}");
    try sys.writeFileAtomic(a, try a.print("{s}/eco.yml", .{dir}), "apps:\n  - script: b.js\n    instances: 2\n");
    try sys.writeFileAtomic(a, try a.print("{s}/bad.json", .{dir}), "{apps");
    try sys.writeFileAtomic(a, try a.print("{s}/bad.yaml", .{dir}), "apps:\n  - &x 1\n");
    const j = try loadFile(a, "eco.json", ctx);
    try std.testing.expectEqualStrings("a.js", (try appsOf(&j))[0].object.get("script").?.string);
    const y = try loadFile(a, "eco.yml", ctx);
    try std.testing.expectEqual(@as(i64, 2), (try appsOf(&y))[0].object.get("instances").?.integer);
    try std.testing.expectError(error.Invalid, loadFile(a, "bad.json", ctx));
    try std.testing.expectEqualStrings(try a.print("File {s}/bad.json malformated", .{dir}), err_msg);
    try std.testing.expectError(error.Invalid, loadFile(a, "bad.yaml", ctx));
    try std.testing.expect(std.mem.startsWith(u8, err_msg, try a.print("File {s}/bad.yaml malformated: line 2: ", .{dir})));
    try std.testing.expectError(error.Invalid, loadFile(a, "missing.json", ctx));
    try std.testing.expectEqualStrings(try a.print("File {s}/missing.json not found", .{dir}), err_msg);
    // JavaScript configs need node on PATH.
    try env.put("PATH", dir);
    try std.testing.expectError(error.Invalid, loadFile(a, "eco.config.js", ctx));
    try std.testing.expectEqualStrings(try a.print("{s}/eco.config.js needs node to evaluate; install node or use a JSON config", .{dir}), err_msg);
}

extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;

test "appsOf accepts the three ecosystem shapes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "{\"apps\":[{\"script\":\"a\"},{\"script\":\"b\"}]}", "[{\"script\":\"a\"},{\"script\":\"b\"}]" }) |text| {
        const root = try std.json.parseFromSliceLeaky(Value, a, text, .{});
        try std.testing.expectEqual(@as(usize, 2), (try appsOf(&root)).len);
    }
    const one = try std.json.parseFromSliceLeaky(Value, a, "{\"script\":\"a\"}", .{});
    try std.testing.expectEqualStrings("a", (try appsOf(&one))[0].object.get("script").?.string);
    try std.testing.expect(isConfigFile("ecosystem.config.js"));
    try std.testing.expect(!isConfigFile("server.js"));
}
