//! `rtz startup` / `rtz unstartup`: boot scripts that run `rtz resurrect`,
//! following pm2's lib/API/Startup.js and its systemd and launchd templates.
const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");

const Allocator = std.mem.Allocator;

pub const Platform = enum { systemd, launchd };

/// pm2's other init systems, which rtz does not generate yet.
pub const unsupported = [_][]const u8{ "ubuntu", "ubuntu12", "ubuntu14", "centos", "redhat", "amazon", "gentoo", "arch", "oracle", "upstart", "systemv", "openrc", "rcd", "freebsd", "rcd-openbsd", "openbsd", "smf", "sunos", "solaris", "macos", "darwin" };

pub const Options = struct {
    user: []const u8,
    /// RTZ_HOME the service uses.
    home: []const u8,
    /// Absolute path of the rtz binary.
    rtz: []const u8,
    /// PATH for the service.
    path_env: []const u8,
    service_name: []const u8,
    /// systemd: wait for network-online.target (pm2's --wait-ip).
    wait_ip: bool = false,
};

/// pm2's detectInitSystem, limited to what rtz supports.
pub fn detect(a: Allocator, path_env: ?[]const u8) !?Platform {
    if (try sys.which(a, "systemctl", path_env) != null) return .systemd;
    if (try sys.which(a, "launchctl", path_env) != null) return .launchd;
    return null;
}

pub fn defaultServiceName(a: Allocator, platform: Platform, user: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}{s}", .{ if (platform == .systemd) "rtz-" else "rtz.", user });
}

/// Where the script goes. launchd agents live in the user's home.
pub fn destination(a: Allocator, platform: Platform, o: Options, user_home: []const u8) ![]const u8 {
    return switch (platform) {
        .systemd => std.fmt.allocPrint(a, "/etc/systemd/system/{s}.service", .{o.service_name}),
        .launchd => std.fmt.allocPrint(a, "{s}/Library/LaunchAgents/{s}.plist", .{ user_home, o.service_name }),
    };
}

pub fn render(a: Allocator, platform: Platform, o: Options) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    switch (platform) {
        .systemd => try w.print(
            \\[Unit]
            \\Description=rtz process manager
            \\Documentation=https://github.com/thekorn/run-that-zig
            \\{s}
            \\
            \\[Service]
            \\Type=forking
            \\User={s}
            \\LimitNOFILE=infinity
            \\LimitNPROC=infinity
            \\LimitCORE=infinity
            \\Environment=PATH={s}:/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin
            \\Environment=RTZ_HOME={s}
            \\PIDFile={s}/rtz.pid
            \\Restart=on-failure
            \\
            \\ExecStart={s} resurrect
            \\ExecReload={s} reload all
            \\ExecStop={s} kill
            \\
            \\[Install]
            \\WantedBy=multi-user.target
            \\
        , .{
            if (o.wait_ip) "Wants=network-online.target\nAfter=network-online.target" else "After=network.target",
            o.user,
            o.path_env,
            o.home,
            o.home,
            o.rtz,
            o.rtz,
            o.rtz,
        }),
        .launchd => {
            // The daemon starts its own session, so it outlives this job.
            try w.writeAll(
                \\<?xml version="1.0" encoding="UTF-8"?>
                \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
                \\<plist version="1.0">
                \\  <dict>
                \\    <key>Label</key>
                \\    <string>
            );
            try xml(w, o.service_name);
            try w.writeAll("</string>\n    <key>UserName</key>\n    <string>");
            try xml(w, o.user);
            try w.writeAll(
                \\</string>
                \\    <key>ProgramArguments</key>
                \\    <array>
                \\      <string>
            );
            try xml(w, o.rtz);
            try w.writeAll(
                \\</string>
                \\      <string>resurrect</string>
                \\    </array>
                \\    <key>RunAtLoad</key>
                \\    <true/>
                \\    <key>LaunchOnlyOnce</key>
                \\    <true/>
                \\    <key>AbandonProcessGroup</key>
                \\    <true/>
                \\    <key>EnvironmentVariables</key>
                \\    <dict>
                \\      <key>PATH</key>
                \\      <string>
            );
            try xml(w, o.path_env);
            try w.writeAll("</string>\n      <key>RTZ_HOME</key>\n      <string>");
            try xml(w, o.home);
            try w.writeAll("</string>\n    </dict>\n    <key>StandardErrorPath</key>\n    <string>/tmp/");
            try xml(w, o.service_name);
            try w.writeAll(".err</string>\n    <key>StandardOutPath</key>\n    <string>/tmp/");
            try xml(w, o.service_name);
            try w.writeAll(".out</string>\n  </dict>\n</plist>\n");
        },
    }
    return aw.written();
}

fn xml(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |ch| switch (ch) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        else => try w.writeByte(ch),
    };
}

/// pm2's command lists for installing and removing the script.
pub fn commands(a: Allocator, platform: Platform, install: bool, o: Options, dest: []const u8) ![]const []const u8 {
    return switch (platform) {
        .systemd => if (install)
            try a.dupe([]const u8, &.{try std.fmt.allocPrint(a, "systemctl enable {s}", .{o.service_name})})
        else
            try a.dupe([]const u8, &.{
                try std.fmt.allocPrint(a, "systemctl stop {s}", .{o.service_name}),
                try std.fmt.allocPrint(a, "systemctl disable {s}", .{o.service_name}),
                try std.fmt.allocPrint(a, "rm {s}", .{dest}),
            }),
        .launchd => if (install)
            try a.dupe([]const u8, &.{try std.fmt.allocPrint(a, "launchctl load -w '{s}'", .{dest})})
        else
            try a.dupe([]const u8, &.{
                try std.fmt.allocPrint(a, "launchctl remove {s} || true", .{o.service_name}),
                try std.fmt.allocPrint(a, "rm '{s}'", .{dest}),
            }),
    };
}

test "systemd unit runs resurrect with the service's RTZ_HOME" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o: Options = .{ .user = "deploy", .home = "/home/deploy/.rtz", .rtz = "/usr/local/bin/rtz", .path_env = "/opt/node/bin", .service_name = try defaultServiceName(a, .systemd, "deploy") };
    const unit = try render(a, .systemd, o);
    for ([_][]const u8{
        "User=deploy\n",
        "Environment=RTZ_HOME=/home/deploy/.rtz\n",
        "PIDFile=/home/deploy/.rtz/rtz.pid\n",
        "ExecStart=/usr/local/bin/rtz resurrect\n",
        "ExecStop=/usr/local/bin/rtz kill\n",
        "Environment=PATH=/opt/node/bin:/bin:",
        "After=network.target\n",
    }) |want| try std.testing.expect(std.mem.indexOf(u8, unit, want) != null);
    try std.testing.expectEqualStrings("/etc/systemd/system/rtz-deploy.service", try destination(a, .systemd, o, "/home/deploy"));
    var online = o;
    online.wait_ip = true;
    try std.testing.expect(std.mem.indexOf(u8, try render(a, .systemd, online), "Wants=network-online.target\nAfter=network-online.target\n") != null);
    const rm = try commands(a, .systemd, false, o, "/etc/systemd/system/rtz-deploy.service");
    try std.testing.expectEqualStrings("systemctl stop rtz-deploy", rm[0]);
    try std.testing.expectEqualStrings("rm /etc/systemd/system/rtz-deploy.service", rm[2]);
}

test "launchd plist escapes paths and uses the service name as label" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o: Options = .{ .user = "me", .home = "/Users/me/R&D/.rtz", .rtz = "/opt/rtz", .path_env = "/usr/bin", .service_name = try defaultServiceName(a, .launchd, "me") };
    const plist = try render(a, .launchd, o);
    try std.testing.expect(std.mem.indexOf(u8, plist, "<key>Label</key>\n    <string>rtz.me</string>") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "<string>/Users/me/R&amp;D/.rtz</string>") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "<string>/opt/rtz</string>\n      <string>resurrect</string>") != null);
    try std.testing.expectEqualStrings("/Users/me/Library/LaunchAgents/rtz.me.plist", try destination(a, .launchd, o, "/Users/me"));
}
