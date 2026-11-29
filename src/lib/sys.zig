//! Thin wrappers over libc used by both the daemon and the client. The daemon
//! is a single-threaded poll() loop, so everything here is plain blocking or
//! non-blocking POSIX calls without std.Io.
const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

pub const fd_t = c.fd_t;
pub const pid_t = c.pid_t;

pub const Error = error{ SysCall, OutOfMemory };

pub fn errno() c.E {
    return @fromBackingInt(@intCast(c._errno().*));
}

pub fn realtimeMs() i64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(.REALTIME, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

pub fn monotonicMs() i64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

pub fn sleepMs(ms: u64) void {
    var ts: c.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) };
    while (c.nanosleep(&ts, &ts) != 0 and errno() == .INTR) {}
}

pub fn close(fd: fd_t) void {
    if (fd >= 0) _ = c.close(fd);
}

/// Whether the CLI prints colors; set once at startup from NO_COLOR,
/// FORCE_COLOR and whether stdout is a terminal, as ansis (pm2's chalk) does.
pub var color = false;

/// pm2's message prefixes (PREFIX_MSG, PREFIX_MSG_ERR, PREFIX_MSG_WARNING).
pub fn tag(kind: enum { msg, err, warn }) []const u8 {
    return switch (kind) {
        .msg => if (color) "\x1b[32m[RTZ] \x1b[39m" else "[RTZ] ",
        .err => if (color) "\x1b[31m[RTZ][ERROR] \x1b[39m" else "[RTZ][ERROR] ",
        .warn => if (color) "\x1b[33m[RTZ][WARN] \x1b[39m" else "[RTZ][WARN] ",
    };
}

/// Writes all bytes to a blocking descriptor, retrying on EINTR.
pub fn writeAll(fd: fd_t, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        if (n < 0) {
            if (errno() == .INTR) continue;
            return;
        }
        rest = rest[@intCast(n)..];
    }
}

pub fn exists(path: [:0]const u8) bool {
    return c.access(path.ptr, 0) == 0;
}

pub fn isExecutable(path: [:0]const u8) bool {
    if (c.access(path.ptr, 1) != 0) return false;
    // Directories are "executable" too; std.c has no stat() on Linux.
    const fd = c.open(path.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
    if (fd >= 0) {
        close(fd);
        return false;
    }
    return true;
}

pub fn mkdirP(gpa: std.mem.Allocator, path: []const u8) !void {
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i == path.len or path[i] == '/') {
            const sub = try dupeZ(gpa, path[0..i]);
            defer gpa.free(sub);
            if (c.mkdir(sub.ptr, 0o755) != 0 and errno() != .EXIST) return error.SysCall;
        }
    }
}

pub fn openAppend(path: [:0]const u8) fd_t {
    return c.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, @as(c_uint, 0o644));
}

pub fn readFileAlloc(gpa: std.mem.Allocator, path: []const u8, max: usize) ![]u8 {
    const z = try dupeZ(gpa, path);
    defer gpa.free(z);
    const fd = c.open(z.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return error.FileNotFound;
    defer close(fd);
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    var buf: [16384]u8 = undefined;
    while (true) {
        const n = c.read(fd, &buf, buf.len);
        if (n < 0) {
            if (errno() == .INTR) continue;
            return error.SysCall;
        }
        if (n == 0) break;
        try list.appendSlice(gpa, buf[0..@intCast(n)]);
        if (list.items.len > max) return error.FileTooBig;
    }
    return list.toOwnedSlice(gpa);
}

/// Writes a file through a temporary sibling and rename(), so readers never
/// see a half-written dump.
pub fn writeFileAtomic(gpa: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    const tmp = try gpa.printSentinel("{s}.tmp", .{path}, 0);
    defer gpa.free(tmp);
    const dst = try dupeZ(gpa, path);
    defer gpa.free(dst);
    const fd = c.open(tmp.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(c_uint, 0o644));
    if (fd < 0) return error.SysCall;
    writeAll(fd, data);
    close(fd);
    if (c.rename(tmp.ptr, dst.ptr) != 0) return error.SysCall;
}

pub fn setNonBlocking(fd: fd_t) void {
    const fl = c.fcntl(fd, c.F.GETFL);
    _ = c.fcntl(fd, c.F.SETFL, fl | @as(c_int, @bitCast(c.O{ .NONBLOCK = true })));
}

pub fn setCloexec(fd: fd_t) void {
    _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
}

/// pipe() with both ends close-on-exec. macOS has no pipe2(); setting the
/// flag afterwards is safe because rtz never forks from another thread.
pub fn pipe(fds: *[2]fd_t, nonblock: bool) !void {
    if (c.pipe(fds) != 0) return error.SysCall;
    for (fds) |fd| {
        setCloexec(fd);
        if (nonblock) setNonBlocking(fd);
    }
}

/// A close-on-exec pair of connected unix stream sockets.
pub fn socketPair(fds: *[2]fd_t) !void {
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, fds) != 0) return error.SysCall;
    for (fds) |fd| setCloexec(fd);
}

/// A close-on-exec unix stream socket; macOS has no SOCK_CLOEXEC.
fn unixSocket() !fd_t {
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return error.SysCall;
    setCloexec(fd);
    return fd;
}

/// accept() returning a close-on-exec, non-blocking descriptor, or null.
pub fn acceptNonBlocking(listen_fd: fd_t) ?fd_t {
    const fd = c.accept(listen_fd, null, null);
    if (fd < 0) return null;
    setCloexec(fd);
    setNonBlocking(fd);
    return fd;
}

/// Raises the soft open-file limit as far as allowed and returns the limit
/// it had before. macOS refuses a soft limit above kern.maxfilesperproc,
/// which is often below an unlimited hard limit.
pub fn raiseFileLimit() ?c.rlimit {
    var old: c.rlimit = undefined;
    if (c.getrlimit(.NOFILE, &old) != 0) return null;
    var new = old;
    new.cur = old.max;
    if (builtin.os.tag.isDarwin()) {
        var per_proc: c_int = 0;
        var len: usize = @sizeOf(c_int);
        const known = c.sysctlbyname("kern.maxfilesperproc", &per_proc, &len, null, 0) == 0 and per_proc > 0;
        new.cur = @min(old.max, if (known) @as(c.rlim_t, @intCast(per_proc)) else c.OPEN_MAX);
    }
    if (new.cur <= old.cur or c.setrlimit(.NOFILE, &new) != 0) return null;
    return old;
}

/// The absolute path of the running executable.
pub fn selfExe(buf: *[4096]u8) ![:0]const u8 {
    if (builtin.os.tag.isDarwin()) {
        var size: u32 = buf.len;
        if (c._NSGetExecutablePath(buf, &size) != 0) return error.SysCall;
        return std.mem.span(@as([*:0]u8, @ptrCast(buf)));
    }
    const n = c.readlink("/proc/self/exe", buf, buf.len - 1);
    if (n <= 0) return error.SysCall;
    buf[@intCast(n)] = 0;
    return buf[0..@intCast(n) :0];
}

pub fn unixAddr(path: []const u8) !c.sockaddr.un {
    var addr: c.sockaddr.un = .{ .path = undefined };
    if (path.len >= addr.path.len) return error.NameTooLong;
    @memset(&addr.path, 0);
    @memcpy(addr.path[0..path.len], path);
    return addr;
}

/// Connects to a unix stream socket; returns null when nothing listens there.
pub fn connectUnix(path: []const u8) !?fd_t {
    const addr = try unixAddr(path);
    const fd = try unixSocket();
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) != 0) {
        close(fd);
        return null;
    }
    return fd;
}

pub fn listenUnix(path: []const u8) !fd_t {
    const addr = try unixAddr(path);
    const fd = try unixSocket();
    errdefer close(fd);
    setNonBlocking(fd);
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) != 0) return error.SysCall;
    if (c.listen(fd, 64) != 0) return error.SysCall;
    return fd;
}

/// Sends `bytes` with `fd` attached (SCM_RIGHTS) on a unix stream socket.
/// Linux only: container apps in cluster mode receive their shared listening
/// socket this way.
pub fn sendFd(sock: fd_t, fd: fd_t, bytes: []const u8) !void {
    if (builtin.os.tag != .linux) return error.Unsupported;
    const linux = std.os.linux;
    const Control = extern struct { hdr: linux.cmsghdr, fd: fd_t, pad: u32 = 0 };
    const control: Control = .{ .hdr = .{ .len = @sizeOf(linux.cmsghdr) + @sizeOf(fd_t), .level = c.SOL.SOCKET, .type = linux.SCM.RIGHTS }, .fd = fd };
    const iov = [1]std.posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
    const msg: linux.msghdr_const = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &control, .controllen = @sizeOf(Control), .flags = 0 };
    while (true) {
        if (c.sendmsg(sock, @ptrCast(&msg), 0) == bytes.len) return;
        if (errno() != .INTR) return error.SysCall;
    }
}

/// A listening TCP socket on every address, as Node's listen(port): IPv6
/// with IPv4 mapped in, or IPv4 only where IPv6 is unavailable.
pub fn listenTcp(port: u16) !fd_t {
    const v6only: u32 = if (builtin.os.tag.isDarwin()) 27 else 26;
    const one: c_int = 1;
    const zero: c_int = 0;
    var fd = c.socket(c.AF.INET6, c.SOCK.STREAM, 0);
    if (fd >= 0) {
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &one, @sizeOf(c_int));
        _ = c.setsockopt(fd, c.IPPROTO.IPV6, v6only, &zero, @sizeOf(c_int));
        var addr: c.sockaddr.in6 = .{ .port = std.mem.nativeToBig(u16, port), .flowinfo = 0, .addr = @splat(0), .scope_id = 0 };
        if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in6)) != 0) {
            const e = errno();
            close(fd);
            if (e != .AFNOSUPPORT and e != .ADDRNOTAVAIL) return error.AddressInUse;
            fd = -1;
        }
    }
    if (fd < 0) {
        fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        if (fd < 0) return error.SysCall;
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &one, @sizeOf(c_int));
        var addr: c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = 0 };
        if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) != 0) {
            close(fd);
            return error.AddressInUse;
        }
    }
    setCloexec(fd);
    if (c.listen(fd, 511) != 0) {
        close(fd);
        return error.SysCall;
    }
    return fd;
}

/// Finds an executable by name the way a shell does, using the given PATH.
/// Names containing a slash are returned as-is when executable.
pub fn which(gpa: std.mem.Allocator, name: []const u8, path_env: ?[]const u8) !?[]u8 {
    if (name.len == 0) return null;
    if (std.mem.findScalar(u8, name, '/') != null) {
        const z = try dupeZ(gpa, name);
        defer gpa.free(z);
        return if (isExecutable(z)) try gpa.dupe(u8, name) else null;
    }
    var it = std.mem.splitScalar(u8, path_env orelse "/usr/local/bin:/usr/bin:/bin", ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const full = try gpa.printSentinel("{s}/{s}", .{ dir, name }, 0);
        if (isExecutable(full)) {
            const out = try gpa.dupe(u8, full);
            gpa.free(full);
            return out;
        }
        gpa.free(full);
    }
    return null;
}

pub extern "c" var environ: [*:null]?[*:0]u8;

pub fn toArgv(a: std.mem.Allocator, args: []const []const u8) ![*:null]const ?[*:0]const u8 {
    const argv = try a.allocSentinel(?[*:0]const u8, args.len, null);
    for (args, argv) |s, *d| d.* = try dupeZ(a, s);
    return argv.ptr;
}

/// Runs argv[0] (an absolute path) and returns its stdout; fails on a
/// non-zero exit.
pub fn captureOutput(a: std.mem.Allocator, args: []const []const u8) ![]u8 {
    const argv = try toArgv(a, args);
    var p: [2]fd_t = undefined;
    try pipe(&p, false);
    const pid = c.fork();
    if (pid < 0) return error.SysCall;
    if (pid == 0) {
        _ = c.dup2(p[1], 1);
        _ = c.execve(argv[0].?, argv, @ptrCast(environ));
        c._exit(127);
    }
    close(p[1]);
    var list: std.ArrayList(u8) = .empty;
    var buf: [16384]u8 = undefined;
    while (true) {
        const n = c.read(p[0], &buf, buf.len);
        if (n < 0 and errno() == .INTR) continue;
        if (n <= 0) break;
        try list.appendSlice(a, buf[0..@intCast(n)]);
    }
    close(p[0]);
    var st: c_int = 0;
    while (c.waitpid(pid, &st, 0) < 0 and errno() == .INTR) {}
    const s: u32 = @bitCast(st);
    if (!c.W.IFEXITED(s) or c.W.EXITSTATUS(s) != 0) return error.CommandFailed;
    return list.items;
}

/// Runs `/bin/sh -c cmd` with this process's stdio; returns its exit code.
pub fn runShell(a: std.mem.Allocator, cmd: []const u8) !u8 {
    return runArgv(a, &.{ "/bin/sh", "-c", cmd });
}

/// Runs argv[0] (an absolute path) with this process's stdio; returns its
/// exit code, or 128 when a signal ended it.
pub fn runArgv(a: std.mem.Allocator, args: []const []const u8) !u8 {
    const argv = try toArgv(a, args);
    const pid = c.fork();
    if (pid < 0) return error.SysCall;
    if (pid == 0) {
        _ = c.execve(argv[0].?, argv, @ptrCast(environ));
        c._exit(127);
    }
    var st: c_int = 0;
    while (c.waitpid(pid, &st, 0) < 0 and errno() == .INTR) {}
    const s: u32 = @bitCast(st);
    return if (c.W.IFEXITED(s)) c.W.EXITSTATUS(s) else 128;
}

pub fn signalFromName(name: []const u8) ?c.SIG {
    const n = if (std.ascii.startsWithIgnoreCase(name, "SIG")) name[3..] else name;
    if (std.fmt.parseInt(u32, n, 10)) |num| {
        if (num == 0 or num > 64) return null;
        return @fromBackingInt(@intCast(num));
    } else |_| {}
    const info = @typeInfo(c.SIG).@"enum";
    inline for (info.field_names, info.field_values) |fname, fval| {
        if (std.ascii.eqlIgnoreCase(n, fname)) return @fromBackingInt(@intCast(fval));
    }
    return null;
}

pub fn signalName(sig: u32) []const u8 {
    const info = @typeInfo(c.SIG).@"enum";
    inline for (info.field_names, info.field_values) |fname, fval| {
        if (fval == sig) return "SIG" ++ fname;
    }
    return "SIG?";
}

test "signal names round trip" {
    try std.testing.expectEqual(c.SIG.INT, signalFromName("SIGINT").?);
    try std.testing.expectEqual(c.SIG.USR2, signalFromName("usr2").?);
    try std.testing.expectEqual(c.SIG.KILL, signalFromName("9").?);
    try std.testing.expect(signalFromName("SIGNOPE") == null);
    try std.testing.expectEqualStrings("SIGTERM", signalName(15));
}

/// Online CPUs (glibc's _SC_NPROCESSORS_ONLN), for pm2's `instances: max`.
pub fn cpuCount() u32 {
    // _SC_NPROCESSORS_ONLN is 84 in glibc and 58 on Darwin.
    const n = c.sysconf(if (builtin.os.tag.isDarwin()) 58 else 84);
    return if (n > 0) @intCast(n) else 1;
}

pub fn dupeZ(a: std.mem.Allocator, s: []const u8) ![:0]u8 {
    return a.dupeSentinel(u8, s, 0);
}

test "files: missing, too big, atomic writes and mkdirP over a file" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmpl = "/tmp/rtz-sys-XXXXXX".*;
    const dir = std.mem.span(mkdtemp(&tmpl) orelse return error.SkipZigTest);
    defer _ = captureOutput(a, &.{ "/bin/rm", "-rf", dir }) catch {};
    const f = try a.print("{s}/f", .{dir});
    try std.testing.expectError(error.FileNotFound, readFileAlloc(std.testing.allocator, f, 10));
    try writeFileAtomic(a, f, "0123456789");
    try std.testing.expect(!exists(try a.printSentinel("{s}.tmp", .{f}, 0)));
    try std.testing.expectError(error.FileTooBig, readFileAlloc(std.testing.allocator, f, 9));
    const got = try readFileAlloc(std.testing.allocator, f, 10);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("0123456789", got);
    // A rewrite replaces the content instead of appending to it.
    try writeFileAtomic(a, f, "x");
    try std.testing.expectEqualStrings("x", try readFileAlloc(a, f, 10));
    try std.testing.expectError(error.SysCall, writeFileAtomic(a, try a.print("{s}/no/dir/f", .{dir}), "x"));
    try std.testing.expectError(error.SysCall, mkdirP(a, try a.print("{s}/f/sub", .{dir})));
    // mkdirP is idempotent and accepts a trailing slash.
    try mkdirP(a, try a.print("{s}/d/e/", .{dir}));
    try mkdirP(a, try a.print("{s}/d/e", .{dir}));
    try std.testing.expect(exists(try a.printSentinel("{s}/d/e", .{dir}, 0)));
}

test "which finds executables on PATH, not directories or plain files" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmpl = "/tmp/rtz-sys-XXXXXX".*;
    const dir = std.mem.span(mkdtemp(&tmpl) orelse return error.SkipZigTest);
    defer _ = captureOutput(a, &.{ "/bin/rm", "-rf", dir }) catch {};
    // bin1/tool is a directory, bin2/tool a plain file, bin3/tool executable.
    for ([_][]const u8{ "bin1/tool", "bin2", "bin3" }) |d| try mkdirP(a, try a.print("{s}/{s}", .{ dir, d }));
    try writeFileAtomic(a, try a.print("{s}/bin2/tool", .{dir}), "");
    const exe = try a.printSentinel("{s}/bin3/tool", .{dir}, 0);
    if (c.symlink("/bin/sh", exe) != 0) return error.SkipZigTest;
    const path = try a.print("::{s}/bin1:{s}/bin2::{s}/bin3", .{ dir, dir, dir });
    try std.testing.expectEqualStrings(exe, (try which(a, "tool", path)).?);
    try std.testing.expect(try which(a, "tool", try a.print("{s}/bin1:{s}/bin2", .{ dir, dir })) == null);
    // A name with a slash is checked as given, never searched.
    try std.testing.expectEqualStrings(exe, (try which(a, exe, "/nonexistent")).?);
    try std.testing.expect(try which(a, try a.print("{s}/bin1/tool", .{dir}), null) == null);
    try std.testing.expect(try which(a, "", path) == null);
    // Without PATH the default /usr/local/bin:/usr/bin:/bin is searched.
    try std.testing.expectEqualStrings("/bin/sh", (try which(a, "sh", "/bin")).?);
    try std.testing.expect(try which(a, "sh", null) != null);
}

test "child processes: output, exit codes and signals" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("a b\n", try captureOutput(a, &.{ "/bin/sh", "-c", "echo a b; echo err >&2" }));
    try std.testing.expectError(error.CommandFailed, captureOutput(a, &.{ "/bin/sh", "-c", "echo partial; exit 3" }));
    // An exec failure exits 127 in the child.
    try std.testing.expectError(error.CommandFailed, captureOutput(a, &.{"/nonexistent/binary"}));
    try std.testing.expectEqual(@as(u8, 127), try runArgv(a, &.{"/nonexistent/binary"}));
    try std.testing.expectEqual(@as(u8, 7), try runShell(a, "exit 7"));
    try std.testing.expectEqual(@as(u8, 0), try runShell(a, ":"));
    try std.testing.expectEqual(@as(u8, 128), try runShell(a, "kill -9 $$"));
}

test "pipes are close-on-exec, and non-blocking when asked" {
    var p: [2]fd_t = undefined;
    try pipe(&p, true);
    defer for (p) |fd| close(fd);
    var b: [1]u8 = undefined;
    try std.testing.expectEqual(@as(isize, -1), c.read(p[0], &b, 1));
    try std.testing.expectEqual(c.E.AGAIN, errno());
    for (p) |fd| try std.testing.expectEqual(@as(c_int, c.FD_CLOEXEC), c.fcntl(fd, c.F.GETFD));
    writeAll(p[1], "z");
    try std.testing.expectEqual(@as(isize, 1), c.read(p[0], &b, 1));
    try std.testing.expectEqual('z', b[0]);
}

test "signal names reject out of range numbers; tags follow color" {
    try std.testing.expect(signalFromName("0") == null);
    try std.testing.expect(signalFromName("SIG65") == null);
    try std.testing.expectEqual(c.SIG.HUP, signalFromName("sighup").?);
    try std.testing.expectEqualStrings("SIG?", signalName(0));
    const was = color;
    defer color = was;
    color = false;
    try std.testing.expectEqualStrings("[RTZ][WARN] ", tag(.warn));
    color = true;
    try std.testing.expectEqualStrings("\x1b[31m[RTZ][ERROR] \x1b[39m", tag(.err));
}

extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
