//! The pieces the window is made of, after nanomon's (view_kit.zig): a
//! page's header, cards with a colored chip and a title, label/value
//! lines, buttons, a segmented control, status pills, and the dot graph:
//! a column of small square cells per sample, newest on the right, filled
//! from the bottom, the rest left faint. Figures are monospaced.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const theme = @import("theme.zig");

const K = theme.Colors;

pub const header_h = 52;

/// The page's title and what it is about; add controls, then `end`.
pub fn header(c: *ui.Context, k: K, name: []const u8, subtitle: []const u8) ui.Div {
    const h = ui.div(c).row().wFull().h(header_h).itemsCenter().gap(8).px(20);
    {
        const t = ui.div(c).column().gap(1).clip();
        defer t.end();
        ui.text(c, name, .{ .size = 15, .weight = .bold, .color = k.text });
        ui.text(c, subtitle, .{ .size = 11, .color = k.secondary, .truncate = .ellipsis });
    }
    ui.spacer(c);
    return h;
}

pub fn card(c: *ui.Context, k: K) ui.Div {
    return ui.div(c).column().wFull().gap(12).p(16).rounded(10).bg(k.card).border(k.border);
}

/// A colored square with a symbol in it.
pub fn chip(c: *ui.Context, icon: []const u8, color: ui.Color, size: f32, solid: bool) void {
    const d = ui.div(c).row().w(size).h(size).center().rounded(size * 0.28).bg(if (solid) color else color.alpha(0.16));
    defer d.end();
    c.node(d.index).style.min_width = size;
    c.node(d.index).style.min_height = size;
    ui.icon(c, icon, .{ .size = size * 0.58, .frame = size, .weight = .semibold, .color = if (solid) .white else color });
}

/// A card's title row: its chip and name; add more, then `end`.
pub fn title(c: *ui.Context, icon: []const u8, name: []const u8, color: ui.Color) ui.Div {
    const r = ui.div(c).row().wFull().gap(8).itemsCenter();
    chip(c, icon, color, 22, false);
    ui.text(c, name, .{ .size = 13, .weight = .semibold, .color = color });
    ui.spacer(c);
    return r;
}

/// A line of a list: the label on the left, the value on the right
/// (shortened through its middle when it doesn't fit).
pub fn line(c: *ui.Context, k: K, label: []const u8, value: []const u8, color: ?ui.Color) void {
    const r = ui.div(c).row().wFull().itemsCenter().gap(12).h(22);
    defer r.end();
    ui.text(c, label, .{ .size = 12, .color = k.secondary });
    const v = ui.div(c).column().grow().minW(0).itemsEnd();
    defer v.end();
    ui.text(c, if (value.len == 0) "–" else value, .{ .size = 12, .weight = .medium, .mono = true, .color = color orelse k.text, .truncate = .middle });
}

pub const Tone = enum { plain, accent, danger };

/// A button: a rounded control with a symbol and a label. True when clicked.
pub fn button(c: *ui.Context, k: K, icon: []const u8, label: []const u8, tone: Tone, disabled: bool) bool {
    ui.key(c, label);
    const bg: ui.Color = switch (tone) {
        .plain => k.control,
        .accent => k.accent,
        .danger => k.red.alpha(0.14),
    };
    const fg: ui.Color = switch (tone) {
        .plain => k.text,
        .accent => k.on_picked,
        .danger => k.red,
    };
    var d = ui.div(c).row().h(28).px(10).gap(6).itemsCenter().rounded(8).bg(bg);
    d = if (disabled) d.opacity(0.45) else d.hover(k.hover).control();
    defer d.end();
    const clicked = !disabled and d.clicked();
    if (icon.len > 0) ui.icon(c, icon, .{ .size = 11, .frame = 14, .weight = .semibold, .color = fg });
    ui.text(c, label, .{ .size = 12, .weight = .medium, .color = fg });
    return clicked;
}

/// A segmented control; the index clicked, if one was.
pub fn segmented(c: *ui.Context, k: K, items: []const []const u8, on: usize) ?usize {
    const seg = ui.div(c).row().p(2).gap(2).rounded(8).bg(k.control);
    defer seg.end();
    var picked: ?usize = null;
    for (items, 0..) |name, i| {
        ui.key(c, name);
        var d = ui.div(c).row().px(10).py(3).rounded(6).control();
        d = if (i == on) d.bg(k.control_on).shadow(.{ .color = .{ .a = 0.14 }, .blur = 2, .y = 0.5 }) else d.hover(k.hover);
        defer d.end();
        if (d.clicked()) picked = i;
        ui.text(c, name, .{ .size = 11.5, .weight = if (i == on) .semibold else .regular, .color = if (i == on) k.text else k.secondary });
    }
    return picked;
}

pub fn statusColor(k: K, status: []const u8) ui.Color {
    const eq = std.mem.eql;
    if (eq(u8, status, "online")) return k.green;
    if (eq(u8, status, "errored")) return k.red;
    if (eq(u8, status, "stopped")) return k.gray;
    return k.orange;
}

pub fn statusIcon(status: []const u8) []const u8 {
    const eq = std.mem.eql;
    if (eq(u8, status, "online")) return "play.fill";
    if (eq(u8, status, "errored")) return "exclamationmark.triangle.fill";
    if (eq(u8, status, "stopped")) return "stop.fill";
    return "clock";
}

/// A status as a tinted pill with a dot.
pub fn pill(c: *ui.Context, k: K, status: []const u8) void {
    const col = statusColor(k, status);
    const d = ui.div(c).row().gap(5).itemsCenter().px(8).py(2).roundedFull().bg(col.alpha(0.14));
    defer d.end();
    _ = c.leaf(.{ .width = .{ .px = 6 }, .height = .{ .px = 6 }, .radius = 3, .background = col }, .none, null);
    ui.text(c, status, .{ .size = 11, .weight = .semibold, .color = col });
}

const dot: f32 = 5;
const pitch: f32 = 7.0;
const inset: f32 = 10;

/// `values` (oldest first) as columns of dots, the newest on the right,
/// scaled to `scale` (null: to the largest value), `h` points high.
pub fn dots(c: *ui.Context, k: K, values: []const f32, scale: ?f32, h: f32, color: ui.Color) void {
    const box = ui.div(c).wFull().h(h).rounded(8).bg(k.well).border(k.border).p(inset);
    defer box.end();
    const rect = box.interaction().rect orelse ui.Rect{ .x = 0, .y = 0, .w = 600, .h = h };
    const inner_w = @max(0, rect.w - 2 * inset);
    const cols: usize = @intFromFloat(@max(1, @floor((inner_w + pitch - dot) / pitch)));
    const rows: usize = @intFromFloat(@max(1, @floor((h - 2 * inset + pitch - dot) / pitch)));
    const rf: f32 = @floatFromInt(rows);
    const x0 = (inner_w - (@as(f32, @floatFromInt(cols)) * pitch - (pitch - dot))) / 2;
    const y0 = (h - 2 * inset - (rf * pitch - (pitch - dot))) / 2;
    var most: f32 = 0;
    for (values) |v| most = @max(most, v);
    const top = scale orelse @max(most * 1.15, 1e-6);
    for (0..cols) |i| {
        const back = cols - 1 - i;
        const has = back < values.len;
        const v = if (has) values[values.len - 1 - back] else 0;
        var level: usize = if (has) @intFromFloat(@min(rf, @round(v / top * rf))) else 0;
        if (has and v > 0 and level == 0) level = 1;
        const x = x0 + @as(f32, @floatFromInt(i)) * pitch;
        for (0..rows) |r| {
            const y = y0 + (rf - 1 - @as(f32, @floatFromInt(r))) * pitch;
            _ = c.leaf(.{ .absolute = true, .offset = .{ .x = x, .y = y }, .width = .{ .px = dot }, .height = .{ .px = dot }, .radius = 1.2, .background = if (r < level) color else k.empty }, .none, null);
        }
    }
}
