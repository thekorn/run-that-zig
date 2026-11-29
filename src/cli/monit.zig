//! `rtz monit` (also `dashboard`, `dash`): pm2's terminal dashboard
//! (lib/API/Dashboard.js), drawn with plain ANSI sequences instead of blessed.
//! The process list (30% wide, 70% high) is on the left, the selected app's
//! logs (newest first) on the right, custom metrics and metadata below, and a
//! key help line at the bottom.
const std = @import("std");
const c = std.c;
const lib = @import("lib");
const sys = lib.sys;
const paths = lib.paths;
const cli = @import("cli.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const gpa = std.heap.c_allocator;

/// pm2's DEFAULT_LOG_LINES and MAX_LOG_LINES, per process.
const default_lines = 200;
const max_lines = 10000;
const left_pct = 30;
const top_pct = 70;
const refresh_ms = 1000;
/// Columns of a list line with a 7-letter status, plus the borders.
const list_line_w = 54;
const footer = " left/right: switch boards | up/down: scroll | Ctrl-up/down, PgUp/PgDn: page logs | q/Esc/Ctrl-C: exit";

var sig_fd: c.fd_t = -1;

fn onSignal(sig: c.SIG) callconv(.c) void {
    const saved = c._errno().*;
    const b: u8 = @intCast(@backingInt(sig));
    _ = c.write(sig_fd, @ptrCast(&b), 1);
    c._errno().* = saved;
}

pub fn run(home: paths.Home, lines_opt: ?[]const u8) !void {
    // pm2's parseLines: a positive number, capped; anything else is the default.
    const n = if (lines_opt) |l| std.fmt.parseInt(usize, l, 10) catch 0 else 0;
    const max: usize = if (n == 0) default_lines else @min(n, max_lines);
    var saved: c.termios = undefined;
    if (c.isatty(0) == 0 or c.isatty(1) == 0 or c.tcgetattr(0, &saved) != 0)
        return cli.printErr("monit needs a terminal", .{});
    session(home, max, saved) catch |e| switch (e) {
        error.DaemonGone => return cli.printErr("daemon closed the connection", .{}),
        else => return e,
    };
}

const State = struct {
    procs: []Value = &.{},
    selected: usize = 0,
    selected_id: ?i64 = null,
    /// Log lines skipped from the newest one.
    scroll: usize = 0,
    /// Metadata rows skipped from the top.
    meta_scroll: usize = 0,
    /// The board up/down acts on; left/right cycles in pm2's order.
    focus: Board = .list,
    cols: usize = 80,
    rows: usize = 24,

    fn select(st: *State, i: usize) void {
        if (st.procs.len == 0) return;
        st.selected = @min(i, st.procs.len - 1);
        st.selected_id = cli.fint(st.procs[st.selected], "pm_id");
        st.scroll = 0;
        st.meta_scroll = 0;
    }

    fn logRows(st: State) usize {
        return @max(st.rows * top_pct / 100, 3) - 2;
    }
};

/// Raw mode and the alternate screen around the dashboard loop; the terminal
/// is restored on every way out before any error is printed.
fn session(home: paths.Home, max: usize, saved: c.termios) !void {
    var lister = (try cli.connect(gpa, home, true)).?;
    var events = (try cli.connect(gpa, home, true)).?;
    var list_arena: std.heap.ArenaAllocator = .init(gpa);
    defer list_arena.deinit();
    var frame_arena: std.heap.ArenaAllocator = .init(gpa);
    defer frame_arena.deinit();
    lister.msg_a = list_arena.allocator();
    events.msg_a = frame_arena.allocator();
    _ = try events.call("subscribe", .{});

    var logs: Logs = .{ .max = max };
    defer logs.deinit();
    var st: State = .{};
    try fetch(&lister, &list_arena, &st);
    // As pm2's preload: each app's history from its log files, out then err.
    for (st.procs) |p| {
        const e = cli.field(p, "pm2_env");
        for ([_][]const u8{ "pm_out_log_path", "pm_err_log_path" }, [_]bool{ false, true }) |key, is_err| {
            var it = std.mem.splitScalar(u8, try cli.tail(frame_arena.allocator(), cli.fstr(e, key), max), '\n');
            while (it.next()) |line| try logs.push(cli.fint(p, "pm_id"), cli.fstr(p, "name"), is_err, line);
        }
    }
    _ = frame_arena.reset(.retain_capacity);

    var sp: [2]c.fd_t = undefined;
    try sys.pipe(&sp, true);
    defer for (sp) |fd| sys.close(fd);
    sig_fd = sp[1];
    var act: c.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = std.posix.sigemptyset(), .flags = c.SA.RESTART };
    for ([_]c.SIG{ .WINCH, .TERM, .HUP, .INT }) |s| _ = c.sigaction(s, &act, null);

    var raw = saved;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    raw.lflag.IEXTEN = false;
    raw.iflag.IXON = false;
    raw.iflag.ICRNL = false;
    raw.cc[@backingInt(c.V.MIN)] = 1;
    raw.cc[@backingInt(c.V.TIME)] = 0;
    _ = c.tcsetattr(0, .FLUSH, &raw);
    sys.writeAll(1, "\x1b[?1049h\x1b[?25l");
    defer {
        sys.writeAll(1, "\x1b[0m\x1b[?25h\x1b[?1049l");
        _ = c.tcsetattr(0, .FLUSH, &saved);
    }

    termSize(&st);
    var next_list = sys.monotonicMs() + refresh_ms;
    var dirty = true;
    var clear = true;
    while (true) {
        _ = frame_arena.reset(.retain_capacity);
        if (dirty) {
            try draw(frame_arena.allocator(), &st, &logs, clear);
            dirty = false;
            clear = false;
        }
        var fds = [_]c.pollfd{
            .{ .fd = 0, .events = c.POLL.IN, .revents = 0 },
            .{ .fd = events.fd, .events = c.POLL.IN, .revents = 0 },
            .{ .fd = sp[0], .events = c.POLL.IN, .revents = 0 },
        };
        const wait = std.math.clamp(next_list - sys.monotonicMs(), 0, refresh_ms);
        if (c.poll(&fds, fds.len, @intCast(wait)) < 0 and sys.errno() != .INTR) return error.SysCall;

        if (fds[2].revents != 0) {
            var sb: [16]u8 = undefined;
            const got = c.read(sp[0], &sb, sb.len);
            if (got > 0) for (sb[0..@intCast(got)]) |s| {
                if (s != @backingInt(c.SIG.WINCH)) return;
                termSize(&st);
                clear = true;
                dirty = true;
            };
        }
        if (fds[1].revents != 0) {
            var tmp: [65536]u8 = undefined;
            const got = c.read(events.fd, &tmp, tmp.len);
            if (got <= 0) return error.DaemonGone;
            try events.buf.appendSlice(events.a, tmp[0..@intCast(got)]);
            while (std.mem.findScalar(u8, events.buf.items, '\n') != null) {
                const ev = (try events.readMessage()).?;
                const kind = cli.fstr(ev, "event");
                if (std.mem.eql(u8, kind, "process")) next_list = 0;
                if (!std.mem.eql(u8, kind, "log")) continue;
                const id = cli.fint(ev, "pm_id");
                const is_err = std.mem.eql(u8, cli.fstr(ev, "stream"), "err");
                var it = std.mem.splitScalar(u8, cli.fstr(ev, "data"), '\n');
                while (it.next()) |line| try logs.push(id, cli.fstr(ev, "name"), is_err, line);
                if (st.selected_id == id) dirty = true;
            }
        }
        if (fds[0].revents != 0) {
            var kb: [64]u8 = undefined;
            const got = c.read(0, &kb, kb.len);
            if (got <= 0) return;
            if (handleKeys(&st, &logs, kb[0..@intCast(got)])) return;
            dirty = true;
        }
        if (sys.monotonicMs() >= next_list) {
            try fetch(&lister, &list_arena, &st);
            next_list = sys.monotonicMs() + refresh_ms;
            dirty = true;
        }
    }
}

/// Reloads the process list, sorted by name as pm2 does, keeping the
/// selected app selected.
fn fetch(lister: *cli.Client, arena: *std.heap.ArenaAllocator, st: *State) !void {
    _ = arena.reset(.retain_capacity);
    const list = try lister.call("list", .{});
    st.procs = if (list == .array) list.array.items else &.{};
    std.mem.sort(Value, st.procs, {}, struct {
        fn lt(_: void, x: Value, y: Value) bool {
            return switch (std.mem.order(u8, cli.fstr(x, "name"), cli.fstr(y, "name"))) {
                .lt => true,
                .gt => false,
                .eq => cli.fint(x, "pm_id") < cli.fint(y, "pm_id"),
            };
        }
    }.lt);
    for (st.procs, 0..) |p, i| if (st.selected_id == cli.fint(p, "pm_id")) {
        st.selected = i;
        return;
    };
    const keep = st.scroll;
    st.select(st.selected);
    if (st.procs.len == 0) st.selected_id = null;
    st.scroll = keep;
}

/// Returns true when the user asked to quit.
const Board = enum {
    list,
    logs,
    metrics,
    metadata,

    fn next(b: Board, step: i2) Board {
        const n = 4;
        return @fromBackingInt(@intCast(@as(usize, @intCast(@mod(@as(isize, @backingInt(b)) + step, n)))));
    }
};

const metadata_rows = 11;

fn handleKeys(st: *State, logs: *Logs, k: []const u8) bool {
    var i: usize = 0;
    while (i < k.len) {
        switch (k[i]) {
            'q', 3 => return true,
            0x1b => {
                if (i + 2 >= k.len or k[i + 1] != '[') {
                    if (i + 1 == k.len) return true;
                    i += 2;
                    continue;
                }
                const page = st.logRows();
                const count = if (st.selected_id) |id| logs.count(id) else 0;
                // Ctrl-up/down arrive as ESC [ 1 ; 5 A/B and page like PgUp/PgDn.
                var key = k[i + 2];
                var len: usize = 3;
                if (key == '1' and i + 5 < k.len and k[i + 3] == ';' and k[i + 4] == '5') {
                    key = if (k[i + 5] == 'A') '5' else if (k[i + 5] == 'B') '6' else 0;
                    len = 6;
                }
                switch (key) {
                    'C' => st.focus = st.focus.next(1),
                    'D' => st.focus = st.focus.next(-1),
                    'A', 'B' => {
                        const up = key == 'A';
                        switch (st.focus) {
                            .list => if (up) {
                                if (st.selected > 0) st.select(st.selected - 1);
                            } else st.select(st.selected + 1),
                            // Newest first: down goes to older lines.
                            .logs => st.scroll = if (up) st.scroll -| 1 else @min(st.scroll + 1, count -| 1),
                            .metadata => st.meta_scroll = if (up) st.meta_scroll -| 1 else @min(st.meta_scroll + 1, metadata_rows - 1),
                            .metrics => {},
                        }
                    },
                    // As pm2, paging only moves a focused log board.
                    '5' => if (st.focus == .logs) {
                        st.scroll -|= page;
                    },
                    '6' => if (st.focus == .logs) {
                        st.scroll = @min(st.scroll + page, count -| 1);
                    },
                    else => {},
                }
                i += len;
                if (i < k.len and k[i] == '~') i += 1;
                continue;
            },
            else => {},
        }
        i += 1;
    }
    return false;
}

fn termSize(st: *State) void {
    var ws: c.winsize = undefined;
    if (c.ioctl(1, @intCast(c.T.IOCGWINSZ), &ws) == 0 and ws.col > 0 and ws.row > 0) {
        st.cols = ws.col;
        st.rows = ws.row;
    }
}

// ------------------------------------------------------------------ logs

const Logs = struct {
    max: usize,
    by_id: std.AutoHashMapUnmanaged(i64, std.ArrayList([]u8)) = .empty,

    /// pm2's pushLine: `name > line`, the name green for stdout and red for
    /// stderr, dropping the oldest lines past `max`.
    fn push(l: *Logs, id: i64, name: []const u8, is_err: bool, raw: []const u8) !void {
        var clean: std.ArrayList(u8) = .empty;
        defer clean.deinit(gpa);
        try sanitize(&clean, raw);
        if (clean.items.len == 0) return;
        const gop = try l.by_id.getOrPut(gpa, id);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        const buf = gop.value_ptr;
        try buf.append(gpa, try gpa.print("{s}{s}\x1b[39m > {s}", .{ if (is_err) "\x1b[31m" else "\x1b[32m", name, clean.items }));
        if (buf.items.len > l.max) {
            const drop = buf.items.len - l.max;
            for (buf.items[0..drop]) |s| gpa.free(s);
            buf.replaceRangeAssumeCapacity(0, drop, &.{});
        }
    }

    fn count(l: *Logs, id: i64) usize {
        return if (l.by_id.get(id)) |b| b.items.len else 0;
    }

    fn deinit(l: *Logs) void {
        var it = l.by_id.valueIterator();
        while (it.next()) |b| {
            for (b.items) |s| gpa.free(s);
            b.deinit(gpa);
        }
        l.by_id.deinit(gpa);
    }
};

/// pm2's sanitizeLine: keep what a terminal would leave on screen. After a
/// \r only the last segment stays, color (SGR) sequences stay, other escape
/// sequences and control characters go, and tabs become four spaces.
fn sanitize(out: *std.ArrayList(u8), line_in: []const u8) !void {
    var line = std.mem.trimEnd(u8, line_in, "\r");
    if (std.mem.findScalarLast(u8, line, '\r')) |i| line = line[i + 1 ..];
    var i: usize = 0;
    while (i < line.len) {
        const ch = line[i];
        if (ch == 0x1b) {
            if (i + 1 < line.len and line[i + 1] == '[') {
                var j = i + 2;
                while (j < line.len and (std.ascii.isDigit(line[j]) or line[j] == ';' or line[j] == '?')) j += 1;
                while (j < line.len and line[j] >= 0x20 and line[j] <= 0x2f) j += 1;
                if (j < line.len and line[j] >= 0x40 and line[j] <= 0x7e) {
                    if (line[j] == 'm') try out.appendSlice(gpa, line[i .. j + 1]);
                    i = j + 1;
                } else i = j;
            } else if (i + 1 < line.len and line[i + 1] == ']') {
                var j = i + 2;
                while (j < line.len and line[j] != 0x07 and line[j] != 0x1b) j += 1;
                if (j < line.len and line[j] == 0x07) j += 1;
                if (j + 1 < line.len and line[j] == 0x1b and line[j + 1] == '\\') j += 2;
                i = j;
            } else {
                var j = i + 1;
                while (j < line.len and line[j] >= 0x20 and line[j] <= 0x2f) j += 1;
                i = @min(j + 1, line.len);
            }
            continue;
        }
        if (ch == '\t') {
            try out.appendSlice(gpa, "    ");
        } else if (ch >= 0x20 and ch != 0x7f) {
            try out.append(gpa, ch);
        }
        i += 1;
    }
}

// --------------------------------------------------------------- drawing

/// Writes `s` cut or padded to exactly `width` columns, keeping its color
/// sequences, then resets all attributes.
fn fit(w: *std.Io.Writer, s: []const u8, width: usize) !void {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b and i + 1 < s.len and s[i + 1] == '[') {
            var j = i + 2;
            while (j < s.len and !(s[j] >= 0x40 and s[j] <= 0x7e)) j += 1;
            j = @min(j + 1, s.len);
            try w.writeAll(s[i..j]);
            i = j;
            continue;
        }
        if (n == width) break;
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        try w.writeAll(s[i..@min(i + len, s.len)]);
        i += len;
        n += 1;
    }
    try w.splatByteAll(' ', width - n);
    try w.writeAll("\x1b[0m");
}

const Box = struct {
    x: usize,
    y: usize,
    w: usize,
    h: usize,
    label: []const u8,
    /// Border color: blue for the focused process list, white otherwise.
    border: []const u8 = "\x1b[37m",
    pad: usize = 1,
};

fn drawBox(w: *std.Io.Writer, b: Box, lines: []const []const u8, selected: ?usize) !void {
    const inner = b.w - 2;
    const label_w = @min(std.unicode.utf8CountCodepoints(b.label) catch b.label.len, inner);
    try w.print("\x1b[{d};{d}H{s}┌\x1b[0m", .{ b.y, b.x, b.border });
    try fit(w, b.label, label_w);
    try w.writeAll(b.border);
    for (0..inner - label_w) |_| try w.writeAll("─");
    try w.writeAll("┐\x1b[0m");
    for (0..b.h - 2) |r| {
        try w.print("\x1b[{d};{d}H{s}│\x1b[0m", .{ b.y + 1 + r, b.x, b.border });
        try w.splatByteAll(' ', b.pad);
        if (selected == r) try w.writeAll("\x1b[44m\x1b[37m");
        try fit(w, if (r < lines.len) lines[r] else "", inner - 2 * b.pad);
        try w.splatByteAll(' ', b.pad);
        try w.print("{s}│\x1b[0m", .{b.border});
    }
    try w.print("\x1b[{d};{d}H{s}└", .{ b.y + b.h - 1, b.x, b.border });
    for (0..inner) |_| try w.writeAll("─");
    try w.writeAll("┘\x1b[0m");
}

/// The focused board's border is blue, the others white, as in pm2.
fn border(st: *const State, b: Board) []const u8 {
    return if (st.focus == b) "\x1b[34m" else "\x1b[37m";
}

fn draw(a: Allocator, st: *State, logs: *Logs, clear: bool) !void {
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    if (clear) try w.writeAll("\x1b[H\x1b[2J");
    defer sys.writeAll(1, aw.written());
    if (st.cols < 40 or st.rows < 12) {
        try w.writeAll("\x1b[H\x1b[2JTerminal too small for rtz monit");
        return;
    }
    // pm2's 30%, widened (up to half the screen) so a list line with its
    // status fits: pm2 cuts the status off on terminals under ~180 columns.
    const left_w = @max(st.cols * left_pct / 100, @min(list_line_w, st.cols / 2));
    const right_w = st.cols - left_w;
    const top_h = st.rows * top_pct / 100;
    const bottom_h = st.rows - 1 - top_h;
    const now = sys.realtimeMs();

    // Process list, scrolled to keep the selection visible.
    var total_mem: i64 = 0;
    for (st.procs) |p| total_mem += cli.fint(cli.field(p, "monit"), "memory");
    var items: std.ArrayList([]const u8) = .empty;
    const list_rows = top_h - 2;
    const first = if (st.selected >= list_rows) st.selected - list_rows + 1 else 0;
    if (st.procs.len == 0) try items.append(a, "No process available");
    for (st.procs[@min(first, st.procs.len)..]) |p| {
        if (items.items.len == list_rows) break;
        try items.append(a, try procItem(a, p, total_mem));
    }
    try drawBox(w, .{ .x = 1, .y = 1, .w = left_w, .h = top_h, .label = " Process List ", .border = border(st, .list), .pad = 0 }, items.items, if (st.procs.len > 0) st.selected - first else null);

    const sel: ?Value = if (st.procs.len > 0) st.procs[st.selected] else null;
    // Logs, newest first.
    var log_lines: std.ArrayList([]const u8) = .empty;
    var label: []const u8 = " Logs ";
    if (sel) |p| {
        label = try a.print("  {s} Logs  ", .{cli.fstr(p, "name")});
        if (logs.by_id.get(cli.fint(p, "pm_id"))) |buf| {
            var i = buf.items.len -| st.scroll;
            while (i > 0 and log_lines.items.len < top_h - 2) : (i -= 1) try log_lines.append(a, buf.items[i - 1]);
        }
    }
    try drawBox(w, .{ .x = left_w + 1, .y = 1, .w = right_w, .h = top_h, .label = label, .border = border(st, .logs) }, log_lines.items, null);

    // rtz apps report no custom metrics (pm2's axm probes).
    try drawBox(w, .{ .x = 1, .y = top_h + 1, .w = left_w, .h = bottom_h, .label = " Custom Metrics ", .border = border(st, .metrics) }, &.{}, null);
    try drawBox(w, .{ .x = left_w + 1, .y = top_h + 1, .w = right_w, .h = bottom_h, .label = " Metadata ", .border = border(st, .metadata) }, if (sel) |p| (try metadata(a, p, now))[st.meta_scroll..] else &.{}, null);

    try w.print("\x1b[{d};1H", .{st.rows});
    try fit(w, footer, st.cols);
}

/// pm2's list line: `[id] name Mem: N MB  CPU: N %  status`, memory and CPU
/// colored from green to red by their share.
fn procItem(a: Allocator, p: Value, total_mem: i64) ![]const u8 {
    const e = cli.field(p, "pm2_env");
    const m = cli.field(p, "monit");
    const mem = cli.fint(m, "memory");
    const mem_pct: f64 = if (total_mem > 0) @as(f64, @floatFromInt(mem)) * 100 / @as(f64, @floatFromInt(total_mem)) else 0;
    const cpu: f64 = switch (cli.field(m, "cpu")) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => 0,
    };
    // Names are cut to 15 columns with an ellipsis, then padded.
    const name = cli.fstr(p, "name");
    var nb: std.ArrayList(u8) = .empty;
    var cols: usize = 0;
    var view = std.unicode.Utf8View.init(name) catch std.unicode.Utf8View.initUnchecked("?");
    var it = view.iterator();
    while (it.nextCodepointSlice()) |cp| {
        if (cols == 14 and (std.unicode.utf8CountCodepoints(name) catch name.len) > 15) {
            try nb.appendSlice(a, "…");
            cols += 1;
            break;
        }
        try nb.appendSlice(a, cp);
        cols += 1;
        if (cols == 15) break;
    }
    try nb.appendNTimes(a, ' ', 15 - cols);
    const status = cli.fstr(e, "status");
    return a.print("[{d: >2}] {s} Mem: \x1b[1m{s}{d: >3}\x1b[39m\x1b[22m MB  CPU: \x1b[1m{s}{d: >2}\x1b[39m\x1b[22m %  {s}\x1b[1m{s}\x1b[39m\x1b[22m", .{
        @as(u64, @intCast(@max(cli.fint(p, "pm_id"), 0))),                 nb.items,
        try gradient(a, mem_pct),                                          @as(u64, @intCast(@divFloor(@max(mem, 0) + 524288, 1048576))),
        try gradient(a, cpu),                                              cpu,
        if (std.mem.eql(u8, status, "online")) "\x1b[32m" else "\x1b[31m", status,
    });
}

/// pm2's gradient(p, red, green): green at 0%, red at 100%, as 24-bit color.
fn gradient(a: Allocator, pct: f64) ![]const u8 {
    const w1 = std.math.clamp(pct, 0, 100) / 100;
    return a.print("\x1b[38;2;{d};{d};0m", .{ @as(u8, @intFromFloat(255 * w1)), @as(u8, @intFromFloat(255 * (1 - w1))) });
}

fn join(a: Allocator, v: Value, sep: []const u8) ![]const u8 {
    if (v != .array or v.array.items.len == 0) return "N/A";
    var out: std.ArrayList(u8) = .empty;
    for (v.array.items, 0..) |item, i| {
        if (i > 0) try out.appendSlice(a, sep);
        if (item == .string) try out.appendSlice(a, item.string);
    }
    return out.items;
}

fn metadata(a: Allocator, p: Value, now: i64) ![]const []const u8 {
    const e = cli.field(p, "pm2_env");
    const online = std.mem.eql(u8, cli.fstr(e, "status"), "online");
    const watch = cli.field(e, "watch") == .bool and cli.field(e, "watch").bool;
    const rows = [_]struct { []const u8, []const u8 }{
        .{ "App Name", try a.print("\x1b[1m{s}\x1b[22m", .{cli.fstr(p, "name")}) },
        .{ "Namespace", try a.print("\x1b[1m{s}\x1b[22m", .{cli.fstr(e, "namespace")}) },
        .{ "Restarts", try a.print("{d}", .{cli.fint(e, "restart_time")}) },
        .{ "Uptime", if (online and cli.fint(e, "pm_uptime") > 0) try cli.since(a, now - cli.fint(e, "pm_uptime")) else "0" },
        .{ "Script path", cli.fstr(e, "pm_exec_path") },
        .{ "Script args", try join(a, cli.field(e, "args"), " ") },
        .{ "Interpreter", cli.fstr(e, "exec_interpreter") },
        .{ "Interpreter args", try join(a, cli.field(e, "node_args"), ",") },
        .{ "Exec mode", if (std.mem.eql(u8, cli.fstr(e, "exec_mode"), "cluster_mode")) "\x1b[34m\x1b[1mcluster\x1b[22m\x1b[39m" else "\x1b[1mfork\x1b[22m" },
        .{ "watch & reload", if (watch) "\x1b[32m\x1b[1m✔\x1b[22m\x1b[39m" else "\x1b[31m\x1b[1m✘\x1b[22m\x1b[39m" },
        .{ "Unstable restarts", try a.print("{d}", .{cli.fint(e, "unstable_restarts")}) },
    };
    const out = try a.alloc([]const u8, rows.len);
    for (rows, out) |r, *o| o.* = try a.print("{s: <22}{s}", .{ r[0], r[1] });
    return out;
}

fn expectFit(s: []const u8, width: usize, want: []const u8) !void {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try fit(&w, s, width);
    try std.testing.expectEqualStrings(want, w.buffered());
}

test "fit cuts by columns and keeps color sequences" {
    try expectFit("ab", 4, "ab  \x1b[0m");
    try expectFit("\x1b[32mabcdef\x1b[39m", 3, "\x1b[32mabc\x1b[0m");
    try expectFit("é✔x", 2, "é✔\x1b[0m");
    try expectFit("\x1b[1mab\x1b[22m", 2, "\x1b[1mab\x1b[22m\x1b[0m");
}

test "sanitize keeps what a terminal shows" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try sanitize(&out, "10%\r50%\r100%\r");
    try std.testing.expectEqualStrings("100%", out.items);
    out.clearRetainingCapacity();
    try sanitize(&out, "\x1b]0;title\x07\x1b[2K\x1b[31mred\x1b[0m\ta\x01b");
    try std.testing.expectEqualStrings("\x1b[31mred\x1b[0m    ab", out.items);
}

test "left/right cycle the boards and keys act on the focused one" {
    var logs: Logs = .{ .max = 10 };
    defer logs.deinit();
    var st: State = .{ .selected_id = 7 };
    for (0..3) |i| try logs.push(7, "app", false, if (i == 0) "a" else "b");
    try std.testing.expect(!handleKeys(&st, &logs, "\x1b[C"));
    try std.testing.expectEqual(Board.logs, st.focus);
    // On the logs board, down scrolls to older lines and stops at the oldest.
    _ = handleKeys(&st, &logs, "\x1b[B\x1b[B\x1b[B");
    try std.testing.expectEqual(@as(usize, 2), st.scroll);
    // Left from the list wraps to metadata; paging leaves the logs alone there.
    _ = handleKeys(&st, &logs, "\x1b[D\x1b[D\x1b[6~\x1b[1;5B\x1b[B");
    try std.testing.expectEqual(Board.metadata, st.focus);
    try std.testing.expectEqual(@as(usize, 2), st.scroll);
    try std.testing.expectEqual(@as(usize, 1), st.meta_scroll);
    _ = handleKeys(&st, &logs, "\x1b[C");
    try std.testing.expectEqual(Board.list, st.focus);
    try std.testing.expect(handleKeys(&st, &logs, "q"));
}

test "up/down move the selection on the list board and page keys page logs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var procs: [3]Value = undefined;
    for (&procs, [_]i64{ 4, 9, 2 }) |*p, id| {
        var o: std.json.ObjectMap = .empty;
        try o.put(arena.allocator(), "pm_id", .{ .integer = id });
        p.* = .{ .object = o };
    }
    var logs: Logs = .{ .max = 100 };
    defer logs.deinit();
    for (0..40) |_| try logs.push(9, "api", true, "line");
    var st: State = .{ .procs = &procs, .rows = 10, .scroll = 5, .meta_scroll = 2 };
    // Up at the top stays put; down selects the next app by pm_id and resets scrolling.
    _ = handleKeys(&st, &logs, "\x1b[A\x1b[B");
    try std.testing.expectEqual(@as(usize, 1), st.selected);
    try std.testing.expectEqual(@as(?i64, 9), st.selected_id);
    try std.testing.expectEqual(@as(usize, 0), st.scroll);
    try std.testing.expectEqual(@as(usize, 0), st.meta_scroll);
    _ = handleKeys(&st, &logs, "\x1b[B\x1b[B\x1b[B");
    try std.testing.expectEqual(@as(?i64, 2), st.selected_id);
    _ = handleKeys(&st, &logs, "\x1b[A");
    try std.testing.expectEqual(@as(?i64, 9), st.selected_id);
    // On the logs board a page is logRows() lines: 10 rows * 70% - 2 borders = 5.
    st.focus = .logs;
    _ = handleKeys(&st, &logs, "\x1b[6~\x1b[6~");
    try std.testing.expectEqual(@as(usize, 10), st.scroll);
    _ = handleKeys(&st, &logs, "\x1b[1;5A");
    try std.testing.expectEqual(@as(usize, 5), st.scroll);
    _ = handleKeys(&st, &logs, "\x1b[1;5B\x1b[1;5B\x1b[1;5B\x1b[1;5B\x1b[1;5B\x1b[1;5B\x1b[1;5B\x1b[1;5B");
    try std.testing.expectEqual(@as(usize, 39), st.scroll);
    _ = handleKeys(&st, &logs, "\x1b[5~\x1b[5~\x1b[5~\x1b[5~\x1b[5~\x1b[5~\x1b[5~\x1b[5~\x1b[5~");
    try std.testing.expectEqual(@as(usize, 0), st.scroll);
    // Metrics ignore up/down; other ESC sequences are skipped, a lone ESC and Ctrl-C quit.
    st.focus = .metrics;
    try std.testing.expect(!handleKeys(&st, &logs, "\x1b[B\x1bOx\x1b[1;2Cz"));
    try std.testing.expectEqual(Board.metrics, st.focus);
    try std.testing.expect(handleKeys(&st, &logs, "\x1b"));
    try std.testing.expect(handleKeys(&st, &logs, "x\x03"));
}

test "logs keep the newest max lines per app and drop empty ones" {
    var logs: Logs = .{ .max = 2 };
    defer logs.deinit();
    for ([_][]const u8{ "one", "two", "\x1b[2K", "three" }) |line| try logs.push(1, "web", false, line);
    try logs.push(2, "worker", true, "oops");
    const web = logs.by_id.get(1).?.items;
    try std.testing.expectEqual(@as(usize, 2), web.len);
    try std.testing.expectEqualStrings("\x1b[32mweb\x1b[39m > two", web[0]);
    try std.testing.expectEqualStrings("\x1b[32mweb\x1b[39m > three", web[1]);
    try std.testing.expectEqualStrings("\x1b[31mworker\x1b[39m > oops", logs.by_id.get(2).?.items[0]);
    try std.testing.expectEqual(@as(usize, 0), logs.count(3));
}

test "sanitize drops non-color escapes of every kind" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    // Charset select (ESC ( B), cursor moves with private params, an OSC ended
    // by ESC \, DEL, and a CSI cut off at the end of the line.
    try sanitize(&out, "a\x1b(Bb\x1b[?25lc\x1b]8;;http://x\x1b\\d\x7fe\x1b[3");
    try std.testing.expectEqualStrings("abcde", out.items);
    out.clearRetainingCapacity();
    try sanitize(&out, "x\x1b");
    try std.testing.expectEqualStrings("x", out.items);
}
