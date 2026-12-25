//! What the generator needs to know, already resolved.

const std = @import("std");
const Theme = @import("theme.zig").Theme;
const Rule = @import("rules/context.zig").Rule;

pub const DarkMode = enum {
    /// `.dark` on an ancestor.
    class,
    /// `prefers-color-scheme`.
    media,
};

pub const Fonts = struct {
    /// Google Fonts families, as in `Inter:wght@400;700`.
    google: []const []const u8 = &.{},
    display: []const u8 = "swap",
    /// Complete `@font-face` rules.
    faces: []const []const u8 = &.{},
};

/// Base styles by name.
pub const base_styles: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "tailwind", @embedFile("data/base/tailwind.css") },
    .{ "forms", @embedFile("data/base/forms.css") },
    .{ "select", @embedFile("data/base/select.css") },
    .{ "typography", @embedFile("data/base/typography.css") },
    .{ "minimal", @embedFile("data/base/minimal.css") },
    .{ "modern", @embedFile("data/base/modern.css") },
    .{ "normalize", @embedFile("data/base/normalize.css") },
    .{ "sanitize", @embedFile("data/base/sanitize.css") },
    .{ "meyer", @embedFile("data/base/meyer.css") },
});
pub const base_style_names = "tailwind, forms, select, typography, minimal, modern, normalize, sanitize, meyer";

pub const Config = struct {
    theme: Theme,
    dark_mode: DarkMode = .class,
    /// Class that switches to dark styles under the `class` strategy.
    dark_class: []const u8 = "dark",
    /// Class name to the utilities it stands for.
    shortcuts: std.array_hash_map.String([]const []const u8) = .empty,
    /// Rules of your own, tried before the built-in ones.
    rules: []const Rule = &.{},
    /// Classes never generated; `*` matches any run of characters.
    blocklist: []const []const u8 = &.{},
    /// Variants that are switched off.
    disabled_variants: []const []const u8 = &.{},
    /// Palettes emitted as `var(--color-name, value)`.
    color_variables: []const []const u8 = &.{},
    /// Emit customised colors as variables on `:root`.
    css_variables: bool = false,
    /// Cascade layers to declare; utilities are wrapped in one when set.
    layers: []const []const u8 = &.{},
    fonts: Fonts = .{},
    /// Base styles, each placed in the base layer.
    preflights: []const []const u8 = &.{base_styles.get("tailwind").?},

    pub fn variantEnabled(self: *const Config, variant: []const u8) bool {
        for (self.disabled_variants) |name| if (std.mem.eql(u8, name, variant)) return false;
        return true;
    }

    pub fn usesColorVariable(self: *const Config, palette: []const u8) bool {
        for (self.color_variables) |name| if (std.mem.eql(u8, name, palette)) return true;
        for (self.theme.mode_tokens) |token| if (std.mem.eql(u8, token.name, palette)) return true;
        return false;
    }
};

test "every base style is listed" {
    var names = std.mem.splitSequence(u8, base_style_names, ", ");
    var count: usize = 0;
    while (names.next()) |name| : (count += 1) try std.testing.expect(base_styles.has(name));
    try std.testing.expectEqual(base_styles.keys().len, count);
}
