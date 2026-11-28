//! The window, laid out as nanomon's: a sidebar of the daemon's apps, each
//! with a chip in its status's color and its CPU beside its name, the
//! daemon's actions under them, and at the bottom whether the daemon
//! answers and what the last command printed; beside it the selected
//! app's page (page.zig).
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const theme = @import("theme.zig");
const parts = @import("parts.zig");
const page = @import("page.zig");
const State = @import("state.zig").State;

const K = theme.Colors;
pub const sidebar_w = 230;

pub fn view(s: *State, c: *ui.Context) void {
    const dark = c.theme.dark;
    c.theme = theme.ui(dark);
    const k = theme.colors(dark);
    // The headers' empty space moves the window, as a title bar's does.
    c.title_bar_height = parts.header_h;
    const root = ui.div(c).row().sizeFull().bg(k.page);
    defer root.end();
    sidebar(s, c, k);
    _ = c.leaf(.{ .width = .{ .px = 1 }, .height = .fill, .background = k.separator }, .none, null);
    const main = ui.div(c).column().grow().w(0).hFull().clip();
    defer main.end();
    page.page(s, c, k);
}

fn sidebar(s: *State, c: *ui.Context, k: K) void {
    const side = ui.div(c).column().w(sidebar_w).hFull().bg(k.sidebar).px(10).gap(2);
    defer side.end();
    // The window's buttons sit here.
    {
        const top = ui.div(c).row().wFull().h(parts.header_h);
        top.end();
    }
    section(c, k, "Apps", if (s.connected) c.print("{d}", .{s.procs.len}) else "");
    if (s.connected and s.procs.len == 0) {
        const d = ui.div(c).row().wFull().px(8).py(4);
        defer d.end();
        ui.text(c, "None yet", .{ .size = 12, .color = k.tertiary });
    }
    for (s.procs) |p| {
        ui.keyInt(c, @intCast(p.id));
        const on = s.selected == p.id;
        var d = ui.div(c).row().wFull().h(30).itemsCenter().gap(9).px(7).rounded(7).control();
        d = if (on) d.bg(k.picked) else d.hover(k.hover);
        defer d.end();
        if (d.clicked()) s.select(p.id);
        parts.chip(c, parts.statusIcon(p.status), if (on) k.on_picked else parts.statusColor(k, p.status), 20, false);
        {
            const n = ui.div(c).column().grow().minW(0);
            defer n.end();
            ui.text(c, p.name, .{ .size = 13, .weight = if (on) .semibold else .regular, .color = if (on) k.on_picked else k.text, .truncate = .ellipsis });
        }
        const up = std.mem.eql(u8, p.status, "online");
        ui.text(c, if (up) c.print("{d:.1}%", .{p.cpu}) else "–", .{ .size = 11, .mono = true, .color = if (on) k.on_picked.alpha(0.8) else k.secondary });
    }
    section(c, k, "Daemon", "");
    const busy = s.running != null;
    if (item(c, k, "plus", "Start…", k.accent, busy)) s.askStart();
    if (item(c, k, "square.and.arrow.down", "Save", k.blue, busy or !s.connected)) s.run(&.{"save"});
    if (item(c, k, "arrow.counterclockwise", "Resurrect", k.purple, busy)) s.run(&.{"resurrect"});
    ui.spacer(c);
    status(s, c, k);
}

fn section(c: *ui.Context, k: K, name: []const u8, figure: []const u8) void {
    const d = ui.div(c).row().wFull().px(8).pt(14).pb(4);
    defer d.end();
    ui.text(c, name, .{ .size = 11, .weight = .semibold, .color = k.tertiary });
    ui.spacer(c);
    ui.text(c, figure, .{ .size = 11, .mono = true, .color = k.tertiary });
}

fn item(c: *ui.Context, k: K, icon: []const u8, name: []const u8, color: ui.Color, disabled: bool) bool {
    ui.key(c, name);
    var d = ui.div(c).row().wFull().h(30).itemsCenter().gap(9).px(7).rounded(7);
    d = if (disabled) d.opacity(0.45) else d.hover(k.hover).control();
    defer d.end();
    const clicked = !disabled and d.clicked();
    parts.chip(c, icon, color, 20, false);
    ui.text(c, name, .{ .size = 13, .color = k.text });
    return clicked;
}

/// Whether the daemon answers, and what the last command printed.
fn status(s: *State, c: *ui.Context, k: K) void {
    const col = ui.div(c).column().wFull().gap(5).px(8).pb(14);
    defer col.end();
    if (s.running) |r| {
        const row = ui.div(c).row().wFull().gap(7).itemsCenter();
        defer row.end();
        nanoui.kit.spinner(c, .{ .size = 11, .color = k.accent });
        ui.text(c, c.print("rtz {s}", .{r.label}), .{ .size = 11, .mono = true, .color = k.secondary, .truncate = .ellipsis });
    } else if (s.message.len > 0) {
        const row = ui.div(c).row().wFull().clip();
        defer row.end();
        ui.text(c, s.message, .{ .size = 11, .mono = true, .color = if (s.message_ok) k.secondary else k.red, .truncate = .ellipsis });
    }
    const row = ui.div(c).row().wFull().gap(7).itemsCenter();
    defer row.end();
    _ = c.leaf(.{ .width = .{ .px = 7 }, .height = .{ .px = 7 }, .radius = 3.5, .background = if (s.connected) k.green else k.tertiary }, .none, null);
    ui.text(c, if (s.connected) c.print("Live · daemon {d}", .{s.daemon_pid}) else "Daemon offline", .{ .size = 11, .color = k.secondary });
}
