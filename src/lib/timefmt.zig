//! Local-time formatting with the dayjs tokens pm2 accepts in
//! `log_date_format` (for example "YYYY-MM-DD HH:mm:ss Z").
const std = @import("std");

pub const Parts = struct {
    year: i32,
    month: u8, // 1-12
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,
    ms: u16,
    /// Offset from UTC in seconds, east positive.
    gmtoff: i32,
};

const Tm = extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    tm_gmtoff: c_long,
    tm_zone: ?[*:0]const u8,
};

extern "c" fn localtime_r(t: *const std.c.time_t, out: *Tm) ?*Tm;
extern "c" fn gmtime_r(t: *const std.c.time_t, out: *Tm) ?*Tm;
extern "c" fn tzset() void;

/// ISO 8601 in UTC, as JavaScript's Date.toISOString() prints it.
pub fn isoUtc(buf: []u8, epoch_ms: i64) []const u8 {
    const secs: std.c.time_t = @intCast(@divFloor(epoch_ms, 1000));
    var tm: Tm = undefined;
    _ = gmtime_r(&secs, &tm);
    return std.mem.print(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        @as(u32, @intCast(tm.tm_year + 1900)),    @as(u32, @intCast(tm.tm_mon + 1)), @as(u32, @intCast(tm.tm_mday)),
        @as(u32, @intCast(tm.tm_hour)),           @as(u32, @intCast(tm.tm_min)),     @as(u32, @intCast(tm.tm_sec)),
        @as(u32, @intCast(@mod(epoch_ms, 1000))),
    }) catch buf[0..0];
}

pub fn initTimezone() void {
    tzset();
}

pub fn localParts(epoch_ms: i64) Parts {
    const secs: std.c.time_t = @intCast(@divFloor(epoch_ms, 1000));
    var tm: Tm = undefined;
    _ = localtime_r(&secs, &tm);
    return .{
        .year = tm.tm_year + 1900,
        .month = @intCast(tm.tm_mon + 1),
        .day = @intCast(tm.tm_mday),
        .hour = @intCast(tm.tm_hour),
        .minute = @intCast(tm.tm_min),
        .second = @intCast(tm.tm_sec),
        .ms = @intCast(@mod(epoch_ms, 1000)),
        .gmtoff = @intCast(tm.tm_gmtoff),
    };
}

const tokens = [_][]const u8{ "YYYY", "SSS", "MM", "DD", "HH", "hh", "mm", "ss", "YY", "ZZ", "M", "D", "H", "h", "m", "s", "Z", "A", "a" };

/// Formats `p` with a dayjs pattern. Text inside [brackets] is copied as-is.
pub fn format(w: *std.Io.Writer, pattern: []const u8, p: Parts) std.Io.Writer.Error!void {
    var i: usize = 0;
    outer: while (i < pattern.len) {
        // As dayjs's /\[([^\]]+)]/: "[]" holds nothing, so it is not an escape.
        if (pattern[i] == '[') {
            if (std.mem.findScalarPos(u8, pattern, i + 1, ']')) |end| if (end > i + 1) {
                try w.writeAll(pattern[i + 1 .. end]);
                i = end + 1;
                continue;
            };
        }
        for (tokens) |t| {
            if (std.mem.startsWith(u8, pattern[i..], t)) {
                try writeToken(w, t, p);
                i += t.len;
                continue :outer;
            }
        }
        try w.writeByte(pattern[i]);
        i += 1;
    }
}

fn writeToken(w: *std.Io.Writer, t: []const u8, p: Parts) !void {
    const h12 = if (p.hour % 12 == 0) 12 else p.hour % 12;
    const eq = std.mem.eql;
    if (eq(u8, t, "YYYY")) return w.print("{d:0>4}", .{@as(u32, @intCast(p.year))});
    if (eq(u8, t, "YY")) return w.print("{d:0>2}", .{@as(u32, @intCast(@mod(p.year, 100)))});
    if (eq(u8, t, "SSS")) return w.print("{d:0>3}", .{p.ms});
    if (eq(u8, t, "MM")) return w.print("{d:0>2}", .{p.month});
    if (eq(u8, t, "M")) return w.print("{d}", .{p.month});
    if (eq(u8, t, "DD")) return w.print("{d:0>2}", .{p.day});
    if (eq(u8, t, "D")) return w.print("{d}", .{p.day});
    if (eq(u8, t, "HH")) return w.print("{d:0>2}", .{p.hour});
    if (eq(u8, t, "H")) return w.print("{d}", .{p.hour});
    if (eq(u8, t, "hh")) return w.print("{d:0>2}", .{h12});
    if (eq(u8, t, "h")) return w.print("{d}", .{h12});
    if (eq(u8, t, "mm")) return w.print("{d:0>2}", .{p.minute});
    if (eq(u8, t, "m")) return w.print("{d}", .{p.minute});
    if (eq(u8, t, "ss")) return w.print("{d:0>2}", .{p.second});
    if (eq(u8, t, "s")) return w.print("{d}", .{p.second});
    if (eq(u8, t, "A")) return w.writeAll(if (p.hour < 12) "AM" else "PM");
    if (eq(u8, t, "a")) return w.writeAll(if (p.hour < 12) "am" else "pm");
    const off: u32 = @abs(p.gmtoff);
    const sign: u8 = if (p.gmtoff < 0) '-' else '+';
    if (eq(u8, t, "Z")) return w.print("{c}{d:0>2}:{d:0>2}", .{ sign, off / 3600, off % 3600 / 60 });
    if (eq(u8, t, "ZZ")) return w.print("{c}{d:0>2}{d:0>2}", .{ sign, off / 3600, off % 3600 / 60 });
}

/// pm2's daemon log prefix: local time as "YYYY-MM-DDTHH:mm:ss".
pub fn stamp(buf: []u8, epoch_ms: i64) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    format(&w, "YYYY-MM-DDTHH:mm:ss", localParts(epoch_ms)) catch {};
    return w.buffered();
}

fn expectFormat(pattern: []const u8, p: Parts, want: []const u8) !void {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try format(&w, pattern, p);
    try std.testing.expectEqualStrings(want, w.buffered());
}

test "dayjs tokens" {
    const p: Parts = .{ .year = 2026, .month = 3, .day = 7, .hour = 0, .minute = 5, .second = 9, .ms = 42, .gmtoff = -(5 * 3600 + 30 * 60) };
    try expectFormat("YYYY-MM-DD HH:mm:ss.SSS Z", p, "2026-03-07 00:05:09.042 -05:30");
    try expectFormat("YY/M/D h:m:s A ZZ", p, "26/3/7 12:5:9 AM -0530");
    // Bracketed text is literal even when it contains tokens.
    try expectFormat("[Day] DD [at] HH", p, "Day 07 at 00");
    const pm: Parts = .{ .year = 2026, .month = 12, .day = 31, .hour = 13, .minute = 0, .second = 0, .ms = 0, .gmtoff = 3600 };
    try expectFormat("hh:mm a Z", pm, "01:00 pm +01:00");
}

test "brackets, unknown letters and midnight as dayjs formats them" {
    // Expected strings from dayjs 1.11 for 2026-03-07 00:05:09.042.
    const p: Parts = .{ .year = 2026, .month = 3, .day = 7, .hour = 0, .minute = 5, .second = 9, .ms = 42, .gmtoff = 0 };
    try expectFormat("[]x", p, "[]x");
    try expectFormat("[open YYYY", p, "[open 2026");
    try expectFormat("a]b", p, "am]b");
    try expectFormat("Q YYYY", p, "Q 2026");
    try expectFormat("[[x]]", p, "[x]");
    try expectFormat("SSS[ms]", p, "042ms");
    try expectFormat("hh h A a", p, "12 12 AM am");
    var noon = p;
    noon.hour = 12;
    try expectFormat("hh h A a Z", noon, "12 12 PM pm +00:00");
}

test "isoUtc matches Date.toISOString, also before 1970" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1999-12-31T23:59:59.007Z", isoUtc(&buf, 946684799007));
    try std.testing.expectEqualStrings("1969-12-31T23:59:59.999Z", isoUtc(&buf, -1));
    try std.testing.expectEqualStrings("", isoUtc(buf[0..10], 0));
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "localParts and stamp follow TZ" {
    const old = std.c.getenv("TZ");
    var saved: [128]u8 = undefined;
    const old_z: ?[:0]const u8 = if (old) |o| try std.mem.printSentinel(&saved, "{s}", .{std.mem.span(o)}, 0) else null;
    defer {
        if (old_z) |o| _ = setenv("TZ", o.ptr, 1) else _ = unsetenv("TZ");
        initTimezone();
    }
    // 1999-12-31T23:59:59.007Z is already 2000 in Kolkata, UTC+05:30.
    _ = setenv("TZ", "Asia/Kolkata", 1);
    initTimezone();
    const p = localParts(946684799007);
    try std.testing.expectEqual(@as(i32, 2000), p.year);
    try std.testing.expectEqual(@as(u8, 1), p.month);
    try std.testing.expectEqual(@as(u8, 5), p.hour);
    try std.testing.expectEqual(@as(u8, 29), p.minute);
    try std.testing.expectEqual(@as(u16, 7), p.ms);
    try std.testing.expectEqual(@as(i32, 19800), p.gmtoff);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("2000-01-01T05:29:59", stamp(&buf, 946684799007));
}
