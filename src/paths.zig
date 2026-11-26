//! Files under RTZ_HOME (default ~/.rtz). The layout mirrors ~/.pm2 so pm2
//! users find things where they expect them, but lives in its own directory
//! so it never touches a real pm2 install.
const std = @import("std");

pub const Home = struct {
    root: []const u8,
    logs: []const u8,
    pids: []const u8,
    sock: [:0]const u8,
    pid_file: [:0]const u8,
    log_file: [:0]const u8,
    dump: []const u8,
    /// The cluster-mode preload the daemon writes for `node -r`.
    preload: [:0]const u8,
    /// pm2's module_conf.json: `set`/`get` values and installed modules.
    module_conf: []const u8,

    pub fn init(a: std.mem.Allocator, env: *const std.process.Environ.Map) !Home {
        const root = if (env.get("RTZ_HOME")) |h|
            try a.dupe(u8, h)
        else
            try std.fmt.allocPrint(a, "{s}/.rtz", .{env.get("HOME") orelse "/tmp"});
        return .{
            .root = root,
            .logs = try std.fmt.allocPrint(a, "{s}/logs", .{root}),
            .pids = try std.fmt.allocPrint(a, "{s}/pids", .{root}),
            .sock = try std.fmt.allocPrintSentinel(a, "{s}/rtz.sock", .{root}, 0),
            .pid_file = try std.fmt.allocPrintSentinel(a, "{s}/rtz.pid", .{root}, 0),
            .log_file = try std.fmt.allocPrintSentinel(a, "{s}/rtz.log", .{root}, 0),
            .dump = try std.fmt.allocPrint(a, "{s}/dump.rtz", .{root}),
            .preload = try std.fmt.allocPrintSentinel(a, "{s}/rtz-cluster.js", .{root}, 0),
            .module_conf = try std.fmt.allocPrint(a, "{s}/module_conf.json", .{root}),
        };
    }
};

/// pm2 replaces anything outside [a-zA-Z0-9.-] with '-' in file names.
pub fn fileSafeName(a: std.mem.Allocator, name: []const u8) ![]u8 {
    const out = try a.dupe(u8, name);
    for (out) |*ch| {
        if (!(std.ascii.isAlphanumeric(ch.*) or ch.* == '.' or ch.* == '-')) ch.* = '-';
    }
    return out;
}

test fileSafeName {
    const got = try fileSafeName(std.testing.allocator, "my app/v2_x.js");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("my-app-v2-x.js", got);
}
