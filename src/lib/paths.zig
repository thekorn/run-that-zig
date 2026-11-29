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
            try a.print("{s}/.rtz", .{env.get("HOME") orelse "/tmp"});
        return .{
            .root = root,
            .logs = try a.print("{s}/logs", .{root}),
            .pids = try a.print("{s}/pids", .{root}),
            .sock = try a.printSentinel("{s}/rtz.sock", .{root}, 0),
            .pid_file = try a.printSentinel("{s}/rtz.pid", .{root}, 0),
            .log_file = try a.printSentinel("{s}/rtz.log", .{root}, 0),
            .dump = try a.print("{s}/dump.rtz", .{root}),
            .preload = try a.printSentinel("{s}/rtz-cluster.js", .{root}, 0),
            .module_conf = try a.print("{s}/module_conf.json", .{root}),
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

test "Home lives in RTZ_HOME, else ~/.rtz, else /tmp/.rtz" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    try std.testing.expectEqualStrings("/tmp/.rtz", (try Home.init(a, &env)).root);
    try env.put("HOME", "/home/me");
    const h = try Home.init(a, &env);
    try std.testing.expectEqualStrings("/home/me/.rtz", h.root);
    try std.testing.expectEqualStrings("/home/me/.rtz/logs", h.logs);
    try std.testing.expectEqualStrings("/home/me/.rtz/rtz.sock", h.sock);
    try std.testing.expectEqualStrings("/home/me/.rtz/dump.rtz", h.dump);
    try env.put("RTZ_HOME", "/srv/rtz");
    const r = try Home.init(a, &env);
    try std.testing.expectEqualStrings("/srv/rtz/rtz.pid", r.pid_file);
    try std.testing.expectEqualStrings("/srv/rtz/rtz-cluster.js", r.preload);
    try std.testing.expectEqualStrings("/srv/rtz/module_conf.json", r.module_conf);
}
