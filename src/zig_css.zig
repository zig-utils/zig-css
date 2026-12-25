//! zig-css: utility classes to CSS, and tools to read and shorten CSS.
//!
//! `css` parses, minifies and formats stylesheets. `engine` turns class names
//! into CSS without touching the file system. `project` does what the command
//! line does: read a config, scan files and build a stylesheet.

const std = @import("std");

pub const css = @import("css/css.zig");
pub const engine = @import("engine/engine.zig");
pub const project = @import("project/project.zig");

pub const Config = engine.config.Config;
pub const Generator = engine.generator.Generator;
pub const Theme = engine.theme.Theme;

/// The CSS for `classes` with the default theme, owned by `gpa`. What is not a
/// utility is ignored.
pub fn generate(gpa: std.mem.Allocator, classes: []const []const u8) std.mem.Allocator.Error![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const config: Config = .{
        .theme = Theme.init(arena.allocator(), null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidTheme => unreachable, // nothing is overridden
        },
    };
    var generator: Generator = .init(gpa, &config);
    defer generator.deinit();
    for (classes) |class| _ = try generator.add(class);
    return generator.toCss(gpa, .{ .preflight = false });
}

test generate {
    const sheet = try generate(std.testing.allocator, &.{ "flex", "hover:flex", "nonsense" });
    defer std.testing.allocator.free(sheet);
    try std.testing.expectEqualStrings(
        \\.flex {
        \\  display: flex;
        \\}
        \\
        \\.hover\:flex:hover {
        \\  display: flex;
        \\}
        \\
    , sheet);
}

test {
    std.testing.refAllDecls(@This());
}
