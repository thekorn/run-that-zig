//! The window: rtz's process list on the left (status, CPU, memory,
//! restarts, uptime), the selected app's actions, metadata and log tail on
//! the right, and the daemon-wide actions in the top bar. What the CLI
//! prints after a command shows in the bar at the bottom.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const kit = nanoui.kit;
const rtz = @import("rtz.zig");
const State = @import("state.zig").State;

pub fn view(s: *State, c: *ui.Context) void {
    const t = kit.tokens(c);
    const root = ui.div(c).column().sizeFull().bg(t.background);
    defer root.end();
    topBar(s, c, t);
    ui.divider(c);
    {
        const body = ui.div(c).row().wFull().grow().gap(0);
        defer body.end();
        if (!s.connected) {
            offline(s, c, t);
        } else {
            processList(s, c, t);
            {
                const sep = ui.div(c).w(1).hFull().bg(t.border);
                sep.end();
            }
            details(s, c, t);
        }
    }
    ui.divider(c);
    statusBar(s, c, t);
}

fn topBar(s: *State, c: *ui.Context, t: kit.Tokens) void {
    // The traffic lights sit over the bar's left end.
    const bar = ui.div(c).row().wFull().h(52).itemsCenter().gap(8).pl(84).pr(14);
    defer bar.end();
    ui.text(c, "rtz", .{ .size = 17, .weight = .bold, .color = t.foreground });
    if (s.connected) {
        kit.tag(c, c.print("daemon {d}", .{s.daemon_pid}), .{ .status = .success, .pill = true, .icon = "circle.fill" });
        ui.text(c, c.print("{d} {s}", .{ s.procs.len, if (s.procs.len == 1) "app" else "apps" }), .{ .size = 12.5, .color = t.muted });
    } else {
        kit.tag(c, "daemon offline", .{ .status = .neutral, .pill = true, .icon = "circle" });
    }
    ui.spacer(c);
    const busy = s.running != null;
    if (kit.button(c, "Start…", .{ .variant = .primary, .size = .sm, .icon = "plus", .disabled = busy }).clicked) s.askStart();
    if (kit.button(c, "Save", .{ .size = .sm, .icon = "square.and.arrow.down", .disabled = busy or !s.connected }).clicked) s.run(&.{"save"});
    if (kit.button(c, "Resurrect", .{ .size = .sm, .icon = "arrow.counterclockwise", .disabled = busy }).clicked) s.run(&.{"resurrect"});
}

fn offline(s: *State, c: *ui.Context, t: kit.Tokens) void {
    const box = ui.div(c).column().grow().hFull().center().gap(12);
    defer box.end();
    ui.text(c, "The rtz daemon is not running", .{ .size = 17, .weight = .semibold, .color = t.foreground });
    ui.text(c, c.print("Nothing answers on {s}.", .{s.daemon.sock}), .{ .size = 13, .color = t.muted });
    const row = ui.div(c).row().gap(8);
    defer row.end();
    if (kit.button(c, "Start daemon", .{ .variant = .primary, .disabled = s.running != null }).clicked) s.run(&.{"ping"});
    if (kit.button(c, "Resurrect saved apps", .{ .disabled = s.running != null }).clicked) s.run(&.{"resurrect"});
}

const cols = [_]struct { title: []const u8, w: f32 }{
    .{ .title = "id", .w = 34 },
    .{ .title = "name", .w = 0 },
    .{ .title = "status", .w = 92 },
    .{ .title = "cpu", .w = 52 },
    .{ .title = "mem", .w = 66 },
    .{ .title = "↺", .w = 30 },
    .{ .title = "uptime", .w = 54 },
};

fn cell(c: *ui.Context, i: usize) ui.Div {
    const d = ui.div(c).row().itemsCenter();
    return if (cols[i].w == 0) d.grow().minW(60) else d.w(cols[i].w);
}

fn processList(s: *State, c: *ui.Context, t: kit.Tokens) void {
    const pane = ui.div(c).column().w(470).hFull();
    defer pane.end();
    {
        const head = ui.div(c).row().wFull().h(30).px(12).itemsCenter();
        defer head.end();
        for (cols, 0..) |col, i| {
            const d = cell(c, i);
            defer d.end();
            ui.text(c, col.title, .{ .size = 11.5, .weight = .semibold, .color = t.muted });
        }
    }
    ui.divider(c);
    if (s.procs.len == 0) {
        const empty = ui.div(c).column().wFull().grow().center().gap(6).p(24);
        defer empty.end();
        ui.text(c, "No apps yet", .{ .size = 15, .weight = .semibold, .color = t.foreground });
        ui.text(c, "Use Start… to run a script or an ecosystem file.", .{ .size = 12.5, .color = t.muted });
        return;
    }
    ui.scroll(c, .{ .grow = 1, .width = .fill, .padding = .{ .top = 4, .bottom = 4 } });
    defer ui.end(c);
    for (s.procs) |p| {
        ui.keyInt(c, @intCast(p.id));
        const selected = s.selected == p.id;
        var row = ui.div(c).row().wFull().h(30).px(12).itemsCenter().control();
        row = if (selected) row.bg(t.primary.alpha(0.16)) else row.hover(t.surface_hover);
        defer row.end();
        if (row.clicked()) s.select(p.id);
        var buf: [32]u8 = undefined;
        const values = [_][]const u8{
            c.print("{d}", .{p.id}),
            p.name,
            "",
            c.print("{d:.1}%", .{p.cpu}),
            c.alloc().dupe(u8, rtz.formatMemory(&buf, p.memory)) catch "",
            c.print("{d}", .{p.restarts}),
            if (isUp(p)) c.alloc().dupe(u8, rtz.formatUptime(&buf, s.now_ms - p.uptime_since)) catch "" else "0",
        };
        for (values, 0..) |v, i| {
            const d = cell(c, i);
            defer d.end();
            if (i == 2) {
                statusTag(c, p.status);
            } else {
                ui.text(c, v, .{ .size = 13, .weight = if (i == 1) .medium else .regular, .color = if (i == 0) t.muted else t.foreground, .truncate = .ellipsis });
            }
        }
    }
}

fn isUp(p: rtz.Proc) bool {
    return std.mem.eql(u8, p.status, "online") or std.mem.eql(u8, p.status, "launching");
}

pub fn statusKind(status: []const u8) kit.Status {
    const eq = std.mem.eql;
    if (eq(u8, status, "online")) return .success;
    if (eq(u8, status, "errored")) return .danger;
    if (eq(u8, status, "stopped")) return .neutral;
    return .warning;
}

fn statusTag(c: *ui.Context, status: []const u8) void {
    kit.tag(c, status, .{ .status = statusKind(status), .pill = true });
}

fn details(s: *State, c: *ui.Context, t: kit.Tokens) void {
    const pane = ui.div(c).column().grow().hFull().p(16).gap(12);
    defer pane.end();
    const p = s.selectedProc() orelse {
        const empty = ui.div(c).column().grow().wFull().center();
        defer empty.end();
        ui.text(c, "Select an app", .{ .size = 14, .color = t.muted });
        return;
    };
    {
        const head = ui.div(c).row().wFull().itemsCenter().gap(10);
        defer head.end();
        ui.text(c, p.name, .{ .size = 20, .weight = .bold, .color = t.foreground, .truncate = .ellipsis });
        statusTag(c, p.status);
        ui.spacer(c);
        const busy = s.running != null;
        const id = c.print("{d}", .{p.id});
        if (isUp(p.*)) {
            if (kit.button(c, "Restart", .{ .size = .sm, .icon = "arrow.clockwise", .disabled = busy }).clicked) s.run(&.{ "restart", id });
            if (kit.button(c, "Reload", .{ .size = .sm, .icon = "arrow.triangle.2.circlepath", .disabled = busy }).clicked) s.run(&.{ "reload", id });
            if (kit.button(c, "Stop", .{ .size = .sm, .icon = "stop.fill", .disabled = busy }).clicked) s.run(&.{ "stop", id });
        } else {
            if (kit.button(c, "Start", .{ .variant = .primary, .size = .sm, .icon = "play.fill", .disabled = busy }).clicked) s.run(&.{ "restart", id });
        }
        if (kit.button(c, "Flush logs", .{ .size = .sm, .disabled = busy }).clicked) s.run(&.{ "flush", id });
        if (kit.button(c, "Delete", .{ .variant = .danger, .size = .sm, .icon = "trash", .disabled = busy }).clicked) s.run(&.{ "delete", id });
    }
    metadata(s, c, t, p.*);
    _ = kit.tabs(c, &.{ "Output", "Errors" }, &s.log_tab, .{ .variant = .segmented, .size = .sm });
    const logs = if (s.log_tab == 0) s.out_tail else s.err_tail;
    const id = ui.scrollBox(c, .{
        .grow = 1,
        .width = .fill,
        .padding = .{ .top = 10, .bottom = 10, .left = 12, .right = 12 },
        .background = t.surface,
        .radius = t.radius,
        .border = t.border,
        .follow_end = true,
    }, if (s.log_tab == 0) "out" else "err");
    defer ui.end(c);
    if (s.follow_logs) {
        ui.scrollToEnd(c, id);
        s.follow_logs = false;
    }
    if (logs.len == 0) {
        ui.text(c, "No output yet.", .{ .size = 12, .mono = true, .color = t.muted });
    } else {
        ui.text(c, logs, .{ .size = 12, .mono = true, .wrap = true, .color = if (s.log_tab == 0) t.foreground else t.danger });
    }
}

fn metadata(s: *State, c: *ui.Context, t: kit.Tokens, p: rtz.Proc) void {
    const grid = ui.div(c).column().wFull().gap(4).p(12).rounded(t.radius).bg(t.surface).border(t.border);
    defer grid.end();
    var buf: [32]u8 = undefined;
    const mode = if (std.mem.eql(u8, p.exec_mode, "cluster_mode")) "cluster" else "fork";
    const rows = [_][2][]const u8{
        .{ "script", p.script },
        .{ "cwd", p.cwd },
        .{ "interpreter", p.interpreter },
        .{ "mode", c.print("{s} · namespace {s}", .{ mode, p.namespace }) },
        .{ "pid", if (p.pid > 0) c.print("{d}", .{p.pid}) else "–" },
        .{ "uptime", if (isUp(p)) c.alloc().dupe(u8, rtz.formatUptime(&buf, s.now_ms - p.uptime_since)) catch "" else "–" },
        .{ "restarts", c.print("{d} ({d} unstable) · autorestart {s} · watch {s}", .{ p.restarts, p.unstable_restarts, onOff(p.autorestart), onOff(p.watching) }) },
        .{ "out log", p.out_log },
        .{ "error log", p.err_log },
    };
    for (rows) |r| {
        const line = ui.div(c).row().wFull().gap(10);
        defer line.end();
        {
            const k = ui.div(c).w(84);
            defer k.end();
            ui.text(c, r[0], .{ .size = 12, .color = t.muted });
        }
        const v = ui.div(c).grow().minW(0);
        defer v.end();
        ui.text(c, if (r[1].len == 0) "–" else r[1], .{ .size = 12, .color = t.foreground, .truncate = .middle });
    }
}

fn onOff(b: bool) []const u8 {
    return if (b) "on" else "off";
}

fn statusBar(s: *State, c: *ui.Context, t: kit.Tokens) void {
    const bar = ui.div(c).row().wFull().h(30).px(14).itemsCenter().gap(8);
    defer bar.end();
    if (s.running) |r| {
        kit.spinner(c, .{ .size = 13 });
        ui.text(c, c.print("rtz {s}", .{r.label}), .{ .size = 12, .mono = true, .color = t.muted });
        return;
    }
    if (s.message.len == 0) {
        ui.text(c, if (s.rtz_exe.len == 0) "rtz CLI not found next to the app" else s.rtz_exe, .{ .size = 12, .color = t.muted, .truncate = .middle });
        return;
    }
    ui.text(c, s.message, .{ .size = 12, .mono = true, .color = if (s.message_ok) t.muted else t.danger, .truncate = .ellipsis });
}
