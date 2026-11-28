//! rtz's core, shared by the CLI (src/cli) and the Mac app (src/desktop):
//! the daemon and what it runs on, from config files to log rotation.
pub const app = @import("app.zig");
pub const config = @import("config.zig");
pub const daemon = @import("daemon.zig");
pub const logrotate = @import("logrotate.zig");
pub const modconf = @import("modconf.zig");
pub const paths = @import("paths.zig");
pub const startup = @import("startup.zig");
pub const sys = @import("sys.zig");
pub const timefmt = @import("timefmt.zig");
pub const watch = @import("watch.zig");
pub const yaml = @import("yaml.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
