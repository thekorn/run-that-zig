const std = @import("std");
const cli = @import("cli.zig");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const argv = try a.alloc([]const u8, args.len - 1);
    for (args[1..], argv) |s, *d| d.* = s;
    cli.run(a, argv, init.environ_map) catch |e| switch (e) {
        error.Reported => std.process.exit(1),
        else => return e,
    };
}

test {
    _ = @import("sys.zig");
    _ = @import("timefmt.zig");
    _ = @import("app.zig");
    _ = @import("paths.zig");
    _ = @import("config.zig");
    _ = @import("daemon.zig");
    _ = @import("watch.zig");
    _ = @import("yaml.zig");
    _ = @import("logrotate.zig");
    _ = @import("modconf.zig");
    _ = @import("startup.zig");
    _ = @import("monit.zig");
    _ = cli;
}
