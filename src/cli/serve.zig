//! `rtz serve`: pm2's Serve.js, a static file server that runs as a managed
//! app (`rtz __serve`), configured like pm2's by PM2_SERVE_PORT, _HOST,
//! _PATH, _SPA, _FTP, _HOMEPAGE and _BASIC_AUTH(_USERNAME, _PASSWORD).
//! Each connection gets its own thread and one response, then is closed.
const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const lib = @import("lib");
const sys = lib.sys;
const timefmt = lib.timefmt;

const Allocator = std.mem.Allocator;

const Options = struct {
    port: u16 = 8080,
    host: []const u8 = "0.0.0.0",
    root: []const u8 = "/",
    spa: bool = false,
    ftp: bool = false,
    homepage: []const u8 = "/index.html",
    user: ?[]const u8 = null,
    password: ?[]const u8 = null,
};

var opts: Options = .{};

/// Runs the server until it is killed. `args` are pm2's fallbacks for the
/// environment: [path] [port] [host].
pub fn run(a: Allocator, args: []const []const u8, env: *const std.process.Environ.Map) !void {
    const arg = struct {
        fn at(list: []const []const u8, i: usize) ?[]const u8 {
            return if (i < list.len) list[i] else null;
        }
    }.at;
    const port_s = env.get("PM2_SERVE_PORT") orelse arg(args, 1) orelse "8080";
    opts.port = std.fmt.parseInt(u16, port_s, 10) catch 8080;
    opts.host = env.get("PM2_SERVE_HOST") orelse arg(args, 2) orelse "0.0.0.0";
    var cwd_buf: [4096]u8 = undefined;
    const cwd = if (c.getcwd(&cwd_buf, cwd_buf.len)) |p| std.mem.span(@as([*:0]u8, @ptrCast(p))) else "/";
    opts.root = try std.Io.Dir.path.resolveAlloc(a, &.{ cwd, env.get("PM2_SERVE_PATH") orelse arg(args, 0) orelse "." });
    opts.spa = eqlOpt(env.get("PM2_SERVE_SPA"), "true");
    opts.ftp = eqlOpt(env.get("PM2_SERVE_FTP"), "true");
    opts.homepage = env.get("PM2_SERVE_HOMEPAGE") orelse "/index.html";
    if (eqlOpt(env.get("PM2_SERVE_BASIC_AUTH"), "true")) {
        opts.user = env.get("PM2_SERVE_BASIC_AUTH_USERNAME") orelse "";
        opts.password = env.get("PM2_SERVE_BASIC_AUTH_PASSWORD") orelse "";
    }

    const fd = listen(a, opts.host, opts.port) catch |e| {
        var buf: [512]u8 = undefined;
        sys.writeAll(2, std.mem.print(&buf, "Error: listen {s}: {s}:{d}\n", .{ @errorName(e), opts.host, opts.port }) catch "Error: listen\n");
        std.process.exit(1);
    };
    var buf: [4352]u8 = undefined;
    sys.writeAll(1, try std.mem.print(&buf, "Exposing {s} directory on {s}:{d}\n", .{ opts.root, opts.host, opts.port }));
    while (true) {
        const conn = c.accept(fd, null, null);
        if (conn < 0) {
            if (sys.errno() == .INTR) continue;
            sys.sleepMs(10);
            continue;
        }
        sys.setCloexec(conn);
        if (std.Thread.spawn(.{}, handle, .{conn})) |t| t.detach() else |_| handle(conn);
    }
}

fn eqlOpt(v: ?[]const u8, want: []const u8) bool {
    return if (v) |s| std.mem.eql(u8, s, want) else false;
}

extern "c" fn inet_pton(af: c_int, src: [*:0]const u8, dst: *anyopaque) c_int;

/// Listens on host:port as Node's listen(port, host): an IPv4 or IPv6
/// literal, "localhost", or every address.
fn listen(a: Allocator, host: []const u8, port: u16) !c.fd_t {
    const one: c_int = 1;
    const want = if (std.mem.eql(u8, host, "localhost")) "127.0.0.1" else host;
    const z = try sys.dupeZ(a, want);
    const v6 = std.mem.findScalar(u8, want, ':') != null;
    const fd = c.socket(if (v6) c.AF.INET6 else c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return error.SysCall;
    errdefer sys.close(fd);
    sys.setCloexec(fd);
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &one, @sizeOf(c_int));
    if (v6) {
        var addr: c.sockaddr.in6 = .{ .port = std.mem.nativeToBig(u16, port), .flowinfo = 0, .addr = @splat(0), .scope_id = 0 };
        if (inet_pton(c.AF.INET6, z.ptr, &addr.addr) != 1) return error.EINVAL;
        if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in6)) != 0) return bindError();
    } else {
        var addr: c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = 0 };
        if (inet_pton(c.AF.INET, z.ptr, &addr.addr) != 1) return error.EINVAL;
        if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) != 0) return bindError();
    }
    if (c.listen(fd, 511) != 0) return error.SysCall;
    return fd;
}

fn bindError() error{ EADDRINUSE, EACCES, EADDRNOTAVAIL, SysCall } {
    return switch (sys.errno()) {
        .ADDRINUSE => error.EADDRINUSE,
        .ACCES => error.EACCES,
        .ADDRNOTAVAIL => error.EADDRNOTAVAIL,
        else => error.SysCall,
    };
}

// ---------------------------------------------------------------- requests

const Request = struct {
    a: Allocator,
    fd: c.fd_t,
    head_only: bool,
    want_homepage: bool = false,
    sent: bool = false,
};

fn handle(fd: c.fd_t) void {
    defer sys.close(fd);
    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena.deinit();
    const tv: c.timeval = .{ .sec = 30, .usec = 0 };
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.RCVTIMEO, &tv, @sizeOf(c.timeval));
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.SNDTIMEO, &tv, @sizeOf(c.timeval));

    var buf: [16384]u8 = undefined;
    var len: usize = 0;
    const end = while (true) {
        if (std.mem.find(u8, buf[0..len], "\r\n\r\n")) |i| break i;
        if (len == buf.len) return respond(fd, 431, "text/html", "431 Request Header Fields Too Large", false);
        const n = c.read(fd, buf[len..].ptr, buf.len - len);
        if (n < 0 and sys.errno() == .INTR) continue;
        if (n <= 0) return;
        len += @intCast(n);
    };
    var lines = std.mem.splitSequence(u8, buf[0..end], "\r\n");
    var parts = std.mem.tokenizeScalar(u8, lines.first(), ' ');
    const method = parts.next() orelse return respond(fd, 400, "text/html", "400 Bad Request", false);
    const target = parts.next() orelse return respond(fd, 400, "text/html", "400 Bad Request", false);
    var auth: ?[]const u8 = null;
    while (lines.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "authorization"))
            auth = std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    var req: Request = .{ .a = arena.allocator(), .fd = fd, .head_only = std.mem.eql(u8, method, "HEAD") };
    if (opts.user) |user| if (!authorized(req.a, auth, user, opts.password.?)) {
        send(&req, 401, "text/html", "401 Unauthorized", &.{"WWW-Authenticate: Basic realm=\"Authentication service\""});
        return;
    };
    serveFile(&req, target) catch {
        // pm2's guard: an unexpected error answers 500.
        if (!req.sent) respond(fd, 500, "text/html", "500 Internal Server Error", req.head_only);
    };
}

/// pm2's parseBasicAuth: `Basic base64(user:password)`.
fn authorized(a: Allocator, header: ?[]const u8, user: []const u8, password: []const u8) bool {
    const h = header orelse return false;
    const i = std.mem.find(u8, h, "Basic ") orelse return false;
    const enc = std.mem.trim(u8, h[i + 6 ..], " ");
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(enc) catch return false;
    const plain = a.alloc(u8, n) catch return false;
    dec.decode(plain, enc) catch return false;
    const colon = std.mem.findScalar(u8, plain, ':') orelse return false;
    return std.mem.eql(u8, plain[0..colon], user) and std.mem.eql(u8, plain[colon + 1 ..], password);
}

/// Percent-decodes a URL path; null for malformed escapes or a NUL byte.
fn decodePath(a: Allocator, s: []const u8) ?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%') {
            if (i + 2 >= s.len) return null;
            const b = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch return null;
            out.append(a, b) catch return null;
            i += 2;
        } else out.append(a, s[i]) catch return null;
    }
    if (std.mem.findScalar(u8, out.items, 0) != null) return null;
    return out.items;
}

const Stat = struct { dir: bool, size: u64, mtime_s: i64 };

fn stat(a: Allocator, path: []const u8) ?Stat {
    const z = sys.dupeZ(a, path) catch return null;
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var st: linux.Statx = undefined;
        if (c.statx(linux.AT.FDCWD, z.ptr, 0, .{ .TYPE = true, .SIZE = true, .MTIME = true }, &st) != 0) return null;
        return .{ .dir = st.mode & linux.S.IFMT == linux.S.IFDIR, .size = st.size, .mtime_s = st.mtime.sec };
    } else {
        var st: c.Stat = undefined;
        if (c.fstatat(c.AT.FDCWD, z.ptr, &st, 0) != 0) return null;
        return .{ .dir = st.mode & c.S.IFMT == c.S.IFDIR, .size = @intCast(st.size), .mtime_s = st.mtime().sec };
    }
}

fn serveFile(req: *Request, target: []const u8) !void {
    const pathname = if (std.mem.findAny(u8, target, "?#")) |q| target[0..q] else target;
    var file = decodePath(req.a, pathname) orelse return send(req, 400, "text/html", "400 Bad Request", &.{});
    const path = std.Io.Dir.path;
    var file_path = try path.resolveAlloc(req.a, &.{ opts.root, try req.a.print(".{s}{s}", .{ if (file.len > 0 and file[0] == '/') "" else "/", file }) });
    // The URL must not leave the served directory.
    const inside = std.mem.eql(u8, file_path, opts.root) or (std.mem.startsWith(u8, file_path, opts.root) and
        (opts.root[opts.root.len - 1] == '/' or file_path[opts.root.len] == '/'));
    if (!inside) return send(req, 403, "text/html", "403 Forbidden", &.{});

    const st = stat(req.a, file_path);
    if (st != null and st.?.dir and opts.ftp) {
        // ftp mode: index.html when there is one, else a listing.
        const index = try path.join(req.a, &.{ file_path, "index.html" });
        if (stat(req.a, index)) |ist| if (!ist.dir) return serveStatic(req, index, try req.a.print("{s}/index.html", .{file}));
        return listing(req, file_path, file);
    }
    if (std.mem.eql(u8, file, "/") or file.len == 0) {
        file = opts.homepage;
        req.want_homepage = true;
        file_path = try path.resolveAlloc(req.a, &.{ opts.root, try req.a.print(".{s}", .{file}) });
    }
    return serveStatic(req, file_path, file);
}

fn contentType(file_path: []const u8) []const u8 {
    const dot = std.mem.findScalarLast(u8, file_path, '.') orelse return "text/plain";
    var lower: [16]u8 = undefined;
    const ext = file_path[dot + 1 ..];
    if (ext.len > lower.len) return "text/plain";
    const l = std.ascii.lowerString(&lower, ext);
    for (content_types) |t| if (std.mem.eql(u8, t[0], l)) return t[1];
    return "text/plain";
}

fn serveStatic(req: *Request, file_path: []const u8, file: []const u8) anyerror!void {
    const ctype = contentType(file_path);
    const z = try sys.dupeZ(req.a, file_path);
    const fd = c.open(z.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    var err: c.E = if (fd < 0) sys.errno() else .SUCCESS;
    var size: u64 = 0;
    if (fd >= 0) {
        // Reading a directory fails with EISDIR, as Node's readFile does.
        if (stat(req.a, file_path)) |st| {
            if (st.dir) err = .ISDIR else size = st.size;
        }
        if (err != .SUCCESS) sys.close(fd);
    }
    if (err == .NOENT or err == .NOTDIR) {
        if (opts.spa and !req.want_homepage) {
            req.want_homepage = true;
            return serveFile(req, try req.a.print("/{s}", .{std.Io.Dir.path.basename(file)}));
        } else if (opts.spa and !std.mem.eql(u8, file, opts.homepage)) {
            return serveFile(req, opts.homepage);
        }
        const custom = sys.readFileAlloc(req.a, try std.Io.Dir.path.join(req.a, &.{ opts.root, "404.html" }), 16 * 1024 * 1024) catch null;
        return send(req, 404, "text/html", custom orelse "404 Not Found", &.{});
    }
    if (err != .SUCCESS) {
        logError(file_path, ctype, @tagName(err));
        return send(req, 500, null, try req.a.print("Sorry, check with the site admin for error: E{s} ..\n", .{@tagName(err)}), &.{});
    }
    defer sys.close(fd);
    try writeHead(req, 200, ctype, size, &cors);
    if (req.head_only) return;
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = c.read(fd, &buf, buf.len);
        if (n < 0 and sys.errno() == .INTR) continue;
        if (n <= 0) return;
        if (!writeAll(req.fd, buf[0..@intCast(n)])) return;
    }
}

fn logError(file_path: []const u8, ctype: []const u8, code: []const u8) void {
    var tb: [64]u8 = undefined;
    var buf: [4608]u8 = undefined;
    sys.writeAll(2, std.mem.print(&buf, "[{s}] Error while serving {s} with content-type {s} : E{s}\n", .{ timefmt.isoUtc(&tb, sys.realtimeMs()), file_path, ctype, code }) catch return);
}

const Entry = struct { name: []const u8, dir: bool, size: u64, mtime_s: i64 };

/// pm2's ftp-mode directory listing: dotfiles hidden, directories first.
fn listing(req: *Request, dir_path: []const u8, url_path: []const u8) !void {
    const a = req.a;
    var items: std.ArrayList(Entry) = .empty;
    const dz = try sys.dupeZ(a, dir_path);
    const dir = c.opendir(dz.ptr) orelse return send(req, 500, null, "Error reading directory", &.{});
    while (c.readdir(dir)) |ent| {
        const name = std.mem.sliceTo(&ent.name, 0);
        if (name.len == 0 or name[0] == '.') continue;
        const st = stat(a, try std.Io.Dir.path.join(a, &.{ dir_path, name })) orelse continue;
        try items.append(a, .{ .name = try a.dupe(u8, name), .dir = st.dir, .size = st.size, .mtime_s = st.mtime_s });
    }
    _ = c.closedir(dir);
    std.sort.insertion(Entry, items.items, {}, struct {
        fn less(_: void, l: Entry, r: Entry) bool {
            if (l.dir != r.dir) return l.dir;
            return std.mem.order(u8, l.name, r.name) == .lt;
        }
    }.less);
    var url = if (url_path.len == 0) "/" else url_path;
    if (url[url.len - 1] != '/') url = try a.print("{s}/", .{url});

    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    try w.writeAll("<!DOCTYPE html>\n<html><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width\"><title>Index of ");
    try escHtml(w, url);
    try w.writeAll("</title><style>body{font-family:monospace;margin:20px;background:#1e1e1e;color:#ccc}" ++
        "h1{font-size:1.2em;border-bottom:1px solid #444;padding-bottom:8px}table{border-collapse:collapse;width:100%}" ++
        "th,td{text-align:left;padding:4px 12px}th{border-bottom:2px solid #444;font-size:0.9em;color:#888}" ++
        "tr:hover{background:#2a2a2a}.size,.mtime{white-space:nowrap}.size{text-align:right}" ++
        "a{color:#58a6ff;text-decoration:none}a:hover{text-decoration:underline}</style></head><body><h1>Index of ");
    try escHtml(w, url);
    try w.writeAll("</h1><table><thead><tr><th>Name</th><th class=\"size\">Size</th><th>Last Modified</th></tr></thead><tbody>");
    if (!std.mem.eql(u8, url, "/"))
        try w.writeAll("<tr><td class=\"name\"><a href=\"../\">../</a></td><td class=\"size\">-</td><td class=\"mtime\">-</td></tr>\n");
    var tb: [64]u8 = undefined;
    for (items.items) |it| {
        try w.writeAll("<tr><td class=\"name\"><a href=\"");
        var href: std.Io.Writer.Allocating = .init(a);
        try encodeComponent(&href.writer, it.name);
        if (it.dir) try href.writer.writeByte('/');
        try escHtml(w, href.written());
        try w.writeAll("\">");
        try escHtml(w, it.name);
        if (it.dir) try w.writeByte('/');
        try w.writeAll("</a></td><td class=\"size\">");
        if (it.dir) try w.writeByte('-') else try fileSize(w, it.size);
        const iso = timefmt.isoUtc(&tb, it.mtime_s * 1000);
        try w.print("</td><td class=\"mtime\">{s} {s}</td></tr>\n", .{ iso[0..10], iso[11..19] });
    }
    try w.writeAll("</tbody></table></body></html>");
    send(req, 200, "text/html", aw.written(), &cors);
}

/// pm2's formatFileSize.
fn fileSize(w: *std.Io.Writer, n: u64) !void {
    const f: f64 = @floatFromInt(n);
    if (n < 1024) return w.print("{d}B", .{n});
    if (n < 1024 * 1024) return w.print("{d:.1}K", .{f / 1024});
    if (n < 1024 * 1024 * 1024) return w.print("{d:.1}M", .{f / (1024 * 1024)});
    return w.print("{d:.1}G", .{f / (1024 * 1024 * 1024)});
}

fn escHtml(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |ch| switch (ch) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '"' => try w.writeAll("&quot;"),
        else => try w.writeByte(ch),
    };
}

/// JavaScript's encodeURIComponent.
fn encodeComponent(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |ch| {
        if (std.ascii.isAlphanumeric(ch) or std.mem.findScalar(u8, "-_.!~*'()", ch) != null) {
            try w.writeByte(ch);
        } else try w.print("%{X:0>2}", .{ch});
    }
}

// ---------------------------------------------------------------- responses

const cors = [_][]const u8{ "Access-Control-Allow-Origin: *", "Access-Control-Allow-Methods: GET" };

fn reason(status: u16) []const u8 {
    return switch (status) {
        200 => "OK",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        431 => "Request Header Fields Too Large",
        else => "Internal Server Error",
    };
}

fn writeHead(req: *Request, status: u16, ctype: ?[]const u8, len: u64, extra: []const []const u8) !void {
    var aw: std.Io.Writer.Allocating = .init(req.a);
    const w = &aw.writer;
    try w.print("HTTP/1.1 {d} {s}\r\n", .{ status, reason(status) });
    if (ctype) |t| try w.print("Content-Type: {s}\r\n", .{t});
    for (extra) |e| try w.print("{s}\r\n", .{e});
    try w.print("Content-Length: {d}\r\nConnection: close\r\n\r\n", .{len});
    req.sent = true;
    _ = writeAll(req.fd, aw.written());
}

fn send(req: *Request, status: u16, ctype: ?[]const u8, content: []const u8, extra: []const []const u8) void {
    writeHead(req, status, ctype, content.len, extra) catch return;
    if (!req.head_only) _ = writeAll(req.fd, content);
}

fn respond(fd: c.fd_t, status: u16, ctype: []const u8, content: []const u8, head_only: bool) void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena.deinit();
    var req: Request = .{ .a = arena.allocator(), .fd = fd, .head_only = head_only };
    send(&req, status, ctype, content, &.{});
}

fn writeAll(fd: c.fd_t, bytes: []const u8) bool {
    var rest = bytes;
    while (rest.len > 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        if (n < 0 and sys.errno() == .INTR) continue;
        if (n <= 0) return false;
        rest = rest[@intCast(n)..];
    }
    return true;
}

/// pm2's Serve.js content types, by extension.
const content_types = [_]struct { []const u8, []const u8 }{
    .{ "3gp", "video/3gpp" },
    .{ "a", "application/octet-stream" },
    .{ "ai", "application/postscript" },
    .{ "aif", "audio/x-aiff" },
    .{ "aiff", "audio/x-aiff" },
    .{ "asc", "application/pgp-signature" },
    .{ "asf", "video/x-ms-asf" },
    .{ "asm", "text/x-asm" },
    .{ "asx", "video/x-ms-asf" },
    .{ "atom", "application/atom+xml" },
    .{ "au", "audio/basic" },
    .{ "avi", "video/x-msvideo" },
    .{ "bat", "application/x-msdownload" },
    .{ "bin", "application/octet-stream" },
    .{ "bmp", "image/bmp" },
    .{ "bz2", "application/x-bzip2" },
    .{ "c", "text/x-c" },
    .{ "cab", "application/vnd.ms-cab-compressed" },
    .{ "cc", "text/x-c" },
    .{ "chm", "application/vnd.ms-htmlhelp" },
    .{ "class", "application/octet-stream" },
    .{ "com", "application/x-msdownload" },
    .{ "conf", "text/plain" },
    .{ "cpp", "text/x-c" },
    .{ "crt", "application/x-x509-ca-cert" },
    .{ "css", "text/css" },
    .{ "csv", "text/csv" },
    .{ "cxx", "text/x-c" },
    .{ "deb", "application/x-debian-package" },
    .{ "der", "application/x-x509-ca-cert" },
    .{ "diff", "text/x-diff" },
    .{ "djv", "image/vnd.djvu" },
    .{ "djvu", "image/vnd.djvu" },
    .{ "dll", "application/x-msdownload" },
    .{ "dmg", "application/octet-stream" },
    .{ "doc", "application/msword" },
    .{ "dot", "application/msword" },
    .{ "dtd", "application/xml-dtd" },
    .{ "dvi", "application/x-dvi" },
    .{ "ear", "application/java-archive" },
    .{ "eml", "message/rfc822" },
    .{ "eps", "application/postscript" },
    .{ "exe", "application/x-msdownload" },
    .{ "f", "text/x-fortran" },
    .{ "f77", "text/x-fortran" },
    .{ "f90", "text/x-fortran" },
    .{ "flv", "video/x-flv" },
    .{ "for", "text/x-fortran" },
    .{ "gem", "application/octet-stream" },
    .{ "gemspec", "text/x-script.ruby" },
    .{ "gif", "image/gif" },
    .{ "gz", "application/x-gzip" },
    .{ "h", "text/x-c" },
    .{ "hh", "text/x-c" },
    .{ "htm", "text/html" },
    .{ "html", "text/html" },
    .{ "ico", "image/vnd.microsoft.icon" },
    .{ "ics", "text/calendar" },
    .{ "ifb", "text/calendar" },
    .{ "iso", "application/octet-stream" },
    .{ "jar", "application/java-archive" },
    .{ "java", "text/x-java-source" },
    .{ "jnlp", "application/x-java-jnlp-file" },
    .{ "jpeg", "image/jpeg" },
    .{ "jpg", "image/jpeg" },
    .{ "js", "application/javascript" },
    .{ "json", "application/json" },
    .{ "log", "text/plain" },
    .{ "m3u", "audio/x-mpegurl" },
    .{ "m4v", "video/mp4" },
    .{ "man", "text/troff" },
    .{ "mathml", "application/mathml+xml" },
    .{ "mbox", "application/mbox" },
    .{ "mdoc", "text/troff" },
    .{ "me", "text/troff" },
    .{ "mid", "audio/midi" },
    .{ "midi", "audio/midi" },
    .{ "mime", "message/rfc822" },
    .{ "mml", "application/mathml+xml" },
    .{ "mng", "video/x-mng" },
    .{ "mov", "video/quicktime" },
    .{ "mp3", "audio/mpeg" },
    .{ "mp4", "video/mp4" },
    .{ "mp4v", "video/mp4" },
    .{ "mpeg", "video/mpeg" },
    .{ "mpg", "video/mpeg" },
    .{ "ms", "text/troff" },
    .{ "msi", "application/x-msdownload" },
    .{ "odp", "application/vnd.oasis.opendocument.presentation" },
    .{ "ods", "application/vnd.oasis.opendocument.spreadsheet" },
    .{ "odt", "application/vnd.oasis.opendocument.text" },
    .{ "ogg", "application/ogg" },
    .{ "p", "text/x-pascal" },
    .{ "pas", "text/x-pascal" },
    .{ "pbm", "image/x-portable-bitmap" },
    .{ "pdf", "application/pdf" },
    .{ "pem", "application/x-x509-ca-cert" },
    .{ "pgm", "image/x-portable-graymap" },
    .{ "pgp", "application/pgp-encrypted" },
    .{ "pkg", "application/octet-stream" },
    .{ "pl", "text/x-script.perl" },
    .{ "pm", "text/x-script.perl-module" },
    .{ "png", "image/png" },
    .{ "pnm", "image/x-portable-anymap" },
    .{ "ppm", "image/x-portable-pixmap" },
    .{ "pps", "application/vnd.ms-powerpoint" },
    .{ "ppt", "application/vnd.ms-powerpoint" },
    .{ "ps", "application/postscript" },
    .{ "psd", "image/vnd.adobe.photoshop" },
    .{ "py", "text/x-script.python" },
    .{ "qt", "video/quicktime" },
    .{ "ra", "audio/x-pn-realaudio" },
    .{ "rake", "text/x-script.ruby" },
    .{ "ram", "audio/x-pn-realaudio" },
    .{ "rar", "application/x-rar-compressed" },
    .{ "rb", "text/x-script.ruby" },
    .{ "rdf", "application/rdf+xml" },
    .{ "roff", "text/troff" },
    .{ "rpm", "application/x-redhat-package-manager" },
    .{ "rss", "application/rss+xml" },
    .{ "rtf", "application/rtf" },
    .{ "ru", "text/x-script.ruby" },
    .{ "s", "text/x-asm" },
    .{ "sgm", "text/sgml" },
    .{ "sgml", "text/sgml" },
    .{ "sh", "application/x-sh" },
    .{ "sig", "application/pgp-signature" },
    .{ "snd", "audio/basic" },
    .{ "so", "application/octet-stream" },
    .{ "svg", "image/svg+xml" },
    .{ "svgz", "image/svg+xml" },
    .{ "swf", "application/x-shockwave-flash" },
    .{ "t", "text/troff" },
    .{ "tar", "application/x-tar" },
    .{ "tbz", "application/x-bzip-compressed-tar" },
    .{ "tcl", "application/x-tcl" },
    .{ "tex", "application/x-tex" },
    .{ "texi", "application/x-texinfo" },
    .{ "texinfo", "application/x-texinfo" },
    .{ "text", "text/plain" },
    .{ "tif", "image/tiff" },
    .{ "tiff", "image/tiff" },
    .{ "torrent", "application/x-bittorrent" },
    .{ "tr", "text/troff" },
    .{ "txt", "text/plain" },
    .{ "vcf", "text/x-vcard" },
    .{ "vcs", "text/x-vcalendar" },
    .{ "vrml", "model/vrml" },
    .{ "war", "application/java-archive" },
    .{ "wav", "audio/x-wav" },
    .{ "webp", "image/webp" },
    .{ "wma", "audio/x-ms-wma" },
    .{ "wmv", "video/x-ms-wmv" },
    .{ "wmx", "video/x-ms-wmx" },
    .{ "wrl", "model/vrml" },
    .{ "wsdl", "application/wsdl+xml" },
    .{ "xbm", "image/x-xbitmap" },
    .{ "xhtml", "application/xhtml+xml" },
    .{ "xls", "application/vnd.ms-excel" },
    .{ "xml", "application/xml" },
    .{ "xpm", "image/x-xpixmap" },
    .{ "xsl", "application/xml" },
    .{ "xslt", "application/xslt+xml" },
    .{ "yaml", "text/yaml" },
    .{ "yml", "text/yaml" },
    .{ "zip", "application/zip" },
    .{ "woff", "application/font-woff" },
    .{ "woff2", "application/font-woff" },
    .{ "otf", "application/font-sfnt" },
    .{ "otc", "application/font-sfnt" },
    .{ "ttf", "application/font-sfnt" },
};

test "serve helpers follow pm2's Serve.js" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("/a b/ü", decodePath(a, "/a%20b/%C3%BC").?);
    try std.testing.expect(decodePath(a, "/%") == null and decodePath(a, "/%zz") == null and decodePath(a, "/%00") == null);
    try std.testing.expectEqualStrings("text/html", contentType("/x/Index.HTML"));
    try std.testing.expectEqualStrings("text/plain", contentType("/x/README"));
    var aw: std.Io.Writer.Allocating = .init(a);
    try encodeComponent(&aw.writer, "a b&c(1).txt");
    try std.testing.expectEqualStrings("a%20b%26c(1).txt", aw.written());
    try std.testing.expect(authorized(a, "Basic dXNlcjpwYXNz", "user", "pass"));
    try std.testing.expect(!authorized(a, "Basic dXNlcjpwYXNz", "user", "nope") and !authorized(a, null, "user", "pass"));
}
