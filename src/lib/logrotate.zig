//! pm2-logrotate, built into the daemon. It is enabled by
//! `rtz install pm2-logrotate` and configured with the module's own keys
//! (`rtz set pm2-logrotate:max_size 10M`), read from module_conf.json.
//!
//! As in pm2-logrotate 3.x: every `workerInterval` seconds each log file at
//! or over `max_size` is rotated, and `rotateInterval` (a cron expression)
//! rotates every non-empty app log. Rotating copies `dir/app-out.log` to
//! `dir/app-out__<dateFormat>.log` (gzipped to `.log.gz` with `compress`),
//! empties the original, and keeps the `retain` newest copies. The daemon is
//! the only writer of these files, so no line is lost between copy and
//! truncate.
const std = @import("std");
const c = std.c;
const sys = @import("sys.zig");
const timefmt = @import("timefmt.zig");
const dlog = @import("daemon.zig").dlog;

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const module_name = "pm2-logrotate";
/// Where pm2 records installed modules in module_conf.json.
pub const module_db = "module-db-v2";

/// The module's package.json defaults, which `install` writes to
/// module_conf.json with these JSON types.
pub const defaults = [_]struct { key: []const u8, value: Value }{
    .{ .key = "max_size", .value = .{ .string = "10M" } },
    .{ .key = "retain", .value = .{ .string = "30" } },
    .{ .key = "compress", .value = .{ .bool = false } },
    .{ .key = "dateFormat", .value = .{ .string = "YYYY-MM-DD_HH-mm-ss" } },
    .{ .key = "workerInterval", .value = .{ .string = "30" } },
    .{ .key = "rotateInterval", .value = .{ .string = "0 0 * * *" } },
    .{ .key = "rotateModule", .value = .{ .bool = true } },
};

pub const Settings = struct {
    /// null: never rotate by size (a max_size that is not a number).
    max_size: ?u64 = 10 * 1024 * 1024,
    /// null: keep every rotated file.
    retain: ?u32 = 30,
    compress: bool = false,
    date_format: []const u8 = "YYYY-MM-DD_HH-mm-ss",
    worker_interval_ms: i64 = 30_000,
    /// null: no scheduled rotation (an invalid rotateInterval).
    cron: ?Cron = Cron.parse("0 0 * * *") catch unreachable,
    /// Time zone of the date in rotated file names; local time when null.
    tz: ?[:0]const u8 = null,

    /// Reads the module's keys the way pm2-logrotate does. Missing keys take
    /// the package defaults; `rotateModule` has no effect, since rtz has no
    /// other modules.
    pub fn parse(a: Allocator, conf: ?Value) !Settings {
        var s: Settings = .{};
        const obj = if (conf) |v| (if (v == .object) v.object else return s) else return s;
        if (obj.get("max_size")) |v| s.max_size = parseSize(try text(a, v));
        if (obj.get("retain")) |v| s.retain = std.math.cast(u32, parseIntPrefix(try text(a, v)) orelse -1);
        if (obj.get("compress")) |v| s.compress = std.mem.eql(u8, try text(a, v), "true");
        if (obj.get("dateFormat")) |v| {
            const f = try text(a, v);
            // `conf` is freed after configure(); keep a copy in `a`.
            if (f.len > 0) s.date_format = try a.dupe(u8, f);
        }
        if (obj.get("workerInterval")) |v| if (parseIntPrefix(try text(a, v))) |n| {
            s.worker_interval_ms = @max(n, 1) * 1000;
        };
        if (obj.get("rotateInterval")) |v| {
            const expr = try text(a, v);
            if (expr.len > 0) s.cron = Cron.parse(expr) catch |e| blk: {
                dlog("[pm2-logrotate] Invalid rotateInterval \"{s}\": {s}", .{ expr, @errorName(e) });
                break :blk null;
            };
        }
        if (obj.get("TZ")) |v| {
            const tz = try text(a, v);
            if (tz.len > 0) s.tz = try sys.dupeZ(a, tz);
        }
        return s;
    }
};

/// A module setting as text: pm2 stores CLI values as strings, but `install`
/// writes booleans.
fn text(a: Allocator, v: Value) ![]const u8 {
    return switch (v) {
        .string => |s| s,
        .bool => |b| if (b) "true" else "false",
        .integer => |n| try a.print("{d}", .{n}),
        .float => |f| try a.print("{d}", .{f}),
        else => "",
    };
}

/// JavaScript's parseInt(s, 10): leading digits after optional space and sign.
fn parseIntPrefix(s: []const u8) ?i64 {
    const t = std.mem.trimStart(u8, s, " \t\n\r");
    var end: usize = 0;
    if (end < t.len and (t[end] == '-' or t[end] == '+')) end += 1;
    const digits_start = end;
    while (end < t.len and std.ascii.isDigit(t[end])) end += 1;
    if (end == digits_start) return null;
    return std.fmt.parseInt(i64, t[0..end], 10) catch null;
}

/// pm2-logrotate's get_limit_size(): "" is 10M, a K/M/G suffix multiplies.
fn parseSize(s: []const u8) ?u64 {
    if (s.len == 0) return 10 * 1024 * 1024;
    const mult: u64 = switch (s[s.len - 1]) {
        'G' => 1024 * 1024 * 1024,
        'M' => 1024 * 1024,
        'K' => 1024,
        else => 1,
    };
    const n = parseIntPrefix(s) orelse return null;
    if (n < 0) return null;
    return @as(u64, @intCast(n)) *| mult;
}

// ------------------------------------------------------------------- cron

/// A cron expression as node-schedule (pm2-logrotate's scheduler) reads it:
/// five fields, or six with seconds first. Fields take `*`, numbers, `a-b`
/// ranges, `,` lists, `/n` steps, and month and weekday names; `?` is `*`.
/// When both day fields are restricted, a day matching either one matches.
pub const Cron = struct {
    second: u64,
    minute: u64,
    hour: u64,
    day: u64,
    month: u64,
    weekday: u64,
    day_any: bool,
    weekday_any: bool,

    pub const ParseError = error{ WrongFieldCount, BadField };

    pub fn parse(expr: []const u8) ParseError!Cron {
        var fields: [6][]const u8 = undefined;
        var n: usize = 0;
        var it = std.mem.tokenizeAny(u8, expr, " \t");
        while (it.next()) |f| {
            if (n == fields.len) return error.WrongFieldCount;
            fields[n] = f;
            n += 1;
        }
        if (n != 5 and n != 6) return error.WrongFieldCount;
        const f = if (n == 6) fields[0..6] else blk: {
            fields[5] = fields[4];
            fields[4] = fields[3];
            fields[3] = fields[2];
            fields[2] = fields[1];
            fields[1] = fields[0];
            fields[0] = "0";
            break :blk fields[0..6];
        };
        var weekday = try parseField(f[5], 0, 7, &weekday_names);
        // 7 is Sunday, like 0.
        if (weekday & (1 << 7) != 0) weekday = (weekday | 1) & ~@as(u64, 1 << 7);
        return .{
            .second = try parseField(f[0], 0, 59, null),
            .minute = try parseField(f[1], 0, 59, null),
            .hour = try parseField(f[2], 0, 23, null),
            .day = try parseField(f[3], 1, 31, null),
            .month = try parseField(f[4], 1, 12, &month_names),
            .weekday = weekday,
            .day_any = f[3][0] == '*' or f[3][0] == '?',
            .weekday_any = f[5][0] == '*' or f[5][0] == '?',
        };
    }

    const month_names = [_][]const u8{ "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec" };
    const weekday_names = [_][]const u8{ "sun", "mon", "tue", "wed", "thu", "fri", "sat" };

    fn parseField(field: []const u8, min: u6, max: u6, names: ?[]const []const u8) ParseError!u64 {
        var mask: u64 = 0;
        var parts = std.mem.splitScalar(u8, field, ',');
        while (parts.next()) |part| {
            var range = part;
            var step: u64 = 1;
            if (std.mem.findScalar(u8, part, '/')) |i| {
                range = part[0..i];
                step = std.fmt.parseInt(u6, part[i + 1 ..], 10) catch return error.BadField;
                if (step == 0) return error.BadField;
            }
            var lo: u64 = min;
            var hi: u64 = max;
            if (!std.mem.eql(u8, range, "*") and !std.mem.eql(u8, range, "?")) {
                if (std.mem.findScalar(u8, range, '-')) |i| {
                    lo = try value(range[0..i], min, max, names);
                    hi = try value(range[i + 1 ..], min, max, names);
                    if (hi < lo) return error.BadField;
                } else {
                    lo = try value(range, min, max, names);
                    // "5/10" runs from 5 to the end; a plain "5" is just 5.
                    if (step == 1) hi = lo;
                }
            }
            var v = lo;
            while (v <= hi) : (v += step) mask |= @as(u64, 1) << @intCast(v);
        }
        return mask;
    }

    fn value(s: []const u8, min: u6, max: u6, names: ?[]const []const u8) ParseError!u64 {
        if (names) |list| for (list, 0..) |name, i| {
            if (std.ascii.eqlIgnoreCase(s, name)) return min + i;
        };
        const v = std.fmt.parseInt(u6, s, 10) catch return error.BadField;
        if (v < min or v > max) return error.BadField;
        return v;
    }

    fn has(mask: u64, v: c_int) bool {
        return mask & (@as(u64, 1) << @intCast(v)) != 0;
    }

    fn dayMatches(cr: Cron, tm: *const Tm) bool {
        const d = has(cr.day, tm.tm_mday);
        const w = has(cr.weekday, tm.tm_wday);
        if (cr.day_any) return w;
        if (cr.weekday_any) return d;
        return d or w;
    }

    /// The first matching second after `after` (Unix seconds), in local
    /// time; null when nothing matches within a few years (like Feb 30).
    pub fn next(cr: Cron, after: i64) ?i64 {
        var t = after + 1;
        var steps: usize = 0;
        while (steps < 100_000) : (steps += 1) {
            var tm = localTm(t);
            if (!has(cr.month, tm.tm_mon + 1)) {
                tm.tm_mon += 1;
                tm.tm_mday = 1;
                tm.tm_hour = 0;
                tm.tm_min = 0;
                tm.tm_sec = 0;
            } else if (!cr.dayMatches(&tm)) {
                tm.tm_mday += 1;
                tm.tm_hour = 0;
                tm.tm_min = 0;
                tm.tm_sec = 0;
            } else if (!has(cr.hour, tm.tm_hour)) {
                tm.tm_hour += 1;
                tm.tm_min = 0;
                tm.tm_sec = 0;
            } else if (!has(cr.minute, tm.tm_min)) {
                tm.tm_min += 1;
                tm.tm_sec = 0;
            } else if (!has(cr.second, tm.tm_sec)) {
                tm.tm_sec += 1;
            } else return t;
            tm.tm_isdst = -1;
            // Around DST changes mktime can land on the same second again.
            t = @max(@as(i64, mktime(&tm)), t + 1);
        }
        return null;
    }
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
extern "c" fn localtime_r(t: *const c.time_t, out: *Tm) ?*Tm;
extern "c" fn mktime(tm: *Tm) c.time_t;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
extern "c" fn truncate(path: [*:0]const u8, length: c.off_t) c_int;

fn localTm(t: i64) Tm {
    const secs: c.time_t = @intCast(t);
    var tm: Tm = undefined;
    _ = localtime_r(&secs, &tm);
    return tm;
}

/// Local time parts in time zone `tz`, by switching TZ for the call: the
/// daemon is single-threaded and builds each app's environment itself.
fn partsInZone(gpa: Allocator, tz: [:0]const u8, epoch_ms: i64) timefmt.Parts {
    const old: ?[:0]u8 = if (c.getenv("TZ")) |v| sys.dupeZ(gpa, std.mem.span(v)) catch null else null;
    defer if (old) |o| gpa.free(o);
    _ = setenv("TZ", tz.ptr, 1);
    timefmt.initTimezone();
    defer {
        if (old) |o| _ = setenv("TZ", o.ptr, 1) else _ = unsetenv("TZ");
        timefmt.initTimezone();
    }
    return timefmt.localParts(epoch_ms);
}

// ------------------------------------------------------------- rotation

/// The daemon's rotation state: settings and when the next checks are due.
pub const Rotator = struct {
    arena: std.heap.ArenaAllocator,
    enabled: bool = false,
    settings: Settings = .{},
    /// Monotonic time of the next size check.
    next_check: i64 = 0,
    /// Wall-clock Unix seconds of the next scheduled rotation.
    next_cron: ?i64 = null,

    pub fn init(gpa: Allocator) Rotator {
        return .{ .arena = .init(gpa) };
    }

    /// Applies module_conf.json (its parsed root object, or null when
    /// missing): rotation runs while the module is installed.
    pub fn configure(r: *Rotator, root: ?Value) void {
        _ = r.arena.reset(.free_all);
        const a = r.arena.allocator();
        const obj = if (root) |v| (if (v == .object) v.object else null) else null;
        const installed = if (obj) |o| (if (o.get(module_db)) |db| db == .object and db.object.get(module_name) != null else false) else false;
        r.enabled = installed;
        r.settings = .{};
        r.next_cron = null;
        if (!installed) return;
        r.settings = Settings.parse(a, obj.?.get(module_name)) catch .{};
        r.next_check = sys.monotonicMs() + r.settings.worker_interval_ms;
        if (r.settings.cron) |cr| r.next_cron = cr.next(@divFloor(sys.realtimeMs(), 1000));
    }

    pub const Due = struct { worker: bool, cron: bool };

    /// Which checks are due now; advances their next times.
    pub fn due(r: *Rotator) ?Due {
        if (!r.enabled) return null;
        const now = sys.monotonicMs();
        const wall_s = @divFloor(sys.realtimeMs(), 1000);
        var d: Due = .{ .worker = false, .cron = false };
        if (now >= r.next_check) {
            d.worker = true;
            r.next_check = now + r.settings.worker_interval_ms;
        }
        if (r.next_cron) |t| if (wall_s >= t) {
            d.cron = true;
            r.next_cron = r.settings.cron.?.next(wall_s);
        };
        return if (d.worker or d.cron) d else null;
    }

    /// Rotates `path` when it is not empty and reached max_size, or always
    /// with `force`.
    pub fn rotateFile(r: *Rotator, gpa: Allocator, path: [:0]const u8, force: bool) void {
        if (std.mem.eql(u8, path, "/dev/null")) return;
        const fd = c.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (fd < 0) return;
        defer sys.close(fd);
        const size = c.lseek(fd, 0, c.SEEK.END);
        if (size <= 0) return;
        if (!force) {
            const limit = r.settings.max_size orelse return;
            if (@as(u64, @intCast(size)) < limit) return;
        }
        _ = c.lseek(fd, 0, c.SEEK.SET);

        const s = r.settings;
        const parts = if (s.tz) |tz| partsInZone(gpa, tz, sys.realtimeMs()) else timefmt.localParts(sys.realtimeMs());
        var tbuf: [256]u8 = undefined;
        var tw: std.Io.Writer = .fixed(&tbuf);
        timefmt.format(&tw, s.date_format, parts) catch {};
        const ext = extname(path);
        const archive = gpa.printSentinel("{s}__{s}{s}{s}", .{
            path[0 .. path.len - ext.len], tw.buffered(), ext, if (s.compress) ".gz" else "",
        }, 0) catch return;
        defer gpa.free(archive);

        copy(gpa, fd, archive, s.compress) catch |e| {
            dlog("[pm2-logrotate] Could not rotate {s}: {s}", .{ path, @errorName(e) });
            // Drop the incomplete archive; the source is kept for the next try.
            _ = c.unlink(archive.ptr);
            return;
        };
        if (truncate(path.ptr, 0) != 0) {
            dlog("[pm2-logrotate] Could not empty {s}", .{path});
            return;
        }
        dlog("[pm2-logrotate] \"{s}\" has been created", .{archive});
        if (s.retain) |keep| deleteOld(gpa, path, keep) catch |e|
            dlog("[pm2-logrotate] Could not clean up rotated copies of {s}: {s}", .{ path, @errorName(e) });
    }
};

/// Node's path.extname: from the last '.' of the base name, unless the base
/// name starts with it.
fn extname(path: []const u8) []const u8 {
    const base = std.Io.Dir.path.basename(path);
    const dot = std.mem.findScalarLast(u8, base, '.') orelse return "";
    return if (dot == 0) "" else base[dot..];
}

/// Copies all of `src` to a new `dst`, through gzip when `gzip` is set.
fn copy(gpa: Allocator, src: c.fd_t, dst: [:0]const u8, gzip: bool) !void {
    const out = c.open(dst.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(c_uint, 0o644));
    if (out < 0) return error.CreateFailed;
    defer sys.close(out);
    var out_buf: [64 * 1024]u8 = undefined;
    var fw: FdWriter = .{ .fd = out, .interface = .{ .buffer = &out_buf, .vtable = &.{ .drain = FdWriter.drain } } };

    var flate: ?*std.compress.flate.Compress = null;
    var window: []u8 = &.{};
    defer if (flate) |f| {
        gpa.free(window);
        gpa.destroy(f);
    };
    if (gzip) {
        window = try gpa.alloc(u8, std.compress.flate.max_window_len);
        errdefer gpa.free(window);
        const f = try gpa.create(std.compress.flate.Compress);
        f.* = try .init(&fw.interface, window, .gzip, .default);
        flate = f;
    }
    const w = if (flate) |f| &f.writer else &fw.interface;

    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = c.read(src, &buf, buf.len);
        if (n < 0) {
            if (sys.errno() == .INTR) continue;
            return error.ReadFailed;
        }
        if (n == 0) break;
        try w.writeAll(buf[0..@intCast(n)]);
    }
    if (flate) |f| try f.finish();
    try fw.interface.flush();
}

/// A std.Io.Writer over a blocking file descriptor.
const FdWriter = struct {
    fd: c.fd_t,
    interface: std.Io.Writer,

    fn writeFd(fd: c.fd_t, bytes: []const u8) std.Io.Writer.Error!void {
        var rest = bytes;
        while (rest.len > 0) {
            const n = c.write(fd, rest.ptr, rest.len);
            if (n < 0) {
                if (sys.errno() == .INTR) continue;
                return error.WriteFailed;
            }
            rest = rest[@intCast(n)..];
        }
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const fd = @as(*FdWriter, @fieldParentPtr("interface", w)).fd;
        try writeFd(fd, w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try writeFd(fd, d);
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| try writeFd(fd, last);
        return n + last.len * splat;
    }
};

/// pm2-logrotate's delete_old(): of the rotated copies of `path` (the base
/// name, "__", ending in its extension or that plus ".gz"), keeps the `keep`
/// that sort last, which are the newest with the default dateFormat.
fn deleteOld(gpa: Allocator, path: []const u8, keep: u32) !void {
    const ext = extname(path);
    const base = std.Io.Dir.path.basename(path);
    const prefix = try gpa.print("{s}__", .{base[0 .. base.len - ext.len]});
    defer gpa.free(prefix);
    const dir = std.Io.Dir.path.dirname(path) orelse ".";
    const dir_z = try sys.dupeZ(gpa, dir);
    defer gpa.free(dir_z);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var names: std.ArrayList([]const u8) = .empty;
    const dp = c.opendir(dir_z.ptr) orelse return error.OpenDirFailed;
    defer _ = c.closedir(dp);
    while (c.readdir(dp)) |ent| {
        const name = std.mem.sliceTo(&ent.name, 0);
        if (!std.mem.startsWith(u8, name, prefix)) continue;
        if (!std.mem.endsWith(u8, name, ext) and !(std.mem.endsWith(u8, name, ".gz") and std.mem.endsWith(u8, name[0 .. name.len - 3], ext))) continue;
        try names.append(a, try a.dupe(u8, name));
    }
    if (names.items.len <= keep) return;
    std.mem.sort([]const u8, names.items, {}, struct {
        fn gt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .gt;
        }
    }.gt);
    for (names.items[keep..]) |name| {
        const full = try a.printSentinel("{s}/{s}", .{ dir, name }, 0);
        if (c.unlink(full.ptr) == 0) dlog("[pm2-logrotate] \"{s}\" has been deleted", .{name});
    }
}

// ------------------------------------------------------------------ tests

const testing = std.testing;
extern "c" fn system(command: [*:0]const u8) c_int;

/// Runs `body` with TZ set, restoring the previous value.
fn withTz(tz: [:0]const u8, comptime body: fn () anyerror!void) !void {
    const old = c.getenv("TZ");
    var saved: [128]u8 = undefined;
    const old_z: ?[:0]const u8 = if (old) |o| std.mem.printSentinel(&saved, "{s}", .{std.mem.span(o)}, 0) catch null else null;
    _ = setenv("TZ", tz.ptr, 1);
    timefmt.initTimezone();
    defer {
        if (old_z) |o| _ = setenv("TZ", o.ptr, 1) else _ = unsetenv("TZ");
        timefmt.initTimezone();
    }
    try body();
}

fn expectNext(expr: []const u8, after: i64, want: i64) !void {
    const got = (try Cron.parse(expr)).next(after) orelse return error.NoMatch;
    if (got != want) {
        std.debug.print("{s}: want {d}, got {d}\n", .{ expr, want, got });
        return error.TestUnexpectedResult;
    }
}

test "cron next in UTC" {
    try withTz("UTC", struct {
        fn run() !void {
            // 2026-03-07 10:20:30 UTC, a Saturday.
            const t: i64 = 1772878830;
            try expectNext("0 0 * * *", t, 1772928000); // 2026-03-08 00:00
            try expectNext("*/15 * * * *", t, 1772879400); // 10:30
            try expectNext("* * * * * *", t, t + 1);
            try expectNext("*/10 * * * * *", t, t + 10); // :40
            try expectNext("30 9 * * MON-FRI", t, 1773048600); // Mon 03-09 09:30
            try expectNext("0 0 1 jan *", t, 1798761600); // 2027-01-01
            try expectNext("0 12 * * 7", t, 1772971200); // Sunday 03-08 12:00
            // Both day fields restricted: the 10th or any Sunday, whichever is first.
            try expectNext("0 0 10 * 0", t, 1772928000);
            try expectNext("0 0 29 2 *", t, 1835395200); // the next leap day, 2028-02-29
        }
    }.run);
}

test "cron next follows local time across DST" {
    try withTz("Europe/Berlin", struct {
        fn run() !void {
            // Midnight CET before the switch, then midnight CEST after it.
            try expectNext("0 0 * * *", 1774738799, 1774738800);
            try expectNext("0 0 * * *", 1774738800, 1774821600);
        }
    }.run);
}

test "cron rejects bad expressions and impossible dates" {
    try testing.expectError(error.WrongFieldCount, Cron.parse("* * * *"));
    try testing.expectError(error.BadField, Cron.parse("60 * * * *"));
    try testing.expectError(error.BadField, Cron.parse("* * * * 8"));
    try testing.expectError(error.BadField, Cron.parse("5-1 * * * *"));
    try testing.expectError(error.BadField, Cron.parse("*/0 * * * *"));
    try testing.expectEqual(null, (try Cron.parse("0 0 30 2 *")).next(1772878830));
}

test "settings follow pm2-logrotate's parsing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const conf = try std.json.parseFromSliceLeaky(Value, a,
        \\{"max_size":"300K","retain":"all","compress":"true","workerInterval":"5","TZ":"Etc/GMT-2","rotateInterval":"nope"}
    , .{});
    const s = try Settings.parse(a, conf);
    try testing.expectEqual(300 * 1024, s.max_size.?);
    try testing.expectEqual(null, s.retain);
    try testing.expect(s.compress);
    try testing.expectEqual(5000, s.worker_interval_ms);
    try testing.expectEqual(null, s.cron);
    try testing.expectEqualStrings("Etc/GMT-2", s.tz.?);
    try testing.expectEqualStrings("YYYY-MM-DD_HH-mm-ss", s.date_format);
    try testing.expectEqual(1 << 20, parseSize("1M").?);
    try testing.expectEqual(1234, parseSize("1234").?);
    try testing.expectEqual(null, parseSize("big"));
    try testing.expectEqualStrings(".log", extname("/a/b.c/app-out.log"));
    try testing.expectEqualStrings("", extname("/a/b.c/app"));
    try testing.expectEqualStrings("", extname("/a/.hidden"));
}

test "rotation copies, gzips, empties and retains" {
    const gpa = testing.allocator;
    var tmp_buf: [64]u8 = undefined;
    const dir = try std.mem.printSentinel(&tmp_buf, "/tmp/rtz-rotate-test-{d}", .{c.getpid()}, 0);
    try sys.mkdirP(gpa, dir);
    const rm = try gpa.printSentinel("rm -rf {s}", .{dir}, 0);
    defer gpa.free(rm);
    defer _ = system(rm.ptr);

    const log = try gpa.printSentinel("{s}/app-out.log", .{dir}, 0);
    defer gpa.free(log);
    var content_buf: std.ArrayList(u8) = .empty;
    defer content_buf.deinit(gpa);
    for (0..500) |_| try content_buf.appendSlice(gpa, "line one\nline two\n");
    const content = content_buf.items;
    try sys.writeFileAtomic(gpa, log, content);
    // Copies of another file with a shared prefix must survive retain.
    const other = try gpa.print("{s}/app-out-1__2000-01-01_00-00-00.log", .{dir});
    defer gpa.free(other);
    try sys.writeFileAtomic(gpa, other, "x");
    for ([_][]const u8{ "2000-01-01_00-00-01.log", "2000-01-01_00-00-02.log.gz" }) |suffix| {
        const old = try gpa.print("{s}/app-out__{s}", .{ dir, suffix });
        defer gpa.free(old);
        try sys.writeFileAtomic(gpa, old, "old");
    }

    var r: Rotator = .init(gpa);
    defer r.arena.deinit();
    r.enabled = true;
    r.settings = .{ .max_size = 1 << 20, .retain = 2, .compress = true, .date_format = "[stamp]" };
    const gz_path = try gpa.printSentinel("{s}/app-out__stamp.log.gz", .{dir}, 0);
    defer gpa.free(gz_path);
    // Under max_size and not forced: left alone.
    r.rotateFile(gpa, log, false);
    try testing.expect(!sys.exists(gz_path));
    r.rotateFile(gpa, log, true);

    const empty = try sys.readFileAlloc(gpa, log, 1 << 20);
    defer gpa.free(empty);
    try testing.expectEqual(0, empty.len);
    const gz = try sys.readFileAlloc(gpa, gz_path, 1 << 20);
    defer gpa.free(gz);
    try testing.expect(gz.len < content.len);
    var in: std.Io.Reader = .fixed(gz);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var dec: std.compress.flate.Decompress = .init(&in, .gzip, &window);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    _ = try dec.reader.streamRemaining(&out.writer);
    try testing.expectEqualStrings(content, out.written());

    // retain 2 keeps "stamp" and the ...02.log.gz copy; ...01 goes.
    const kept = [_]struct { name: []const u8, there: bool }{
        .{ .name = "app-out__2000-01-01_00-00-01.log", .there = false },
        .{ .name = "app-out__2000-01-01_00-00-02.log.gz", .there = true },
        .{ .name = "app-out-1__2000-01-01_00-00-00.log", .there = true },
    };
    for (kept) |k| {
        const p = try gpa.printSentinel("{s}/{s}", .{ dir, k.name }, 0);
        defer gpa.free(p);
        try testing.expectEqual(k.there, sys.exists(p));
    }
}

test "settings read the JSON types install writes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const conf = try std.json.parseFromSliceLeaky(Value, a,
        \\{"max_size":"2G","retain":3,"compress":true,"workerInterval":0.5,"dateFormat":"YYYY","rotateInterval":"*/5 * * * *","TZ":""}
    , .{});
    const s = try Settings.parse(a, conf);
    try testing.expectEqual(2 << 30, s.max_size.?);
    try testing.expectEqual(3, s.retain.?);
    try testing.expect(s.compress);
    // parseInt("0.5") is 0, and the worker runs at least every second.
    try testing.expectEqual(1000, s.worker_interval_ms);
    try testing.expectEqualStrings("YYYY", s.date_format);
    try testing.expectEqual(@as(?i64, 300), s.cron.?.next(1));
    try testing.expectEqual(null, s.tz);
    // Not an object, or a negative retain: defaults and keep-all.
    try testing.expectEqual(30, (try Settings.parse(a, .{ .integer = 1 })).retain.?);
    const neg = try std.json.parseFromSliceLeaky(Value, a, "{\"retain\":\"-1\",\"max_size\":\"-5K\",\"compress\":null}", .{});
    const n = try Settings.parse(a, neg);
    try testing.expectEqual(null, n.retain);
    try testing.expectEqual(null, n.max_size);
    try testing.expect(!n.compress);
}

test "rotation runs only while the module is installed" {
    var r: Rotator = .init(testing.allocator);
    defer r.arena.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    r.configure(try std.json.parseFromSliceLeaky(Value, a, "{\"pm2-logrotate\":{\"workerInterval\":\"60\"}}", .{}));
    try testing.expect(!r.enabled);
    try testing.expectEqual(null, r.due());
    r.configure(try std.json.parseFromSliceLeaky(Value, a,
        \\{"module-db-v2":{"pm2-logrotate":{}},"pm2-logrotate":{"workerInterval":"60","rotateInterval":"0 0 1 1 *"}}
    , .{}));
    try testing.expect(r.enabled);
    try testing.expectEqual(60_000, r.settings.worker_interval_ms);
    // The first checks are a worker interval and the next 1 January away.
    try testing.expectEqual(null, r.due());
    r.next_check = 0;
    const d = r.due().?;
    try testing.expect(d.worker and !d.cron);
    try testing.expect(r.next_check > sys.monotonicMs());
    r.next_cron = 0;
    try testing.expect(r.due().?.cron);
    try testing.expect(r.next_cron.? > @divFloor(sys.realtimeMs(), 1000));
    r.configure(null);
    try testing.expect(!r.enabled and r.next_cron == null);
}

test "rotation by size, without gzip, named in the configured zone" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try a.printSentinel("/tmp/rtz-rotate-size-{d}", .{c.getpid()}, 0);
    try sys.mkdirP(gpa, dir);
    const rm = try a.printSentinel("rm -rf {s}", .{dir}, 0);
    defer _ = system(rm.ptr);
    const log = try a.printSentinel("{s}/web.log", .{dir}, 0);
    var r: Rotator = .init(gpa);
    defer r.arena.deinit();
    r.enabled = true;
    // Etc/GMT-14 is UTC+14, so the year differs from UTC's only on 31 Dec;
    // compare with the same zone instead of hard-coding it.
    r.settings = .{ .max_size = 4, .retain = null, .date_format = "YYYY", .tz = "Etc/GMT-14" };
    const year = partsInZone(gpa, "Etc/GMT-14", sys.realtimeMs()).year;
    const archive = try a.printSentinel("{s}/web__{d}.log", .{ dir, year }, 0);

    // Empty and under-size files stay; /dev/null and missing files are ignored.
    try sys.writeFileAtomic(gpa, log, "");
    r.rotateFile(gpa, log, true);
    try sys.writeFileAtomic(gpa, log, "abc");
    r.rotateFile(gpa, log, false);
    r.rotateFile(gpa, "/dev/null", true);
    r.rotateFile(gpa, try a.printSentinel("{s}/missing.log", .{dir}, 0), true);
    try testing.expect(!sys.exists(archive));

    // At max_size the copy is plain text and the log is emptied.
    try sys.writeFileAtomic(gpa, log, "abcd");
    r.rotateFile(gpa, log, false);
    try testing.expectEqualStrings("abcd", try sys.readFileAlloc(a, archive, 64));
    try testing.expectEqualStrings("", try sys.readFileAlloc(a, log, 64));

    // When the archive cannot be written, the log keeps its lines.
    try sys.writeFileAtomic(gpa, log, "efgh");
    _ = c.unlink(archive.ptr);
    try sys.mkdirP(gpa, archive);
    r.rotateFile(gpa, log, true);
    try testing.expectEqualStrings("efgh", try sys.readFileAlloc(a, log, 64));
    // A size limit that is not a number never rotates by size.
    r.settings.max_size = null;
    r.rotateFile(gpa, log, false);
    try testing.expectEqualStrings("efgh", try sys.readFileAlloc(a, log, 64));
}
