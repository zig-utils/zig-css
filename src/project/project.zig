//! Building the stylesheet of a project on disk.

const std = @import("std");

pub const builder = @import("builder.zig");
pub const glob = @import("glob.zig");
pub const scanner = @import("scanner.zig");
pub const settings = @import("settings.zig");
pub const watcher = @import("watcher.zig");

pub const Settings = settings.Settings;
pub const build = builder.build;

test {
    std.testing.refAllDecls(@This());
}
