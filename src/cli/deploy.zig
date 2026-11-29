//! `rtz deploy`: pm2's Deploy.js with pm2-deploy, its fork of
//! visionmedia/deploy (MIT). Instead of shipping that shell script, this
//! ports it: the same commands run on each host over ssh, or through local
//! bash when the host is `localhost`, and print the same messages.
const std = @import("std");
const c = std.c;
const lib = @import("lib");
const sys = lib.sys;
const config = lib.config;

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Failed = error{Reported};

/// pm2's deployHelper.
const helper =
    \\
    \\-----> Helper: Deployment with RTZ
    \\
    \\  Generate a sample ecosystem.config.js with the command
    \\  $ rtz ecosystem
    \\  Then edit the file depending on your needs
    \\
    \\  Commands:
    \\    setup                run remote setup commands
    \\    update               update deploy to the latest release
    \\    revert [n]           revert to [n]th last deployment or 1
    \\    curr[ent]            output current release commit
    \\    prev[ious]           output previous release commit
    \\    exec|run <cmd>       execute the given <cmd>
    \\    list                 list previous deploy commits
    \\    ref <ref>            deploy to <ref> instead of the "ref" setting
    \\    --force              deploy even with uncommitted or unpushed changes
    \\
    \\
    \\  Basic Examples:
    \\
    \\    First initialize remote production host:
    \\    $ rtz deploy ecosystem.config.js production setup
    \\
    \\    Then deploy new code:
    \\    $ rtz deploy ecosystem.config.js production
    \\
    \\    If I want to revert to the previous commit:
    \\    $ rtz deploy ecosystem.config.js production revert 1
    \\
    \\    Execute a command on remote server:
    \\    $ rtz deploy ecosystem.config.js production exec "rtz restart all"
    \\
    \\    RTZ will look by default to the ecosystem.config.js file so you dont need to give the file name:
    \\    $ rtz deploy production
    \\    Else you have to tell RTZ the name of your ecosystem file
    \\
    \\
;

/// The files `rtz deploy <env>` looks for, in pm2's order (minus JSON5).
const default_files = [_][]const u8{
    "ecosystem.json",       "ecosystem.yml",        "ecosystem.yaml", "ecosystem.config.js",
    "ecosystem.config.cjs", "ecosystem.config.mjs", "package.json",
};

fn out(a: Allocator, comptime fmt: []const u8, args: anytype) void {
    sys.writeAll(1, a.print(fmt ++ "\n", args) catch return);
}

/// pm2's Common.printError: plain text on stderr.
fn fail(a: Allocator, comptime fmt: []const u8, args: anytype) Failed {
    sys.writeAll(2, a.print(fmt ++ "\n", args) catch "error\n");
    return error.Reported;
}

/// `rtz deploy [file] <env> [command...]`; `args` follows "deploy".
pub fn run(a: Allocator, args: []const []const u8, ctx: config.Context) !void {
    if (args.len == 0 or std.mem.eql(u8, args[0], "help")) return sys.writeAll(1, helper);
    var file: []const u8 = args[0];
    var rest = args[1..];
    if (!config.isConfigFile(file)) {
        rest = args;
        file = for (default_files) |f| {
            const full = try std.Io.Dir.path.join(a, &.{ ctx.cwd, f });
            if (sys.exists(try sys.dupeZ(a, full))) break f;
        } else {
            var names: std.ArrayList(u8) = .empty;
            for (default_files, 0..) |f, i| try names.print(a, "{s}{s}", .{ if (i > 0) ", " else "", f });
            return fail(a, "Not any default deployment file exists. Allowed default config file names are: {s}", .{names.items});
        };
    }
    const root = config.loadFile(a, file, ctx) catch |e| switch (e) {
        error.Invalid => return fail(a, "{s}", .{config.err_msg}),
        else => return e,
    };
    if (rest.len == 0) return sys.writeAll(1, helper);
    const env_name = rest[0];
    const section = if (root == .object) root.object.get("deploy") else null;
    const env_value = if (section != null and section.? == .object) section.?.object.get(env_name) else null;
    if (env_value == null or env_value.? != .object)
        return fail(a, "{s} environment is not defined in {s} file", .{ env_name, file });
    var conf = try env_value.?.object.clone(a);
    if (str(conf, "post-deploy").len == 0)
        try conf.put(a, "post-deploy", .{ .string = try a.print("rtz startOrRestart {s} --env {s}", .{ file, env_name }) });

    if (validate(conf)) |problem| {
        sys.writeAll(2, "Deploy failed\n");
        return fail(a, "{s}", .{problem});
    }
    out(a, "--> Deploying to {s} environment", .{env_name});
    const path = try std.Io.Dir.path.resolveAlloc(a, &.{ ctx.cwd, conf.get("path").?.string });
    const post = try prependEnv(a, str(conf, "post-deploy"), conf.get("env"));
    const hosts: []const Value = switch (conf.get("host").?) {
        .array => |arr| arr.items,
        else => conf.getPtr("host").?[0..1],
    };
    for (hosts) |h| {
        const host = switch (h) {
            .string => |s| s,
            .object => |o| str(o, "host"),
            else => "",
        };
        out(a, "--> on host {s}", .{host});
        var d: Deploy = .{ .a = a, .conf = conf, .host = host, .path = path, .post_deploy = post, .env = ctx.env };
        d.log_path = try a.print("/tmp/rtz-deploy-{s}.log", .{ctx.env.get("USER") orelse "default"});
        const code = try d.main(rest[1..]);
        if (code != 0) {
            sys.writeAll(2, "Deploy failed\n");
            return fail(a, "Deploy failed with exit code: {d}", .{code});
        }
    }
    out(a, "--> Success", .{});
}

/// pm2-deploy's schema, with tv4's messages.
fn validate(conf: ObjectMap) ?[]const u8 {
    inline for (.{ "host", "repo", "path", "ref" }) |k| {
        if (conf.get(k) == null) return "Missing required property: " ++ k;
    }
    for ([_][]const u8{ "user", "repo", "path", "ref", "fetch" }) |k| {
        const v = conf.get(k) orelse continue;
        if (v != .string) return "Invalid type (expected string)";
        if (k[0] == 'u' and v.string.len == 0) return "String is too short (0 chars), minimum 1";
    }
    return switch (conf.get("host").?) {
        .string, .array => null,
        else => "Invalid type (expected string/array)",
    };
}

/// The deploy script's config_get: a string value, a number as text, or "".
fn str(obj: ObjectMap, key: []const u8) []const u8 {
    return switch (obj.get(key) orelse return "") {
        .string => |s| s,
        .number_string => |s| s,
        .bool => |b| if (b) "true" else "",
        else => "",
    };
}

/// pm2-deploy's prependEnv: `export KEY=value && cmd` from the `env` object.
fn prependEnv(a: Allocator, cmd: []const u8, env: ?Value) ![]const u8 {
    const obj = if (env) |e| if (e == .object) e.object else return cmd else return cmd;
    if (obj.count() == 0) return cmd;
    var vars: std.ArrayList(u8) = .empty;
    var it = obj.iterator();
    while (it.next()) |e| {
        if (vars.items.len > 0) try vars.append(a, ' ');
        for (e.key_ptr.*) |ch| try vars.append(a, std.ascii.toUpper(ch));
        try vars.append(a, '=');
        switch (e.value_ptr.*) {
            .string, .number_string => |s| try vars.appendSlice(a, s),
            .integer => |n| try vars.print(a, "{d}", .{n}),
            .float => |f| try vars.print(a, "{d}", .{f}),
            .bool => |b| try vars.appendSlice(a, if (b) "true" else "false"),
            .null => try vars.appendSlice(a, "null"),
            else => try vars.appendSlice(a, try std.json.Stringify.valueAlloc(a, e.value_ptr.*, .{})),
        }
    }
    if (cmd.len == 0) return a.print("export {s}", .{vars.items});
    return a.print("export {s} && {s}", .{ vars.items, cmd });
}

/// One run of the deploy script against one host. Every step returns the
/// script's exit status: 0 on success.
const Deploy = struct {
    a: Allocator,
    conf: ObjectMap,
    host: []const u8,
    path: []const u8,
    post_deploy: []const u8,
    env: *const std.process.Environ.Map,
    log_path: []const u8 = "",
    force: bool = false,

    fn main(d: *Deploy, args: []const []const u8) !u8 {
        var ref: ?[]const u8 = null;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            const next: ?[]const u8 = if (i + 1 < args.len) args[i + 1] else null;
            const eq = std.mem.eql;
            if (eq(u8, arg, "-h") or eq(u8, arg, "--help")) {
                sys.writeAll(1, helper);
                return 0;
            } else if (eq(u8, arg, "-C") or eq(u8, arg, "--chdir")) {
                const dir = next orelse return d.abort("{s} needs a path", .{arg});
                d.log("cd {s}", .{dir});
                if (c.chdir(try sys.dupeZ(d.a, dir)) != 0) return d.abort("cd: {s}: No such file or directory", .{dir});
                i += 1;
            } else if (eq(u8, arg, "-f") or eq(u8, arg, "-F") or eq(u8, arg, "--force")) {
                d.force = true;
            } else if (eq(u8, arg, "run") or eq(u8, arg, "exec")) {
                const cmd = try std.mem.join(d.a, " ", args[i + 1 ..]);
                return d.run(try d.a.print("cd {s}/current && {s}", .{ d.path, cmd }));
            } else if (eq(u8, arg, "curr") or eq(u8, arg, "current")) {
                return d.run(try d.a.print("cd {s}/source && git rev-parse --short HEAD", .{d.path}));
            } else if (eq(u8, arg, "prev") or eq(u8, arg, "previous")) {
                return d.run(try d.nthDeploy(2));
            } else if (eq(u8, arg, "revert")) {
                const n = std.fmt.parseInt(u32, next orelse "1", 10) catch return d.abort("revert needs a number, got {s}", .{next.?});
                return d.revert(n);
            } else if (eq(u8, arg, "setup")) {
                return d.setup();
            } else if (eq(u8, arg, "list")) {
                return d.run(try d.a.print("awk '{{l[NR]=$0}} END {{for (i=NR;i>0;i--) printf \"%d\\t%s\\n\", NR-i, l[i]}}' {s}/.deploys", .{d.path}));
            } else if (eq(u8, arg, "ref")) {
                ref = next orelse return d.abort("ref needs a value", .{});
                i += 1;
            }
            // Anything else, such as `update`, deploys, as the script does.
        }
        if (!d.force) if (try d.localChanges()) |problem| return d.abort("{s}", .{problem});
        sys.writeAll(1, "\n");
        return d.deploy(ref orelse str(d.conf, "ref"));
    }

    fn log(d: *Deploy, comptime fmt: []const u8, args: anytype) void {
        out(d.a, "  ○ " ++ fmt, args);
    }

    fn abort(d: *Deploy, comptime fmt: []const u8, args: anytype) u8 {
        sys.writeAll(1, "\n");
        sys.writeAll(2, d.a.print("  " ++ fmt ++ "\n", args) catch "  error\n");
        sys.writeAll(1, "\n");
        return 1;
    }

    fn appendLog(d: *Deploy, line: []const u8) void {
        const z = sys.dupeZ(d.a, d.log_path) catch return;
        const fd = c.open(z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, @as(c.mode_t, 0o644));
        if (fd < 0) return;
        defer sys.close(fd);
        sys.writeAll(fd, d.a.print("{s}\n", .{line}) catch return);
    }

    fn exe(d: *Deploy, name: []const u8) ![]const u8 {
        return try sys.which(d.a, name, d.env.get("PATH")) orelse {
            sys.writeAll(2, d.a.print("{s}: command not found\n", .{name}) catch "command not found\n");
            return error.NotFound;
        };
    }

    /// The ssh command line, as the script's ssh_command.
    fn sshArgv(d: *Deploy) !std.ArrayList([]const u8) {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(d.a, try d.exe("ssh"));
        var opts: std.ArrayList(u8) = .empty;
        switch (d.conf.get("ssh_options") orelse .null) {
            .string => |s| try opts.print(d.a, "-o {s}", .{s}),
            .array => |arr| for (arr.items, 0..) |o, i| if (o == .string) try opts.print(d.a, "{s}-o {s}", .{ if (i > 0) " " else "", o.string }),
            else => {},
        }
        var words = std.mem.tokenizeAny(u8, opts.items, " \t");
        while (words.next()) |w| try argv.append(d.a, w);
        if (str(d.conf, "needs_tty").len > 0) try argv.append(d.a, "-t");
        if (str(d.conf, "forward-agent").len > 0) try argv.append(d.a, "-A");
        const port = str(d.conf, "port");
        if (port.len > 0) try argv.appendSlice(d.a, &.{ "-p", port });
        const key = str(d.conf, "key");
        if (key.len > 0) try argv.appendSlice(d.a, &.{ "-i", if (key[0] == '~') try d.a.print("{s}{s}", .{ d.env.get("HOME") orelse "", key[1..] }) else key });
        const user = str(d.conf, "user");
        try argv.append(d.a, if (user.len > 0) try d.a.print("{s}@{s}", .{ user, d.host }) else d.host);
        return argv;
    }

    fn remoteArgv(d: *Deploy, cmd: []const u8) ![]const []const u8 {
        if (std.mem.eql(u8, d.host, "localhost")) {
            d.appendLog(try d.a.print("\"{s}\"", .{cmd}));
            return d.a.dupe([]const u8, &.{ try d.exe("bash"), "-c", cmd });
        }
        var argv = try d.sshArgv();
        d.appendLog(try d.a.print("{s} \"{s}\"", .{ try std.mem.join(d.a, " ", argv.items), cmd }));
        try argv.append(d.a, cmd);
        return argv.items;
    }

    /// Runs `cmd` on the host, with this process's stdio.
    fn run(d: *Deploy, cmd: []const u8) !u8 {
        const argv = d.remoteArgv(cmd) catch |e| return if (e == error.NotFound) 127 else e;
        return sys.runArgv(d.a, argv);
    }

    /// Runs `cmd` on the host and returns its trimmed stdout, or null when
    /// it fails.
    fn capture(d: *Deploy, cmd: []const u8) !?[]const u8 {
        const argv = d.remoteArgv(cmd) catch |e| return if (e == error.NotFound) null else e;
        const text = sys.captureOutput(d.a, argv) catch |e| return if (e == error.CommandFailed) null else e;
        return std.mem.trim(u8, text, " \t\r\n");
    }

    fn runLocal(d: *Deploy, cmd: []const u8) !u8 {
        d.appendLog(try d.a.print("\"{s}\"", .{cmd}));
        return sys.runArgv(d.a, &.{ d.exe("bash") catch return 127, "-c", cmd });
    }

    /// The script's hook: runs the configured command in `path/current`.
    fn hook(d: *Deploy, name: []const u8) !bool {
        const cmd = if (std.mem.eql(u8, name, "post-deploy")) d.post_deploy else str(d.conf, name);
        if (cmd.len == 0) {
            d.log("hook {s}", .{name});
            return true;
        }
        d.log("executing {s} `{s}`", .{ name, cmd });
        return try d.run(try d.a.print("cd {s}/current; SHARED=\"{s}/shared\" {s} 2>&1 | tee -a {s}; exit ${{PIPESTATUS[0]}}", .{ d.path, d.path, cmd, d.log_path })) == 0;
    }

    /// pre-setup runs a local script on the host when its first word names
    /// a local file, otherwise the command itself.
    fn hookPreSetup(d: *Deploy) !bool {
        const cmd = str(d.conf, "pre-setup");
        if (cmd.len == 0) {
            d.log("hook pre-setup", .{});
            return true;
        }
        var words = std.mem.tokenizeAny(u8, cmd, " \t");
        const first = words.next() orelse "";
        if (first.len > 0 and sys.exists(try sys.dupeZ(d.a, first))) {
            d.log("executing pre-setup script `{s}`", .{cmd});
            if (std.mem.eql(u8, d.host, "localhost")) return try d.runLocal(try d.a.print("bash -s -- < {s}", .{cmd})) == 0;
            const ssh = d.sshArgv() catch return false;
            return try d.runLocal(try d.a.print("{s} 'bash -s' -- < {s}", .{ try std.mem.join(d.a, " ", ssh.items), cmd })) == 0;
        }
        d.log("executing pre-setup `{s}`", .{cmd});
        return try d.run(cmd) == 0;
    }

    fn fast(d: *Deploy) bool {
        return std.mem.eql(u8, str(d.conf, "fetch"), "fast");
    }

    fn setup(d: *Deploy) !u8 {
        const ref = str(d.conf, "ref");
        const branch = if (std.mem.findScalar(u8, ref, '/')) |s| ref[s + 1 ..] else ref;
        const repo = str(d.conf, "repo");
        if (!try d.hookPreSetup()) return d.abort("pre-setup hook failed", .{});
        if (try d.run(try d.a.print("mkdir -p {s}/shared/logs {s}/shared/pids {s}/source", .{ d.path, d.path, d.path })) != 0)
            return d.abort("setup paths failed", .{});
        d.log("running setup", .{});
        d.log("cloning {s}", .{repo});
        d.log("{s}", .{if (d.fast()) "fast fetch" else "full fetch"});
        if (try d.run(try d.a.print("git clone {s}--branch {s} {s} {s}/source", .{ if (d.fast()) "--depth=5 " else "", branch, repo, d.path })) != 0)
            return d.abort("failed to clone", .{});
        if (try d.run(try d.a.print("ln -sfn {s}/source {s}/current", .{ d.path, d.path })) != 0) return d.abort("symlink failed", .{});
        if (!try d.hook("post-setup")) return d.abort("post-setup hook failed", .{});
        d.log("setup complete", .{});
        return 0;
    }

    fn deploy(d: *Deploy, ref_arg: []const u8) !u8 {
        var ref = ref_arg;
        d.log("deploying {s}", .{ref});
        d.log("executing pre-deploy-local", .{});
        const pdl = str(d.conf, "pre-deploy-local");
        if (pdl.len > 0 and try d.runLocal(pdl) != 0) return d.abort("pre-deploy-local hook failed", .{});
        if (!try d.hook("pre-deploy")) return d.abort("pre-deploy hook failed", .{});
        d.log("fetching updates", .{});
        d.log("{s}", .{if (d.fast()) "fast fetch" else "full fetch"});
        if (try d.run(try d.a.print("cd {s}/source && git fetch {s}--all --tags", .{ d.path, if (d.fast()) "--depth=5 " else "" })) != 0)
            return d.abort("fetch failed", .{});
        if (ref.len == 0) {
            d.log("fetching latest tag", .{});
            ref = try d.capture(try d.a.print("cd {s}/source && git for-each-ref --sort=-*authordate --format='%(refname)' --count=1 refs/tags | cut -d '/' -f 3", .{d.path})) orelse
                return d.abort("failed to determine latest tag", .{});
        }
        d.log("resetting HEAD to {s}", .{ref});
        if (try d.run(try d.a.print("cd {s}/source && git reset --hard {s}", .{ d.path, ref })) != 0) return d.abort("git reset failed", .{});
        if (try d.run(try d.a.print("ln -sfn {s}/source {s}/current", .{ d.path, d.path })) != 0) return d.abort("symlink failed", .{});
        if (try d.run(try d.a.print("cd {s}/source && git rev-parse HEAD >> {s}/.deploys", .{ d.path, d.path })) != 0)
            return d.abort("deploy log append failed", .{});
        if (!try d.hook("post-deploy")) return d.abort("post-deploy hook failed", .{});
        d.log("successfully deployed {s}", .{ref});
        return 0;
    }

    /// The command printing the `n`th last deployed commit.
    fn nthDeploy(d: *Deploy, n: u32) ![]const u8 {
        return d.a.print("tail -n {d} {s}/.deploys | head -n 1 | cut -d ' ' -f 1", .{ n, d.path });
    }

    fn revert(d: *Deploy, n: u32) !u8 {
        d.log("reverting {d} deploy(s)", .{n});
        const commit = try d.capture(try d.nthDeploy(n + 1)) orelse "";
        if (commit.len == 0) return d.abort("no deployment to revert to", .{});
        return d.deploy(commit);
    }

    /// The script's check_for_local_changes, in the local working directory.
    fn localChanges(d: *Deploy) !?[]const u8 {
        const git = d.exe("git") catch return "commit or stash your changes before deploying";
        if (try sys.runArgv(d.a, &.{ git, "--no-pager", "diff", "--exit-code", "--quiet" }) != 0)
            return "commit or stash your changes before deploying";
        if (try sys.runArgv(d.a, &.{ git, "--no-pager", "diff", "--exit-code", "--quiet", "--cached" }) != 0)
            return "commit your staged changes before deploying";
        const ahead = sys.captureOutput(d.a, &.{ git, "rev-list", "@{upstream}..", "-n", "1" }) catch "";
        if (std.mem.trim(u8, ahead, " \n").len > 0) return "push your changes before deploying";
        return null;
    }
};
