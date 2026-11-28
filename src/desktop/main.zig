//! rtz for the Mac: a window over the rtz daemon, drawn with nanoui. It
//! lists the daemon's apps once a second and runs the `rtz` CLI bundled
//! next to it (RTZ.app/Contents/MacOS/rtz) for every action.
const std = @import("std");
const nanoui = @import("nanoui");
const sys = @import("lib").sys;
const State = @import("state.zig").State;
const view = @import("view.zig").view;
const refresh_ms = @import("state.zig").refresh_ms;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const a = init.arena.allocator();
    const env = init.environ_map;
    widenPath(a, env.get("PATH") orelse "");

    const root = if (env.get("RTZ_HOME")) |h| h else try std.fmt.allocPrint(a, "{s}/.rtz", .{env.get("HOME") orelse "/tmp"});
    const sock = try std.fmt.allocPrintSentinel(a, "{s}/rtz.sock", .{root}, 0);

    const app = try nanoui.App.create(init, .{ .name = "rtz" });
    defer app.destroy();
    var s: State = .init(gpa, sock);
    defer s.deinit();
    s.rtz_exe = findCli(a);
    s.refresh();
    s.window = try app.newWindow(.{
        .title = "rtz",
        .width = 1180,
        .height = 720,
        .min_width = 900,
        .min_height = 480,
        .title_bar = .hidden,
        .content = .{ .view = .init(&s, view) },
    });
    nanoui.App.after(refresh_ms, &s, tick);
    try app.run();
}

fn tick(ctx: ?*anyopaque) callconv(.c) void {
    const s: *State = @ptrCast(@alignCast(ctx.?));
    s.refresh();
    s.redraw();
    nanoui.App.after(refresh_ms, s, tick);
}

/// The `rtz` beside this executable (in the bundle, or in zig-out/bin), else
/// one on PATH; "" when there is none.
fn findCli(a: std.mem.Allocator) []const u8 {
    var buf: [4096]u8 = undefined;
    if (sys.selfExe(&buf)) |self| {
        const dir = std.fs.path.dirname(self) orelse ".";
        const z = std.fmt.allocPrintSentinel(a, "{s}/rtz", .{dir}, 0) catch return "";
        if (sys.isExecutable(z)) return z;
    } else |_| {}
    const path = std.c.getenv("PATH") orelse return "";
    var it = std.mem.splitScalar(u8, std.mem.span(path), ':');
    while (it.next()) |dir| {
        const z = std.fmt.allocPrintSentinel(a, "{s}/rtz", .{dir}, 0) catch return "";
        if (sys.isExecutable(z)) return z;
    }
    return "";
}

/// An app opened from the Finder gets launchd's PATH (/usr/bin:/bin:…),
/// which has no node or python from Homebrew. The daemon and the apps it
/// starts inherit this process's PATH, so Homebrew's directories go first.
fn widenPath(a: std.mem.Allocator, path: []const u8) void {
    var out: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ "/opt/homebrew/bin", "/usr/local/bin" }) |dir| {
        var it = std.mem.splitScalar(u8, path, ':');
        const present = while (it.next()) |d| {
            if (std.mem.eql(u8, d, dir)) break true;
        } else false;
        if (present) continue;
        out.appendSlice(a, dir) catch return;
        out.append(a, ':') catch return;
    }
    if (out.items.len == 0) return;
    out.appendSlice(a, if (path.len > 0) path else "/usr/bin:/bin:/usr/sbin:/sbin") catch return;
    const z = sys.dupeZ(a, out.items) catch return;
    _ = setenv("PATH", z.ptr, 1);
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
