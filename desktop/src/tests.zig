//! The window, rendered offscreen by ui.Tester and clicked by its text. The
//! state has no window, so actions are recorded instead of run.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const rtz = @import("rtz.zig");
const State = @import("state.zig").State;
const view = @import("view.zig").view;

const now: i64 = 1_800_000_000_000;
const procs = [_]rtz.Proc{
    .{ .id = 0, .name = "web", .status = "online", .pid = 4242, .cpu = 1.5, .memory = 42 * 1024 * 1024, .restarts = 2, .uptime_since = now - 125_000, .script = "/srv/web/app.js", .cwd = "/srv/web" },
    .{ .id = 3, .name = "worker", .status = "stopped", .script = "/srv/worker.py" },
};

fn setup(t: *ui.Tester, s: *State) !void {
    try t.init(std.testing.allocator, .init(s, view), .{ .width = 1180, .height = 720 });
    t.settle(0.3);
}

test "lists the daemon's apps and acts on the selected one" {
    var s: State = .init(std.testing.allocator, "/nonexistent/rtz.sock");
    defer s.deinit();
    s.setSnapshot(&procs, now);
    var t: ui.Tester = undefined;
    try setup(&t, &s);
    defer t.deinit();

    try std.testing.expect(t.hasText("worker"));
    try std.testing.expect(t.hasText("42.0mb"));
    try std.testing.expect(t.hasText("2m"));
    try std.testing.expect(t.hasText("/srv/web/app.js"));
    // An online app can be stopped; a stopped one started.
    try t.clickText("Stop");
    try std.testing.expectEqualStrings("stop 0", s.last_command.items);

    try t.clickText("worker");
    t.settle(0.3);
    try std.testing.expectEqual(@as(?i64, 3), s.selected);
    try std.testing.expect(t.hasText("/srv/worker.py"));
    try std.testing.expect(!t.hasText("Stop"));
    try t.clickText("Start");
    try std.testing.expectEqualStrings("restart 3", s.last_command.items);
    try t.clickText("Delete");
    try std.testing.expectEqualStrings("delete 3", s.last_command.items);
}

test "shows how to start the daemon when none answers" {
    var s: State = .init(std.testing.allocator, "/nonexistent/rtz.sock");
    defer s.deinit();
    s.refresh();
    try std.testing.expect(!s.connected);
    var t: ui.Tester = undefined;
    try setup(&t, &s);
    defer t.deinit();
    try std.testing.expect(t.hasText("The rtz daemon is not running"));
    try t.clickText("Start daemon");
    try std.testing.expectEqualStrings("ping", s.last_command.items);
}

test {
    _ = rtz;
    _ = @import("state.zig");
}
