//! RTZ_HOME/module_conf.json, as pm2's `set`, `unset`, `get`, `install` and
//! `uninstall` edit ~/.pm2/module_conf.json: module settings live under the
//! module's name and installed modules under "module-db-v2". The client edits
//! the file; the daemon rereads it on `reloadModuleConf` and at startup.
const std = @import("std");
const sys = @import("sys.zig");
const logrotate = @import("logrotate.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

/// The pm2-logrotate release whose behavior rtz follows.
const module_version = "3.0.1";

/// The file's root object; empty when it does not exist yet.
pub fn load(a: Allocator, path: []const u8) !ObjectMap {
    const text = sys.readFileAlloc(a, path, 1024 * 1024) catch |e| switch (e) {
        error.FileNotFound => return .empty,
        else => return e,
    };
    const v = std.json.parseFromSliceLeaky(Value, a, text, .{}) catch return error.InvalidModuleConf;
    return if (v == .object) v.object else error.InvalidModuleConf;
}

/// Writes the file with pm2's 4-space indentation.
pub fn save(a: Allocator, path: []const u8, root: ObjectMap) !void {
    const text = try std.json.Stringify.valueAlloc(a, Value{ .object = root }, .{ .whitespace = .indent_4 });
    try sys.writeFileAtomic(a, path, text);
}

/// pm2's splitKey(): "mod:key" or "mod.key" (dots win), quotes removed.
pub fn splitKey(a: Allocator, key: []const u8) ![]const []const u8 {
    const sep: u8 = if (std.mem.findScalar(u8, key, '.') != null) '.' else if (std.mem.findScalar(u8, key, ':') != null) ':' else return a.dupe([]const u8, &.{key});
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, key, sep);
    while (it.next()) |p| {
        const unquoted = try std.mem.replaceOwned(u8, a, p, "\"", "");
        if (unquoted.len > 0) try parts.append(a, unquoted);
    }
    if (parts.items.len == 0) return error.InvalidKey;
    return parts.items;
}

pub fn set(a: Allocator, root: *ObjectMap, key: []const u8, value: Value) !void {
    const parts = try splitKey(a, key);
    var obj = root;
    for (parts[0 .. parts.len - 1]) |k| {
        const gop = try obj.getOrPut(a, k);
        if (!gop.found_existing or gop.value_ptr.* != .object) gop.value_ptr.* = .{ .object = .empty };
        obj = &gop.value_ptr.object;
    }
    try obj.put(a, parts[parts.len - 1], value);
}

pub fn get(a: Allocator, root: ObjectMap, key: []const u8) !?Value {
    var v: Value = .{ .object = root };
    for (try splitKey(a, key)) |k| {
        if (v != .object) return null;
        v = v.object.get(k) orelse return null;
    }
    return v;
}

/// Removes `key`; "all" empties the file, as in pm2. Returns whether it existed.
pub fn unset(a: Allocator, root: *ObjectMap, key: []const u8) !bool {
    if (std.mem.eql(u8, key, "all")) {
        root.* = .empty;
        return true;
    }
    const parts = try splitKey(a, key);
    var obj = root;
    for (parts[0 .. parts.len - 1]) |k| {
        const v = obj.getPtr(k) orelse return false;
        if (v.* != .object) return false;
        obj = &v.object;
    }
    return obj.orderedRemove(parts[parts.len - 1]);
}

/// `install pm2-logrotate`: adds the module's default settings that are not
/// set yet, and records it as installed.
pub fn install(a: Allocator, root: *ObjectMap) !void {
    for (logrotate.defaults) |d| {
        const key = try a.print("{s}:{s}", .{ logrotate.module_name, d.key });
        if (try get(a, root.*, key) == null) try set(a, root, key, d.value);
    }
    var entry: ObjectMap = .empty;
    try entry.put(a, "uid", .null);
    try entry.put(a, "gid", .null);
    try entry.put(a, "version", .{ .string = module_version });
    try set(a, root, logrotate.module_db ++ ":" ++ logrotate.module_name, .{ .object = entry });
}

/// `uninstall pm2-logrotate`: forgets the module and keeps its settings, as
/// pm2 does. Returns whether it was installed.
pub fn uninstall(a: Allocator, root: *ObjectMap) !bool {
    return unset(a, root, logrotate.module_db ++ ":" ++ logrotate.module_name);
}

/// A value as pm2 prints it with JavaScript's string conversion.
pub fn valueText(a: Allocator, v: Value) ![]const u8 {
    return switch (v) {
        .string => |s| s,
        .bool => |b| if (b) "true" else "false",
        .null => "null",
        .integer => |n| try a.print("{d}", .{n}),
        .float => |f| try a.print("{d}", .{f}),
        .number_string => |s| s,
        .array, .object => "[object Object]",
    };
}

/// pm2's dispKeys(): each module's settings as `set` command lines. The
/// installed-modules record is left out, since it is not a setting.
pub fn display(a: Allocator, w: *std.Io.Writer, root: ObjectMap, only: ?[]const u8) !void {
    var it = root.iterator();
    while (it.next()) |e| {
        const name = e.key_ptr.*;
        if (e.value_ptr.* != .object or std.mem.eql(u8, name, logrotate.module_db)) continue;
        if (only) |o| if (!std.mem.eql(u8, o, name)) continue;
        try w.print("Module: {s}\n", .{name});
        var sub = e.value_ptr.object.iterator();
        while (sub.next()) |s| try w.print("$ rtz set {s}:{s} {s}\n", .{ name, s.key_ptr.*, try valueText(a, s.value_ptr.*) });
    }
}

test "install keeps user settings and set/unset edit nested keys" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var root: ObjectMap = .empty;
    try set(a, &root, "pm2-logrotate:max_size", .{ .string = "1K" });
    try set(a, &root, "other.key", .{ .string = "v" });
    try install(a, &root);
    try std.testing.expectEqualStrings("1K", (try get(a, root, "pm2-logrotate:max_size")).?.string);
    try std.testing.expectEqualStrings("30", (try get(a, root, "pm2-logrotate:retain")).?.string);
    try std.testing.expectEqual(false, (try get(a, root, "pm2-logrotate:compress")).?.bool);
    try std.testing.expect((try get(a, root, "module-db-v2:pm2-logrotate")) != null);

    var aw: std.Io.Writer.Allocating = .init(a);
    try display(a, &aw.writer, root, "pm2-logrotate");
    try std.testing.expect(std.mem.startsWith(u8, aw.written(), "Module: pm2-logrotate\n$ rtz set pm2-logrotate:max_size 1K\n$ rtz set pm2-logrotate:retain 30\n"));

    try std.testing.expect(try uninstall(a, &root));
    try std.testing.expect(!try uninstall(a, &root));
    try std.testing.expectEqualStrings("1K", (try get(a, root, "pm2-logrotate:max_size")).?.string);
    try std.testing.expect(try unset(a, &root, "other:key"));
    try std.testing.expectEqual(null, try get(a, root, "other.key"));
    try std.testing.expect(try unset(a, &root, "all"));
    try std.testing.expectEqual(0, root.count());
}

test "keys split on dots before colons and drop quotes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectKey(a, "plain", &.{"plain"});
    try expectKey(a, "mod:key", &.{ "mod", "key" });
    try expectKey(a, "mod.key:with:colons", &.{ "mod", "key:with:colons" });
    try expectKey(a, "\"mod\".\"k\"..x", &.{ "mod", "k", "x" });
    try std.testing.expectError(error.InvalidKey, splitKey(a, "..\"\""));

    var root: ObjectMap = .empty;
    try set(a, &root, "m:k", .{ .integer = 1 });
    // Setting below a value replaces it with an object.
    try set(a, &root, "m:k:deep", .{ .bool = true });
    try std.testing.expect((try get(a, root, "m.k.deep")).?.bool);
    try std.testing.expectEqual(null, try get(a, root, "m.k.deep.more"));
    try std.testing.expectEqual(null, try get(a, root, "x:y"));
    try std.testing.expect(!try unset(a, &root, "x:y"));
    try std.testing.expect(!try unset(a, &root, "m:k:deep:more"));
    try std.testing.expect(!try unset(a, &root, "m:k:nope"));
}

test "values print as JavaScript strings and the file round-trips" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { Value, []const u8 }{
        .{ .{ .string = "s" }, "s" },                  .{ .{ .bool = false }, "false" },
        .{ .null, "null" },                            .{ .{ .integer = -3 }, "-3" },
        .{ .{ .float = 1.5 }, "1.5" },                 .{ .{ .number_string = "1e400" }, "1e400" },
        .{ .{ .object = .empty }, "[object Object]" },
    }) |case| try std.testing.expectEqualStrings(case[1], try valueText(a, case[0]));

    var tmpl = "/tmp/rtz-modconf-XXXXXX".*;
    const dir = std.mem.span(mkdtemp(&tmpl) orelse return error.SkipZigTest);
    defer _ = sys.captureOutput(a, &.{ "/bin/rm", "-rf", dir }) catch {};
    const path = try a.print("{s}/module_conf.json", .{dir});
    try std.testing.expectEqual(0, (try load(a, path)).count());
    var root: ObjectMap = .empty;
    try install(a, &root);
    try set(a, &root, "app:greeting", .{ .string = "hi" });
    try save(a, path, root);
    try std.testing.expect(std.mem.startsWith(u8, try sys.readFileAlloc(a, path, 1 << 16), "{\n    \"pm2-logrotate\": {\n        \"max_size\": \"10M\",\n"));
    const back = try load(a, path);
    // display lists every module's settings but not the installed-modules record.
    var aw: std.Io.Writer.Allocating = .init(a);
    try display(a, &aw.writer, back, null);
    try std.testing.expect(std.mem.find(u8, aw.written(), "Module: app\n$ rtz set app:greeting hi\n") != null);
    try std.testing.expect(std.mem.find(u8, aw.written(), "$ rtz set pm2-logrotate:rotateModule true\n") != null);
    try std.testing.expect(std.mem.find(u8, aw.written(), "module-db") == null);
    for ([_][]const u8{ "[1]", "{oops" }) |text| {
        try sys.writeFileAtomic(a, path, text);
        try std.testing.expectError(error.InvalidModuleConf, load(a, path));
    }
}

fn expectKey(a: Allocator, key: []const u8, want: []const []const u8) !void {
    const got = try splitKey(a, key);
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
}

extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
