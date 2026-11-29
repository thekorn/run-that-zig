//! pm2's watch mode: watches an app's paths recursively and reports changes
//! that `ignore_watch` does not exclude. Linux uses inotify; macOS uses
//! kqueue, which needs an open descriptor per watched file and directory and
//! reports only that a directory changed, so directory listings are kept and
//! compared to find out which entry did.
const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const linux = std.os.linux;
const sys = @import("sys.zig");

const darwin = builtin.os.tag.isDarwin();

const Allocator = std.mem.Allocator;

const mask: u32 = linux.IN.CREATE | linux.IN.DELETE | linux.IN.CLOSE_WRITE |
    linux.IN.MOVED_FROM | linux.IN.MOVED_TO | linux.IN.DELETE_SELF | linux.IN.MOVE_SELF;

pub const Watcher = struct {
    arena: std.heap.ArenaAllocator,
    /// The inotify or kqueue descriptor that poll() waits on.
    fd: c.fd_t,
    /// Watch descriptor (inotify) or open descriptor (kqueue) to the absolute
    /// path it watches.
    paths: std.AutoHashMapUnmanaged(i32, [:0]const u8) = .empty,
    /// kqueue only: the entry names of each watched directory, keyed like
    /// paths, with the scan that last saw them.
    entries: std.AutoHashMapUnmanaged(i32, std.array_hash_map.String(u32)) = .empty,
    /// kqueue only: absolute path to its descriptor in paths.
    watched: std.StringHashMapUnmanaged(i32) = .empty,
    scan: u32 = 0,
    /// Relative paths are matched against ignore patterns from here.
    base: []const u8,
    /// null means pm2's default: dotfiles and node_modules.
    ignore: ?[]const []const u8,
    /// Absolute files whose changes never count, such as the app's logs.
    quiet: []const []const u8,
    /// Extensions, without the dot, that count as changes; empty means all.
    exts: []const []const u8 = &.{},
    last_change: std.ArrayList(u8) = .empty,

    pub fn create(gpa: Allocator, base: []const u8, roots: []const []const u8, ignore: ?[]const []const u8, quiet: []const []const u8, exts: []const []const u8) !*Watcher {
        const fd = if (darwin) c.kqueue() else c.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK);
        if (fd < 0) return error.SysCall;
        if (darwin) sys.setCloexec(fd);
        const w = try gpa.create(Watcher);
        w.* = .{ .arena = .init(gpa), .fd = fd, .base = base, .ignore = ignore, .quiet = quiet, .exts = exts };
        errdefer w.destroy(gpa);
        for (if (roots.len > 0) roots else &.{base}) |root| try w.addTree(root);
        if (w.paths.count() == 0) return error.NothingToWatch;
        return w;
    }

    pub fn destroy(w: *Watcher, gpa: Allocator) void {
        if (darwin) {
            var it = w.paths.keyIterator();
            while (it.next()) |fd| sys.close(fd.*);
        }
        sys.close(w.fd);
        w.arena.deinit();
        gpa.destroy(w);
    }

    fn relative(w: *Watcher, abs: []const u8) []const u8 {
        if (std.mem.eql(u8, abs, w.base)) return ".";
        if (std.mem.startsWith(u8, abs, w.base) and abs.len > w.base.len and abs[w.base.len] == '/')
            return abs[w.base.len + 1 ..];
        return abs;
    }

    fn ignored(w: *Watcher, abs: []const u8) bool {
        for (w.quiet) |q| if (std.mem.eql(u8, q, abs)) return true;
        return isIgnored(w.relative(abs), w.ignore);
    }

    /// Whether a change to `abs` counts under --ext: a file with one of the
    /// extensions, or anything when no extensions are set.
    fn counts(w: *Watcher, abs: []const u8) bool {
        if (w.exts.len == 0) return true;
        const ext = std.Io.Dir.path.extension(abs);
        if (ext.len < 2) return false;
        for (w.exts) |e| if (std.mem.eql(u8, e, ext[1..])) return true;
        return false;
    }

    /// Watches `path` and, if it is a directory, everything below it that is
    /// not ignored. Symlinked directories are not followed.
    fn addTree(w: *Watcher, path: []const u8) !void {
        if (darwin) return w.addTreeKqueue(path);
        const a = w.arena.allocator();
        if (w.ignored(path)) return;
        const z = try sys.dupeZ(a, path);
        const wd = c.inotify_add_watch(w.fd, z.ptr, mask | linux.IN.DONT_FOLLOW);
        if (wd < 0) return;
        try w.paths.put(a, wd, z);
        const dir = c.opendir(z.ptr) orelse return;
        defer _ = c.closedir(dir);
        while (c.readdir(dir)) |ent| {
            const name = std.mem.sliceTo(&ent.name, 0);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (ent.type != linux.DT.DIR and ent.type != linux.DT.UNKNOWN) continue;
            const child = try a.print("{s}/{s}", .{ path, name });
            if (ent.type == linux.DT.UNKNOWN) {
                const cz = try sys.dupeZ(a, child);
                const probe = c.opendir(cz.ptr) orelse continue;
                _ = c.closedir(probe);
            }
            try w.addTree(child);
        }
    }

    /// Reads all pending events. Returns the path of a change that is not
    /// ignored, relative to the app's cwd, or null.
    pub fn drain(w: *Watcher) ?[]const u8 {
        if (darwin) return w.drainKqueue();
        var changed: ?[]const u8 = null;
        var buf: [16384]u8 align(@alignOf(linux.inotify_event)) = undefined;
        while (true) {
            const n = c.read(w.fd, &buf, buf.len);
            if (n <= 0) break;
            var off: usize = 0;
            while (off < @as(usize, @intCast(n))) {
                const ev: *const linux.inotify_event = @ptrCast(@alignCast(&buf[off]));
                const name = std.mem.sliceTo(buf[off + @sizeOf(linux.inotify_event) ..][0..ev.len], 0);
                off += @sizeOf(linux.inotify_event) + ev.len;
                if (ev.mask & linux.IN.Q_OVERFLOW != 0) {
                    changed = changed orelse ".";
                    continue;
                }
                const dir = w.paths.get(ev.wd) orelse continue;
                if (ev.mask & linux.IN.IGNORED != 0) {
                    _ = w.paths.remove(ev.wd);
                    continue;
                }
                const abs = if (name.len == 0) dir else w.arena.allocator().print("{s}/{s}", .{ dir, name }) catch continue;
                if (w.ignored(abs)) continue;
                if (ev.mask & linux.IN.ISDIR != 0 and ev.mask & (linux.IN.CREATE | linux.IN.MOVED_TO) != 0) {
                    w.addTree(abs) catch {};
                }
                if (changed == null and w.counts(abs)) {
                    w.last_change.clearRetainingCapacity();
                    w.last_change.appendSlice(w.arena.allocator(), w.relative(abs)) catch {};
                    changed = w.last_change.items;
                }
            }
        }
        return changed;
    }

    // ------------------------------------------------------------- kqueue

    const vnode_events = c.NOTE.DELETE | c.NOTE.WRITE | c.NOTE.EXTEND | c.NOTE.ATTRIB | c.NOTE.RENAME | c.NOTE.REVOKE;

    /// Watches `path` and, if it is a directory, the files and directories
    /// below it that are not ignored. Symlinks are not followed.
    fn addTreeKqueue(w: *Watcher, path: []const u8) Allocator.Error!void {
        const a = w.arena.allocator();
        if (w.ignored(path) or w.watched.contains(path)) return;
        const z = try sys.dupeZ(a, path);
        const fd = c.open(z.ptr, .{ .EVTONLY = true, .CLOEXEC = true });
        if (fd < 0) return;
        const change: c.Kevent = .{
            .ident = @intCast(fd),
            .filter = c.EVFILT.VNODE,
            .flags = c.EV.ADD | c.EV.CLEAR,
            .fflags = vnode_events,
            .data = 0,
            .udata = 0,
        };
        if (c.kevent(w.fd, (&change)[0..1], 1, &.{}, 0, null) != 0) {
            sys.close(fd);
            return;
        }
        try w.paths.put(a, fd, z);
        try w.watched.put(a, z, fd);
        const dir = c.opendir(z.ptr) orelse return;
        _ = c.closedir(dir);
        try w.entries.put(a, fd, .empty);
        _ = try w.rescan(fd);
    }

    fn forget(w: *Watcher, fd: i32) void {
        const path = w.paths.get(fd) orelse return;
        _ = w.watched.remove(path);
        _ = w.paths.remove(fd);
        _ = w.entries.remove(fd);
        sys.close(fd);
    }

    /// Lists a watched directory again, watches entries that are new, and
    /// returns the first new or removed entry that is not ignored.
    fn rescan(w: *Watcher, fd: i32) Allocator.Error!?[]const u8 {
        const a = w.arena.allocator();
        const path = w.paths.get(fd).?;
        const names = w.entries.getPtr(fd).?;
        w.scan += 1;
        var changed: ?[]const u8 = null;
        // Watched after the scan: watching a directory adds to entries, which
        // would move `names`.
        var todo: std.ArrayList([]const u8) = .empty;
        const dir = c.opendir(path.ptr) orelse return null;
        defer _ = c.closedir(dir);
        while (c.readdir(dir)) |ent| {
            const name = std.mem.sliceTo(&ent.name, 0);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            const child = try a.print("{s}/{s}", .{ path, name });
            if (names.getPtr(name)) |seen| {
                seen.* = w.scan;
                // A file replaced by rename keeps its name but needs a new watch.
                if (ent.type == c.DT.REG and !w.watched.contains(child)) try todo.append(a, child);
                continue;
            }
            try names.put(a, try a.dupe(u8, name), w.scan);
            if (w.ignored(child)) continue;
            if (changed == null and w.counts(child)) changed = child;
            if (ent.type == c.DT.DIR or ent.type == c.DT.REG or ent.type == c.DT.UNKNOWN) try todo.append(a, child);
        }
        var i = names.count();
        while (i > 0) {
            i -= 1;
            if (names.values()[i] == w.scan) continue;
            const child = try a.print("{s}/{s}", .{ path, names.keys()[i] });
            names.swapRemoveAt(i);
            if (changed == null and !w.ignored(child) and w.counts(child)) changed = child;
        }
        for (todo.items) |child| try w.addTreeKqueue(child);
        return changed;
    }

    fn drainKqueue(w: *Watcher) ?[]const u8 {
        var changed: ?[]const u8 = null;
        var events: [64]c.Kevent = undefined;
        const now: c.timespec = .{ .sec = 0, .nsec = 0 };
        while (true) {
            const n = c.kevent(w.fd, &.{}, 0, &events, events.len, &now);
            if (n <= 0) break;
            for (events[0..@intCast(n)]) |ev| {
                const fd: i32 = @intCast(ev.ident);
                const path = w.paths.get(fd) orelse continue;
                var hit: ?[]const u8 = null;
                if (w.entries.contains(fd)) {
                    if (ev.fflags & c.NOTE.WRITE != 0) hit = w.rescan(fd) catch null;
                } else {
                    hit = path;
                }
                if (ev.fflags & (c.NOTE.DELETE | c.NOTE.RENAME | c.NOTE.REVOKE) != 0) {
                    hit = hit orelse path;
                    w.forget(fd);
                    // Editors save by renaming a new file over the old one.
                    if (sys.exists(path)) w.addTreeKqueue(path) catch {};
                }
                if (changed == null) if (hit) |h| if (w.counts(h)) {
                    w.last_change.clearRetainingCapacity();
                    w.last_change.appendSlice(w.arena.allocator(), w.relative(h)) catch {};
                    changed = w.last_change.items;
                };
            }
            if (n < events.len) break;
        }
        return changed;
    }
};

/// pm2's default ignore (`/[\/\\]\.|node_modules/`) or the app's
/// ignore_watch patterns. A pattern without a slash matches any path
/// segment; one with a slash is a glob over the relative path or a prefix of
/// it. `*` and `?` stay within a segment, `**` crosses segments.
pub fn isIgnored(rel: []const u8, patterns: ?[]const []const u8) bool {
    if (std.mem.eql(u8, rel, ".")) return false;
    const list = patterns orelse {
        var it = std.mem.splitScalar(u8, rel, '/');
        while (it.next()) |seg| {
            if (seg.len > 1 and seg[0] == '.') return true;
            if (std.mem.eql(u8, seg, "node_modules")) return true;
        }
        return false;
    };
    for (list) |raw| {
        var pat = raw;
        if (std.mem.startsWith(u8, pat, "./")) pat = pat[2..];
        while (pat.len > 1 and pat[pat.len - 1] == '/') pat = pat[0 .. pat.len - 1];
        if (pat.len == 0) continue;
        if (std.mem.findScalar(u8, pat, '/') == null) {
            var it = std.mem.splitScalar(u8, rel, '/');
            while (it.next()) |seg| if (glob(pat, seg)) return true;
        } else {
            var end: usize = 0;
            while (end <= rel.len) : (end += 1) {
                if (end == rel.len or rel[end] == '/') {
                    if (glob(pat, rel[0..end])) return true;
                }
            }
        }
    }
    return false;
}

fn glob(pat: []const u8, s: []const u8) bool {
    if (pat.len == 0) return s.len == 0;
    if (std.mem.startsWith(u8, pat, "**")) {
        var rest = pat[2..];
        if (rest.len > 0 and rest[0] == '/') rest = rest[1..];
        var i: usize = 0;
        while (i <= s.len) : (i += 1) {
            if (glob(rest, s[i..])) return true;
        }
        return false;
    }
    switch (pat[0]) {
        '*' => {
            var i: usize = 0;
            while (i <= s.len) : (i += 1) {
                if (glob(pat[1..], s[i..])) return true;
                if (i < s.len and s[i] == '/') break;
            }
            return false;
        },
        '?' => return s.len > 0 and s[0] != '/' and glob(pat[1..], s[1..]),
        else => return s.len > 0 and s[0] == pat[0] and glob(pat[1..], s[1..]),
    }
}

test "default ignore skips dotfiles and node_modules" {
    try std.testing.expect(isIgnored(".git/index", null));
    try std.testing.expect(isIgnored("src/.cache", null));
    try std.testing.expect(isIgnored("node_modules/x/y.js", null));
    try std.testing.expect(!isIgnored("src/app.js", null));
    try std.testing.expect(!isIgnored(".", null));
}

test "ignore_watch patterns" {
    const pats: []const []const u8 = &.{ "logs", "build/*.o", "**/*.tmp", "./data/" };
    try std.testing.expect(isIgnored("logs", pats));
    try std.testing.expect(isIgnored("srv/logs/today.log", pats));
    try std.testing.expect(isIgnored("build/main.o", pats));
    try std.testing.expect(!isIgnored("build/sub/main.o", pats));
    try std.testing.expect(isIgnored("a/b/c.tmp", pats));
    try std.testing.expect(isIgnored("data/x.json", pats));
    try std.testing.expect(!isIgnored("src/logs.js", pats));
    // Custom patterns replace the default, as in pm2.
    try std.testing.expect(!isIgnored(".env", pats));
    try std.testing.expect(isIgnored("app.log", &.{"*.log"}));
}

test "watcher reports changes recursively and skips ignored paths" {
    const gpa = std.testing.allocator;
    var tmpl = "/tmp/rtz-watch-XXXXXX".*;
    const dir = std.mem.span(mkdtemp(&tmpl) orelse return error.SkipZigTest);
    var cleanup: std.heap.ArenaAllocator = .init(gpa);
    defer cleanup.deinit();
    defer _ = sys.captureOutput(cleanup.allocator(), &.{ "/bin/rm", "-rf", dir }) catch {};
    const sub = try gpa.print("{s}/src", .{dir});
    defer gpa.free(sub);
    try sys.mkdirP(gpa, sub);
    const log = try gpa.print("{s}/out.log", .{dir});
    defer gpa.free(log);

    const w = try Watcher.create(gpa, dir, &.{}, null, &.{log}, &.{});
    defer w.destroy(gpa);
    try std.testing.expect(w.drain() == null);

    try touch(gpa, "{s}/out.log", dir);
    try touch(gpa, "{s}/.hidden", dir);
    try std.testing.expect(w.drain() == null);

    try touch(gpa, "{s}/src/app.js", dir);
    try std.testing.expectEqualStrings("src/app.js", w.drain().?);

    // A directory created after start is watched too.
    const fresh = try gpa.print("{s}/src/new", .{dir});
    defer gpa.free(fresh);
    try sys.mkdirP(gpa, fresh);
    try std.testing.expectEqualStrings("src/new", w.drain().?);
    try touch(gpa, "{s}/src/new/deep.js", dir);
    try std.testing.expectEqualStrings("src/new/deep.js", w.drain().?);

    // --ext json: other files and new directories do not count.
    const only = try Watcher.create(gpa, dir, &.{}, null, &.{}, &.{"json"});
    defer only.destroy(gpa);
    try touch(gpa, "{s}/src/app.js", dir);
    try sys.mkdirP(gpa, try cleanup.allocator().print("{s}/src/other", .{dir}));
    try std.testing.expect(only.drain() == null);
    try touch(gpa, "{s}/src/new/conf.json", dir);
    try std.testing.expectEqualStrings("src/new/conf.json", only.drain().?);
}

test "watch roots outside cwd and a directory deleted then recreated" {
    const gpa = std.testing.allocator;
    var tmpl = "/tmp/rtz-watch-XXXXXX".*;
    const dir = std.mem.span(mkdtemp(&tmpl) orelse return error.SkipZigTest);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    defer _ = sys.captureOutput(a, &.{ "/bin/rm", "-rf", dir }) catch {};
    const conf = try a.print("{s}/etc", .{dir});
    const app_dir = try a.print("{s}/app", .{dir});
    try sys.mkdirP(gpa, try a.print("{s}/lib", .{app_dir}));
    try sys.mkdirP(gpa, conf);

    // Nothing to watch when no root exists.
    try std.testing.expectError(error.NothingToWatch, Watcher.create(gpa, app_dir, &.{try a.print("{s}/missing", .{dir})}, null, &.{}, &.{}));

    // Explicit roots: a path below cwd is reported relative, one outside absolute.
    const w = try Watcher.create(gpa, app_dir, &.{ try a.print("{s}/lib", .{app_dir}), conf }, null, &.{}, &.{});
    defer w.destroy(gpa);
    try touch(gpa, "{s}/etc/app.conf", dir);
    try std.testing.expectEqualStrings(try a.print("{s}/app.conf", .{conf}), w.drain().?);
    try touch(gpa, "{s}/app/top.js", dir);
    try std.testing.expect(w.drain() == null);

    // A watched directory removed and created again is watched again.
    const sub = try a.print("{s}/lib/sub", .{app_dir});
    try sys.mkdirP(gpa, sub);
    try std.testing.expectEqualStrings("lib/sub", w.drain().?);
    _ = try sys.captureOutput(a, &.{ "/bin/rm", "-rf", sub });
    try std.testing.expectEqualStrings("lib/sub", w.drain().?);
    try sys.mkdirP(gpa, sub);
    try std.testing.expectEqualStrings("lib/sub", w.drain().?);
    try touch(gpa, "{s}/app/lib/sub/x.js", dir);
    try std.testing.expectEqualStrings("lib/sub/x.js", w.drain().?);
}

extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;

fn touch(gpa: Allocator, comptime fmt: []const u8, dir: []const u8) !void {
    const p = try gpa.printSentinel(fmt, .{dir}, 0);
    defer gpa.free(p);
    const fd = sys.openAppend(p);
    sys.writeAll(fd, "x");
    sys.close(fd);
}
