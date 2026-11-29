//! The page beside the sidebar: the selected app's header with its
//! actions, tiles for its CPU and memory over dot graphs of the last two
//! minutes, its output and errors, and its details and files. When no
//! daemon answers, a card to start one; when it has no apps, how to add one
//! and a place to drop a script or ecosystem file.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const theme = @import("theme.zig");
const parts = @import("parts.zig");
const rtz = @import("rtz.zig");
const State = @import("state.zig").State;

const K = theme.Colors;
const graph_h = 64;
const log_h = 300;

pub fn page(s: *State, c: *ui.Context, k: K) void {
    if (!s.connected) return offline(s, c, k);
    const p = s.selectedProc() orelse return empty(s, c, k);
    const busy = s.running != null;
    const up = isUp(p.*);
    const id = c.print("{d}", .{p.id});
    {
        const mode = if (std.mem.eql(u8, p.exec_mode, "cluster_mode")) "cluster" else "fork";
        const h = parts.header(c, k, p.name, c.print("id {d} · {s} · namespace {s}", .{ p.id, mode, p.namespace }));
        defer h.end();
        parts.pill(c, k, p.status);
        const gap = ui.div(c).w(6);
        gap.end();
        if (up) {
            if (parts.button(c, k, "arrow.clockwise", "Restart", .plain, busy)) s.run(&.{ "restart", id });
            if (parts.button(c, k, "arrow.triangle.2.circlepath", "Reload", .plain, busy)) s.run(&.{ "reload", id });
            if (parts.button(c, k, "stop.fill", "Stop", .plain, busy)) s.run(&.{ "stop", id });
        } else {
            if (parts.button(c, k, "play.fill", "Start", .accent, busy)) s.run(&.{ "restart", id });
        }
        if (parts.button(c, k, "trash", "Delete", .danger, busy)) s.run(&.{ "delete", id });
    }
    const body = ui.div(c).column().wFull().grow().scrollY().px(20).pb(20).gap(14);
    defer body.end();
    const hist = s.historyOf(p.id);
    var buf: [32]u8 = undefined;
    {
        const r = ui.div(c).row().wFull().gap(14);
        defer r.end();
        tile(c, k, "cpu", "CPU", k.accent, c.print("{d:.1}%", .{p.cpu}), if (p.pid > 0) c.print("pid {d} · % of one core", .{p.pid}) else "not running");
        parts.dots(c, k, if (hist) |h| h.cpu[0..h.len] else &.{}, null, graph_h, k.accent);
        c.end();
        tile(c, k, "memorychip", "Memory", k.green, c.alloc().dupe(u8, rtz.formatMemory(&buf, p.memory)) catch "", "resident · last two minutes");
        parts.dots(c, k, if (hist) |h| h.mem[0..h.len] else &.{}, null, graph_h, k.green);
        c.end();
    }
    const r = ui.div(c).row().wFull().gap(14).itemsStart();
    defer r.end();
    logs(s, c, k);
    {
        const side = ui.div(c).column().w(320).gap(14);
        defer side.end();
        details(s, c, k, p.*);
        files(c, k, p.*);
    }
}

/// Opens a tile: its chip, name, figure and note; the caller adds its
/// graph, then ends it.
fn tile(c: *ui.Context, k: K, icon: []const u8, name: []const u8, color: ui.Color, figure: []const u8, note: []const u8) void {
    ui.key(c, name);
    _ = parts.card(c, k).grow().w(0).gap(10);
    {
        const t = parts.title(c, icon, name, color);
        t.end();
    }
    const v = ui.div(c).column().gap(1).clip();
    defer v.end();
    ui.text(c, figure, .{ .size = 24, .weight = .bold, .color = k.text });
    ui.text(c, note, .{ .size = 11, .color = k.secondary });
}

fn logs(s: *State, c: *ui.Context, k: K) void {
    const d = parts.card(c, k).grow().w(0).gap(10);
    defer d.end();
    {
        const t = parts.title(c, "text.alignleft", "Logs", k.teal);
        defer t.end();
        if (parts.button(c, k, "", "Flush", .plain, s.running != null)) if (s.selected) |id| s.run(&.{ "flush", c.print("{d}", .{id}) });
        if (parts.segmented(c, k, &.{ "Output", "Errors" }, s.log_tab)) |i| {
            if (i != s.log_tab) s.follow_logs = true;
            s.log_tab = i;
        }
    }
    const text = if (s.log_tab == 0) s.out_tail else s.err_tail;
    const box = ui.scrollBox(c, .{
        .width = .fill,
        .height = .{ .px = log_h },
        .padding = .{ .top = 10, .bottom = 10, .left = 12, .right = 12 },
        .background = k.well,
        .radius = 8,
        .border = k.border,
        .follow_end = true,
    }, if (s.log_tab == 0) "out" else "err");
    defer ui.end(c);
    if (s.follow_logs) {
        ui.scrollToEnd(c, box);
        s.follow_logs = false;
    }
    if (text.len == 0) {
        ui.text(c, "No output yet.", .{ .size = 11.5, .mono = true, .color = k.tertiary });
    } else {
        ui.text(c, text, .{ .size = 11.5, .mono = true, .wrap = true, .color = if (s.log_tab == 0) k.text else k.red });
    }
}

fn details(s: *State, c: *ui.Context, k: K, p: rtz.Proc) void {
    const d = parts.card(c, k).gap(4);
    defer d.end();
    {
        const t = parts.title(c, "info.circle", "Details", k.gray);
        t.end();
    }
    var buf: [32]u8 = undefined;
    const up = isUp(p);
    parts.line(c, k, "Uptime", if (up) c.alloc().dupe(u8, rtz.formatUptime(&buf, s.now_ms - p.uptime_since)) catch "" else "–", null);
    parts.line(c, k, "Restarts", c.print("{d}", .{p.restarts}), if (p.restarts > 0) k.orange else null);
    parts.line(c, k, "Unstable restarts", c.print("{d}", .{p.unstable_restarts}), if (p.unstable_restarts > 0) k.red else null);
    parts.line(c, k, "Autorestart", onOff(p.autorestart), null);
    parts.line(c, k, "Watch", onOff(p.watching), null);
    parts.line(c, k, "Interpreter", p.interpreter, null);
}

fn files(c: *ui.Context, k: K, p: rtz.Proc) void {
    const d = parts.card(c, k).gap(4);
    defer d.end();
    {
        const t = parts.title(c, "folder", "Files", k.blue);
        t.end();
    }
    parts.line(c, k, "Script", p.script, null);
    parts.line(c, k, "Directory", p.cwd, null);
    parts.line(c, k, "Output log", p.out_log, null);
    parts.line(c, k, "Error log", p.err_log, null);
}

fn offline(s: *State, c: *ui.Context, k: K) void {
    {
        const h = parts.header(c, k, "rtz", s.daemon.sock);
        h.end();
    }
    const box = ui.div(c).column().wFull().grow().center().p(20);
    defer box.end();
    const d = parts.card(c, k).w(460).gap(14);
    defer d.end();
    {
        const t = parts.title(c, "bolt.horizontal.circle", "Daemon offline", k.orange);
        t.end();
    }
    ui.text(c, "The rtz daemon is not running", .{ .size = 20, .weight = .bold, .color = k.text });
    ui.text(c, "Start it to manage apps here, or bring back the apps saved with Save.", .{ .size = 12, .color = k.secondary, .wrap = true });
    const row = ui.div(c).row().gap(8);
    defer row.end();
    const busy = s.running != null;
    if (parts.button(c, k, "power", "Start daemon", .accent, busy)) s.run(&.{"ping"});
    if (parts.button(c, k, "arrow.counterclockwise", "Resurrect saved apps", .plain, busy)) s.run(&.{"resurrect"});
}

/// How to add an app; a file dropped anywhere on the page starts it.
fn empty(s: *State, c: *ui.Context, k: K) void {
    {
        const h = parts.header(c, k, "rtz", "No apps are running");
        h.end();
    }
    const box = ui.div(c).column().wFull().grow().center().p(20);
    defer box.end();
    const busy = s.running != null;
    // Always a target: the drop's own frame may draw again once its command
    // runs, and a page that stopped taking drops then would refuse it.
    c.acceptDrop(box.index);
    if (c.dropAt(box.index)) |drop| if (!busy and drop.urls.len > 0) s.startDropped(drop.urls[0]);
    const over = !busy and if (c.input.drag_over) |p| if (c.rects.get(box.id())) |r| r.contains(p) else false else false;
    const d = parts.card(c, k).w(460).gap(10);
    defer d.end();
    {
        const t = parts.title(c, "plus.app", "No apps yet", k.accent);
        t.end();
    }
    ui.text(c, "Run a script or an ecosystem file: drop it below, or use Start… in the sidebar.", .{ .size = 12, .color = k.secondary, .wrap = true });
    var zone = ui.div(c).column().wFull().h(120).center().gap(8).rounded(8).borderW(1.5).dashed();
    zone = if (over) zone.bg(k.accent.alpha(0.1)).border(k.accent) else zone.bg(k.well).border(k.tertiary.alpha(0.6));
    zone = if (busy) zone.opacity(0.45) else zone.hover(k.hover).control();
    defer zone.end();
    if (!busy and zone.clicked()) s.askStart();
    parts.chip(c, "arrow.down.doc", k.accent, 28, over);
    ui.text(c, if (over) "Release to start it" else "Drop a script or ecosystem file", .{ .size = 13, .weight = .semibold, .color = if (over) k.accent else k.text });
    ui.text(c, "app.js, worker.py, ecosystem.config.js, .json, .yml · or click to choose", .{ .size = 11, .color = k.tertiary });
}

fn isUp(p: rtz.Proc) bool {
    return std.mem.eql(u8, p.status, "online") or std.mem.eql(u8, p.status, "launching");
}

fn onOff(b: bool) []const u8 {
    return if (b) "on" else "off";
}
