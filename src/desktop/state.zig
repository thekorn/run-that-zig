//! What the window shows and how it changes: a snapshot of the daemon's
//! process list taken every second, the selected app's log tails, and at
//! most one `rtz` command running at a time, whose output is read on the
//! main thread as it arrives.
const std = @import("std");
const nanoui = @import("nanoui");
const sys = @import("lib").sys;
const rtz = @import("rtz.zig");

const Allocator = std.mem.Allocator;

/// Lines of each log kept on screen.
pub const log_lines = 400;
pub const refresh_ms = 1000;
/// Samples of CPU and memory kept per app for the graphs.
pub const samples = 120;

/// An app's recent CPU (%) and memory (bytes), oldest first.
pub const History = struct {
    cpu: [samples]f32 = @splat(0),
    mem: [samples]f32 = @splat(0),
    len: usize = 0,

    fn push(h: *History, cpu: f32, mem: f32) void {
        if (h.len == samples) {
            std.mem.copyForwards(f32, h.cpu[0 .. samples - 1], h.cpu[1..]);
            std.mem.copyForwards(f32, h.mem[0 .. samples - 1], h.mem[1..]);
            h.len -= 1;
        }
        h.cpu[h.len] = cpu;
        h.mem[h.len] = mem;
        h.len += 1;
    }
};

pub const State = struct {
    gpa: Allocator,
    daemon: rtz.Daemon,
    /// The `rtz` CLI that runs commands; "" when none was found.
    rtz_exe: []const u8 = "",
    /// The window to draw again when something outside its events changes;
    /// null in tests, which also run no commands and open no dialogs.
    window: ?*nanoui.Window = null,

    /// The last snapshot, all of it in `snap`.
    snap: std.heap.ArenaAllocator,
    connected: bool = false,
    daemon_pid: i64 = 0,
    procs: []const rtz.Proc = &.{},
    out_tail: []const u8 = "",
    err_tail: []const u8 = "",
    /// Wall-clock milliseconds of the snapshot, for uptimes.
    now_ms: i64 = 0,

    /// By pm_id.
    history: std.AutoHashMapUnmanaged(i64, History) = .empty,

    selected: ?i64 = null,
    log_tab: usize = 0,
    /// Scroll the log to its end at the next frame.
    follow_logs: bool = true,

    running: ?Running = null,
    /// The arguments of the last command asked for, joined by spaces.
    last_command: std.ArrayList(u8) = .empty,
    /// What the last command printed (its last line), owned by `gpa`.
    message: []const u8 = "",
    message_ok: bool = true,

    pub const Running = struct {
        child: rtz.Child,
        watch: nanoui.fdwatch.Watch,
        output: std.ArrayList(u8) = .empty,
        label: []const u8,
    };

    pub fn init(gpa: Allocator, sock: [:0]const u8) State {
        return .{ .gpa = gpa, .daemon = .{ .gpa = gpa, .sock = sock }, .snap = .init(gpa) };
    }

    pub fn deinit(s: *State) void {
        if (s.running) |*r| {
            r.watch.cancel();
            sys.close(r.child.fd);
            r.output.deinit(s.gpa);
            s.gpa.free(r.label);
        }
        s.daemon.deinit();
        s.history.deinit(s.gpa);
        s.snap.deinit();
        s.last_command.deinit(s.gpa);
        s.gpa.free(s.message);
    }

    pub fn selectedProc(s: *const State) ?*const rtz.Proc {
        const id = s.selected orelse return null;
        for (s.procs) |*p| if (p.id == id) return p;
        return null;
    }

    pub fn historyOf(s: *const State, id: i64) ?*const History {
        return s.history.getPtr(id);
    }

    fn sample(s: *State) void {
        for (s.procs) |p| {
            const e = s.history.getOrPut(s.gpa, p.id) catch continue;
            if (!e.found_existing) e.value_ptr.* = .{};
            e.value_ptr.push(@floatCast(p.cpu), @floatFromInt(p.memory));
        }
    }

    pub fn select(s: *State, id: i64) void {
        if (s.selected == id) return;
        s.selected = id;
        s.follow_logs = true;
        s.loadLogs();
    }

    /// Takes a new snapshot from the daemon.
    pub fn refresh(s: *State) void {
        // The previous snapshot stays alive until this one replaces it.
        var next: std.heap.ArenaAllocator = .init(s.gpa);
        const a = next.allocator();
        const procs = s.daemon.list(a);
        s.snap.deinit();
        s.snap = next;
        s.now_ms = sys.realtimeMs();
        s.connected = procs != null;
        s.daemon_pid = s.daemon.pid;
        s.procs = procs orelse &.{};
        s.sample();
        if (s.selectedProc() == null) s.selected = if (s.procs.len > 0) s.procs[0].id else null;
        s.loadLogs();
    }

    /// Shows `procs` as if the daemon had listed them (for tests).
    pub fn setSnapshot(s: *State, procs: []const rtz.Proc, now_ms: i64) void {
        s.connected = true;
        s.procs = s.snap.allocator().dupe(rtz.Proc, procs) catch &.{};
        s.now_ms = now_ms;
        s.sample();
        if (s.selectedProc() == null) s.selected = if (s.procs.len > 0) s.procs[0].id else null;
        s.loadLogs();
    }

    fn loadLogs(s: *State) void {
        const p = s.selectedProc() orelse {
            s.out_tail = "";
            s.err_tail = "";
            return;
        };
        const a = s.snap.allocator();
        const out = rtz.tail(a, p.out_log, log_lines);
        const err = rtz.tail(a, p.err_log, log_lines);
        if (out.len != s.out_tail.len or err.len != s.err_tail.len) s.follow_logs = true;
        s.out_tail = out;
        s.err_tail = err;
    }

    /// Asks for a script or an ecosystem file to start, after this frame.
    pub fn askStart(s: *State) void {
        s.record(&.{"start"});
        if (s.window == null) return;
        nanoui.App.soon(s, openStartDialog);
    }

    fn openStartDialog(ctx: ?*anyopaque) callconv(.c) void {
        const s: *State = @ptrCast(@alignCast(ctx.?));
        const picked = nanoui.dialog.open(s.gpa, .{
            .title = "Start with rtz",
            .button = "Start",
            .message = "Choose a script (app.js, worker.py, …) or an ecosystem file (.json, .yml, .config.js).",
        }) catch return;
        const paths = picked orelse return;
        defer nanoui.dialog.freePaths(s.gpa, paths);
        if (paths.len == 0) return;
        s.startFile(paths[0]);
    }

    /// Starts a file dropped on the window, given as a `file://` URL;
    /// other links are ignored.
    pub fn startDropped(s: *State, url: []const u8) void {
        if (!std.mem.startsWith(u8, url, "file://")) return;
        const objc = nanoui.objc;
        const pool = objc.Pool.push();
        defer pool.pop();
        // Finder drags file reference URLs (file:///.file/id=…), which
        // `filePathURL` turns into the file's path; it also decodes %20s.
        const ns_url = objc.msg(?objc.Object, objc.class("NSURL"), "URLWithString:", .{objc.nsString(url)}) orelse return;
        const path_url = objc.msg(?objc.Object, ns_url, "filePathURL", .{}) orelse return;
        const path = s.gpa.dupe(u8, objc.fromNSString(objc.msg(?objc.Object, path_url, "path", .{}))) catch return;
        defer s.gpa.free(path);
        if (path.len > 0) s.startFile(path);
    }

    fn startFile(s: *State, path: []const u8) void {
        // Ecosystem files resolve relative `cwd`s against the directory
        // the CLI runs in: the file's own.
        s.runIn(&.{ "start", path }, std.Io.Dir.path.dirname(path) orelse "/");
    }

    /// Runs `rtz args...`; its output arrives in `message`.
    pub fn run(s: *State, args: []const []const u8) void {
        s.runIn(args, s.daemonHome());
    }

    fn daemonHome(s: *State) []const u8 {
        return std.Io.Dir.path.dirname(s.daemon.sock) orelse "/";
    }

    fn record(s: *State, args: []const []const u8) void {
        s.last_command.clearRetainingCapacity();
        for (args, 0..) |arg, i| {
            if (i > 0) s.last_command.append(s.gpa, ' ') catch {};
            s.last_command.appendSlice(s.gpa, arg) catch {};
        }
    }

    fn runIn(s: *State, args: []const []const u8, cwd: []const u8) void {
        s.record(args);
        if (s.running != null or s.window == null) return;
        if (s.rtz_exe.len == 0) return s.setMessage("rtz CLI not found", false);
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        // The daemon is a child of the first command that needs one, and
        // keeps that command's environment for the apps it starts.
        const child = rtz.spawn(arena.allocator(), s.rtz_exe, args, if (sys.exists(sys.dupeZ(arena.allocator(), cwd) catch "")) cwd else "/") catch
            return s.setMessage("could not run rtz", false);
        const label = s.gpa.dupe(u8, s.last_command.items) catch "";
        const watch = nanoui.fdwatch.readable(child.fd, s, onOutput) catch {
            sys.close(child.fd);
            _ = rtz.wait(child.pid);
            s.gpa.free(label);
            return s.setMessage("could not watch rtz", false);
        };
        s.running = .{ .child = child, .watch = watch, .label = label };
        s.redraw();
    }

    fn onOutput(ctx: ?*anyopaque) callconv(.c) void {
        const s: *State = @ptrCast(@alignCast(ctx.?));
        const r = &(s.running orelse return);
        var buf: [16384]u8 = undefined;
        while (true) {
            const n = std.c.read(r.child.fd, &buf, buf.len);
            if (n > 0) {
                r.output.appendSlice(s.gpa, buf[0..@intCast(n)]) catch {};
                continue;
            }
            if (n < 0 and sys.errno() == .INTR) continue;
            if (n < 0) return; // EAGAIN: more later
            break;
        }
        // End of file: the command is done.
        r.watch.cancel();
        sys.close(r.child.fd);
        const code = rtz.wait(r.child.pid);
        s.setMessage(summary(r.output.items, code), code == 0);
        r.output.deinit(s.gpa);
        s.gpa.free(r.label);
        s.running = null;
        s.refresh();
        s.redraw();
    }

    fn setMessage(s: *State, text: []const u8, ok: bool) void {
        const copy = s.gpa.dupe(u8, text) catch return;
        s.gpa.free(s.message);
        s.message = copy;
        s.message_ok = ok;
    }

    pub fn redraw(s: *State) void {
        if (s.window) |w| w.redraw();
    }
};

/// The line of a command's output worth showing: its last error, else its
/// last line that isn't part of the process table, without ANSI colors.
pub fn summary(output: []const u8, code: u8) []const u8 {
    var last: []const u8 = "";
    var last_err: []const u8 = "";
    var it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (line.len == 0 or isTableLine(line)) continue;
        last = line;
        if (std.mem.find(u8, line, "[ERROR]") != null) last_err = line;
    }
    if (last_err.len > 0) return last_err;
    if (last.len > 0) return last;
    return if (code == 0) "done" else "rtz failed";
}

fn isTableLine(line: []const u8) bool {
    // The process table's borders and rows are box-drawing characters.
    return std.mem.startsWith(u8, line, "┌") or std.mem.startsWith(u8, line, "│") or
        std.mem.startsWith(u8, line, "├") or std.mem.startsWith(u8, line, "└") or line[0] == 0x1b;
}

test summary {
    try std.testing.expectEqualStrings("[RTZ] Applying action stopProcessId on app [web](ids: [ 0 ])", summary(
        "[RTZ] Applying action stopProcessId on app [web](ids: [ 0 ])\n┌────┐\n│ id │\n└────┘\n",
        0,
    ));
    try std.testing.expectEqualStrings("[RTZ][ERROR] Process or Namespace nope not found", summary(
        "[RTZ][ERROR] Process or Namespace nope not found\n[RTZ] something after\n",
        1,
    ));
    try std.testing.expectEqualStrings("rtz failed", summary("", 1));
}
