//! Host metrics for `rtz slist`, as pm2's lib/tools/SysMetrics.js collects
//! them: CPU, RAM, network, disk I/O and filesystem usage, as a map of
//! `{ value, type: 'metric', unit, historic: true }`. pm2's daemon keeps the
//! previous sample for the rates; rtz takes two samples `window_ms` apart.
//! macOS reports RAM and filesystems only.
const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const lib = @import("lib");
const sys = lib.sys;

const Allocator = std.mem.Allocator;
const linux = builtin.os.tag == .linux;

pub const Metric = struct { name: []const u8, value: f64, unit: []const u8 };

pub const window_ms = 500;

const Net = struct { name: []const u8, rx: u64, tx: u64, rx_err: u64, tx_err: u64, rx_drop: u64, tx_drop: u64 };
const Sample = struct {
    ms: i64,
    cpu: ?struct { idle: u64, total: u64 } = null,
    net: []const Net = &.{},
    disk: ?struct { read: u64, write: u64 } = null,
};

pub fn collect(a: Allocator, env: *const std.process.Environ.Map) ![]const Metric {
    const first = try sample(a);
    sys.sleepMs(window_ms);
    const now = try sample(a);
    const dt = @as(f64, @floatFromInt(now.ms - first.ms)) / 1000;
    var m: std.ArrayList(Metric) = .empty;

    if (now.cpu != null and first.cpu != null) {
        const d_idle: f64 = @floatFromInt(now.cpu.?.idle - first.cpu.?.idle);
        const d_total: f64 = @floatFromInt(now.cpu.?.total - first.cpu.?.total);
        const pct = if (d_total > 0) (1 - d_idle / d_total) * 100 else 0;
        try m.append(a, .{ .name = "CPU Usage", .value = fixed(std.math.clamp(pct, 0, 100), 1), .unit = "%" });
    }
    // Always present in pm2; -1 means unknown.
    try m.append(a, .{ .name = "CPU Temperature", .value = -1, .unit = "°C" });

    if (ram(a, env)) |r| {
        const total: f64 = @floatFromInt(r.total);
        try m.appendSlice(a, &.{
            .{ .name = "RAM Usage", .value = fixed(if (r.total > 0) @as(f64, @floatFromInt(r.active)) / total * 100 else 0, 1), .unit = "%" },
            .{ .name = "RAM Total", .value = total, .unit = "b" },
            .{ .name = "RAM Available", .value = @floatFromInt(r.available), .unit = "b" },
            .{ .name = "RAM Active", .value = @floatFromInt(r.active), .unit = "b" },
        });
    }

    for (now.net) |cur| {
        var rx: f64 = 0;
        var tx: f64 = 0;
        var rx_err: f64 = 0;
        var tx_err: f64 = 0;
        var rx_drop: f64 = 0;
        var tx_drop: f64 = 0;
        for (first.net) |p| if (std.mem.eql(u8, p.name, cur.name) and dt > 0) {
            rx = delta(cur.rx, p.rx) / dt / 1024 / 1024;
            tx = delta(cur.tx, p.tx) / dt / 1024 / 1024;
            rx_err = delta(cur.rx_err, p.rx_err) / dt * 60;
            tx_err = delta(cur.tx_err, p.tx_err) / dt * 60;
            rx_drop = delta(cur.rx_drop, p.rx_drop) / dt * 60;
            tx_drop = delta(cur.tx_drop, p.tx_drop) / dt * 60;
        };
        try m.appendSlice(a, &.{
            .{ .name = try a.print("net:rx_5:{s}", .{cur.name}), .value = fixed(rx, 3), .unit = "mb/s" },
            .{ .name = try a.print("net:tx_5:{s}", .{cur.name}), .value = fixed(tx, 3), .unit = "mb/s" },
            .{ .name = try a.print("net:rx_errors_60:{s}", .{cur.name}), .value = @round(rx_err), .unit = "/min" },
            .{ .name = try a.print("net:tx_errors_60:{s}", .{cur.name}), .value = @round(tx_err), .unit = "/min" },
            .{ .name = try a.print("net:rx_dropped_60:{s}", .{cur.name}), .value = @round(rx_drop), .unit = "/min" },
            .{ .name = try a.print("net:tx_dropped_60:{s}", .{cur.name}), .value = @round(tx_drop), .unit = "/min" },
        });
    }

    var reads: f64 = 0;
    var writes: f64 = 0;
    if (now.disk != null and first.disk != null and dt > 0) {
        reads = delta(now.disk.?.read, first.disk.?.read) / dt / 1024 / 1024;
        writes = delta(now.disk.?.write, first.disk.?.write) / dt / 1024 / 1024;
    }
    try m.appendSlice(a, &.{
        .{ .name = "Disk Reads", .value = fixed(reads, 3), .unit = "mb/s" },
        .{ .name = "Disk Writes", .value = fixed(writes, 3), .unit = "mb/s" },
    });
    try fsUsage(a, env, &m);
    return m.items;
}

fn delta(cur: u64, prev: u64) f64 {
    return if (cur > prev) @floatFromInt(cur - prev) else 0;
}

/// JavaScript's parseFloat(x.toFixed(digits)).
fn fixed(x: f64, comptime digits: u32) f64 {
    const f = std.math.pow(f64, 10, digits);
    return @round(x * f) / f;
}

fn sample(a: Allocator) !Sample {
    var s: Sample = .{ .ms = sys.monotonicMs() };
    if (!linux) return s;
    // os.cpus() times summed over every CPU: user + nice + sys + idle + irq.
    if (sys.readFileAlloc(a, "/proc/stat", 1 << 20)) |stat| {
        var lines = std.mem.splitScalar(u8, stat, '\n');
        var f = std.mem.tokenizeScalar(u8, lines.first(), ' ');
        _ = f.next();
        var v: [6]u64 = @splat(0);
        for (&v) |*x| x.* = std.fmt.parseInt(u64, f.next() orelse "0", 10) catch 0;
        s.cpu = .{ .idle = v[3], .total = v[0] + v[1] + v[2] + v[3] + v[5] };
    } else |_| {}

    var nets: std.ArrayList(Net) = .empty;
    if (c.opendir("/sys/class/net")) |dir| {
        defer _ = c.closedir(dir);
        while (c.readdir(dir)) |ent| {
            const name = std.mem.sliceTo(&ent.name, 0);
            if (name.len == 0 or name[0] == '.' or !ifaceName(name)) continue;
            const n = try a.dupe(u8, name);
            try nets.append(a, .{
                .name = n,
                .rx = counter(a, n, "rx_bytes"),
                .tx = counter(a, n, "tx_bytes"),
                .rx_err = counter(a, n, "rx_errors"),
                .tx_err = counter(a, n, "tx_errors"),
                .rx_drop = counter(a, n, "rx_dropped"),
                .tx_drop = counter(a, n, "tx_dropped"),
            });
        }
    }
    std.sort.insertion(Net, nets.items, {}, struct {
        fn less(_: void, l: Net, r: Net) bool {
            return std.mem.order(u8, l.name, r.name) == .lt;
        }
    }.less);
    s.net = nets.items;

    // Sectors read and written by real block devices.
    if (c.opendir("/sys/block")) |dir| {
        defer _ = c.closedir(dir);
        var read: u64 = 0;
        var write: u64 = 0;
        while (c.readdir(dir)) |ent| {
            const name = std.mem.sliceTo(&ent.name, 0);
            if (name.len == 0 or name[0] == '.') continue;
            var skip = false;
            for ([_][]const u8{ "loop", "ram", "dm-", "fd" }) |p| skip = skip or std.mem.startsWith(u8, name, p);
            if (skip) continue;
            const text = sys.readFileAlloc(a, try a.print("/sys/block/{s}/stat", .{name}), 4096) catch continue;
            var f = std.mem.tokenizeAny(u8, text, " \n");
            var i: usize = 0;
            while (f.next()) |tok| : (i += 1) {
                const n = std.fmt.parseInt(u64, tok, 10) catch 0;
                if (i == 2) read += n * 512;
                if (i == 6) write += n * 512;
            }
        }
        s.disk = .{ .read = read, .write = write };
    }
    return s;
}

/// pm2's interface name whitelist.
fn ifaceName(name: []const u8) bool {
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '_' and ch != '-') return false;
    return true;
}

fn counter(a: Allocator, iface: []const u8, file: []const u8) u64 {
    const path = a.print("/sys/class/net/{s}/statistics/{s}", .{ iface, file }) catch return 0;
    const text = sys.readFileAlloc(a, path, 64) catch return 0;
    return std.fmt.parseInt(u64, std.mem.trim(u8, text, " \n"), 10) catch 0;
}

const Ram = struct { total: u64, available: u64, active: u64 };

pub fn ram(a: Allocator, env: *const std.process.Environ.Map) ?Ram {
    if (linux) {
        const mi = sys.readFileAlloc(a, "/proc/meminfo", 1 << 20) catch return null;
        const total = meminfo(mi, "MemTotal") orelse return null;
        const avail = meminfo(mi, "MemAvailable") orelse meminfo(mi, "MemFree") orelse 0;
        return .{ .total = total, .available = avail, .active = total -| avail };
    }
    // macOS, as pm2: active pages from vm_stat, available = total - active + inactive.
    const total = std.fmt.parseInt(u64, std.mem.trim(u8, run(a, env, &.{ "sysctl", "-n", "hw.memsize" }) orelse return null, " \n"), 10) catch return null;
    const page = std.fmt.parseInt(u64, std.mem.trim(u8, run(a, env, &.{ "sysctl", "-n", "vm.pagesize" }) orelse "4096", " \n"), 10) catch 4096;
    const vm = run(a, env, &.{"vm_stat"}) orelse return .{ .total = total, .available = 0, .active = total };
    const active = (vmPages(vm, "Pages active:") orelse 0) * page;
    const inactive = (vmPages(vm, "Pages inactive:") orelse 0) * page;
    return .{ .total = total, .available = (total -| active) + inactive, .active = active };
}

fn meminfo(text: []const u8, key: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key) or line.len <= key.len or line[key.len] != ':') continue;
        var f = std.mem.tokenizeScalar(u8, line[key.len + 1 ..], ' ');
        return (std.fmt.parseInt(u64, f.next() orelse return null, 10) catch return null) * 1024;
    }
    return null;
}

fn vmPages(text: []const u8, key: []const u8) ?u64 {
    const i = std.mem.find(u8, text, key) orelse return null;
    var f = std.mem.tokenizeAny(u8, text[i + key.len ..], " .\n");
    return std.fmt.parseInt(u64, f.next() orelse return null, 10) catch null;
}

fn run(a: Allocator, env: *const std.process.Environ.Map, args: []const []const u8) ?[]const u8 {
    const exe = (sys.which(a, args[0], env.get("PATH")) catch return null) orelse return null;
    var argv = a.dupe([]const u8, args) catch return null;
    argv[0] = exe;
    return sys.captureOutput(a, argv) catch null;
}

/// pm2's fsUsage: `df -kP`, real devices and `/`, read-only mounts skipped.
fn fsUsage(a: Allocator, env: *const std.process.Environ.Map, m: *std.ArrayList(Metric)) !void {
    const out = run(a, env, &.{ "df", "-kP" }) orelse return;
    const mounts = run(a, env, &.{"mount"}) orelse "";
    var lines = std.mem.splitScalar(u8, out, '\n');
    _ = lines.next();
    while (lines.next()) |line| {
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        var p: [5][]const u8 = undefined;
        var n: usize = 0;
        while (n < 5) : (n += 1) p[n] = f.next() orelse break;
        if (n < 5) continue;
        const mount = std.mem.trim(u8, f.rest(), " ");
        if (mount.len == 0) continue;
        if (!std.mem.startsWith(u8, p[0], "/dev/") and !std.mem.eql(u8, mount, "/")) continue;
        if (readOnly(mounts, mount)) continue;
        const size: f64 = @floatFromInt(std.fmt.parseInt(u64, p[1], 10) catch 0);
        const used: f64 = @floatFromInt(std.fmt.parseInt(u64, p[2], 10) catch 0);
        const avail: f64 = @floatFromInt(std.fmt.parseInt(u64, p[3], 10) catch 0);
        if (used + avail <= 0) continue;
        try m.appendSlice(a, &.{
            .{ .name = try a.print("fs:use:{s}", .{mount}), .value = fixed(used / (used + avail) * 100, 2), .unit = "%" },
            .{ .name = try a.print("fs:size:{s}", .{mount}), .value = fixed(size / 1024 / 1024, 2), .unit = "gb" },
        });
    }
}

/// Whether `mount` output lists `point` with the ro (or read-only) option.
fn readOnly(mounts: []const u8, point: []const u8) bool {
    var lines = std.mem.splitScalar(u8, mounts, '\n');
    while (lines.next()) |line| {
        const on = std.mem.find(u8, line, " on ") orelse continue;
        const open = std.mem.findScalarLast(u8, line, '(') orelse continue;
        if (open < on + 4) continue;
        var where = std.mem.trim(u8, line[on + 4 .. open], " ");
        if (std.mem.find(u8, where, " type ")) |t| where = where[0..t];
        if (!std.mem.eql(u8, where, point)) continue;
        var opts = std.mem.tokenizeAny(u8, line[open + 1 ..], ",) ");
        while (opts.next()) |o| if (std.mem.eql(u8, o, "ro") or std.mem.eql(u8, o, "read-only")) return true;
    }
    return false;
}

// ----------------------------------------------------------------- output

/// Node's util.inspect of the map: one entry per line.
pub fn writeInspect(w: *std.Io.Writer, metrics: []const Metric) !void {
    if (metrics.len == 0) return w.writeAll("{}");
    try w.writeAll("{\n");
    for (metrics, 0..) |m, i| {
        try w.writeAll("  ");
        if (identifier(m.name)) try w.writeAll(m.name) else try w.print("'{s}'", .{m.name});
        try w.print(": {{ value: {d}, type: 'metric', unit: '{s}', historic: true }}{s}\n", .{ m.value, m.unit, if (i + 1 < metrics.len) "," else "" });
    }
    try w.writeAll("}");
}

fn identifier(s: []const u8) bool {
    if (s.len == 0 or std.ascii.isDigit(s[0])) return false;
    for (s) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '$') return false;
    return true;
}

/// pm2's treeify.asTree(map, true).
pub fn writeTree(w: *std.Io.Writer, metrics: []const Metric) !void {
    for (metrics, 0..) |m, i| {
        const last = i + 1 == metrics.len;
        try w.print("{s}─ {s}\n", .{ if (last) "└" else "├", m.name });
        const bar = if (last) " " else "│";
        try w.print("{s}  ├─ value: {d}\n{s}  ├─ type: metric\n{s}  ├─ unit: {s}\n{s}  └─ historic: true\n", .{ bar, m.value, bar, bar, m.unit, bar });
    }
}

test "slist prints like util.inspect and treeify" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    const ms = [_]Metric{ .{ .name = "CPU Usage", .value = 3.2, .unit = "%" }, .{ .name = "RAM_Total", .value = 16000000000, .unit = "b" } };
    try writeInspect(&aw.writer, &ms);
    try std.testing.expectEqualStrings(
        \\{
        \\  'CPU Usage': { value: 3.2, type: 'metric', unit: '%', historic: true },
        \\  RAM_Total: { value: 16000000000, type: 'metric', unit: 'b', historic: true }
        \\}
    , aw.written());
    aw.clearRetainingCapacity();
    try writeTree(&aw.writer, &ms);
    try std.testing.expectEqualStrings(
        \\├─ CPU Usage
        \\│  ├─ value: 3.2
        \\│  ├─ type: metric
        \\│  ├─ unit: %
        \\│  └─ historic: true
        \\└─ RAM_Total
        \\   ├─ value: 16000000000
        \\   ├─ type: metric
        \\   ├─ unit: b
        \\   └─ historic: true
        \\
    , aw.written());
    try std.testing.expect(readOnly("/dev/loop0 on /snap/x type squashfs (ro,nodev)\n/dev/vda on / type ext4 (rw)", "/snap/x"));
    try std.testing.expect(!readOnly("/dev/vda on / type ext4 (rw,relatime)", "/"));
    try std.testing.expectEqual(@as(?u64, 2048 * 1024), meminfo("MemTotal:  4096 kB\nMemAvailable:    2048 kB\n", "MemAvailable"));
}
