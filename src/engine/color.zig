//! Resolving color names and applying opacity modifiers.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Config = @import("config.zig").Config;
const numbers = @import("numbers.zig");

const Error = Allocator.Error;

const functions = [_][]const u8{
    "var(", "rgb(", "rgba(", "hsl(", "hsla(", "hwb(", "oklch(", "oklab(", "lab(", "lch(", "color(", "color-mix(", "light-dark(",
};

/// `#abc`, `rgb(...)`, `var(...)` and the like.
pub fn isLiteral(text: []const u8) bool {
    return isHex(text) or isFunction(text);
}

pub fn isFunction(text: []const u8) bool {
    for (functions) |name| if (std.ascii.startsWithIgnoreCase(text, name)) return true;
    return false;
}

/// `#rgb`, `#rgba`, `#rrggbb` or `#rrggbbaa`
pub fn isHex(text: []const u8) bool {
    const digits = std.mem.cutPrefix(u8, text, "#") orelse return false;
    for (digits) |c| if (!std.ascii.isHex(c)) return false;
    return digits.len == 3 or digits.len == 4 or digits.len == 6 or digits.len == 8;
}

/// The `/` that starts an opacity modifier. One inside parentheses, brackets
/// or quotes belongs to the color itself.
pub fn modifierSlash(value: []const u8) ?usize {
    var parentheses: usize = 0;
    var brackets: usize = 0;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < value.len) : (i += 1) {
        const c = value[i];
        if (c == '\\') {
            i += 1;
            continue;
        }
        if (quote != 0) {
            if (c == quote) quote = 0;
            continue;
        }
        switch (c) {
            '"', '\'' => quote = c,
            '(' => parentheses += 1,
            ')' => parentheses -|= 1,
            '[' => brackets += 1,
            ']' => brackets -|= 1,
            '/' => if (parentheses == 0 and brackets == 0) return i,
            else => {},
        }
    }
    return null;
}

pub const Opacity = union(enum) {
    fraction: f64,
    /// Known only to the browser: `var(--x)`, or `(--x)` for short.
    expression: []const u8,
};

/// `50` is a percentage; `[0.5]`, or `0.5` once the brackets are gone, is a
/// fraction. Null when it is out of range or not a number.
pub fn parseOpacity(text: []const u8, arbitrary: bool) ?Opacity {
    if (text.len >= 2 and text[0] == '[' and text[text.len - 1] == ']') return parseOpacity(text[1 .. text.len - 1], true);
    if (std.mem.startsWith(u8, text, "(--") and std.mem.endsWith(u8, text, ")")) return .{ .expression = text };
    if (arbitrary) {
        for ([_][]const u8{ "var(", "calc(" }) |function| {
            if (std.mem.startsWith(u8, text, function) and std.mem.endsWith(u8, text, ")")) return .{ .expression = text };
        }
    }
    const percentage = if (arbitrary) std.mem.cutSuffix(u8, text, "%") else null;
    const digits = percentage orelse text;
    if (!numbers.isDecimal(if (std.mem.startsWith(u8, digits, ".")) digits[1..] else digits)) return null;
    const number = std.fmt.parseFloat(f64, digits) catch return null;
    if (arbitrary and percentage == null) return if (number <= 1) .{ .fraction = number } else null;
    // Dividing by a hundred leaves traces of binary fractions behind.
    return if (number <= 100) .{ .fraction = @round(number * 10_000) / 1_000_000 } else null;
}

pub const Split = struct {
    name: []const u8,
    opacity: ?Opacity = null,
};

/// Separate a color from its opacity modifier. Null when the modifier is
/// present but invalid, in which case the class means nothing.
pub fn split(value: []const u8, modifier_arbitrary: bool) ?Split {
    const slash = modifierSlash(value) orelse return .{ .name = value };
    const opacity = parseOpacity(value[slash + 1 ..], modifier_arbitrary) orelse return null;
    return .{ .name = value[0..slash], .opacity = opacity };
}

pub fn applyOpacity(allocator: Allocator, color: []const u8, opacity: Opacity) Error![]const u8 {
    const bare = if (color.len >= 2 and color[0] == '[' and color[color.len - 1] == ']') color[1 .. color.len - 1] else color;
    if (std.mem.eql(u8, bare, "inherit") or std.mem.eql(u8, bare, "transparent")) return bare;

    const fraction = switch (opacity) {
        .fraction => |fraction| fraction,
        .expression => |text| return std.fmt.allocPrint(allocator, "color-mix(in srgb, {s} {s}{s}, transparent)", .{
            bare, if (text[0] == '(') "var" else "", text,
        }),
    };
    const alpha = try numbers.print(allocator, fraction);
    // The modifier replaces the alpha a color has.
    if (hexChannels(bare)) |rgb| {
        return std.fmt.allocPrint(allocator, "rgb({d} {d} {d} / {s})", .{ rgb[0], rgb[1], rgb[2], alpha });
    }
    if (channels(bare)) |found| {
        const name, const values = found;
        var out: std.ArrayList(u8) = .empty;
        try out.print(allocator, "{s}(", .{name});
        var it = std.mem.tokenizeAny(u8, values, &std.ascii.whitespace);
        while (it.next()) |value| try out.print(allocator, "{s} ", .{value});
        try out.print(allocator, "/ {s})", .{alpha});
        return out.items;
    }
    const percent = try numbers.print(allocator, @round(fraction * 10_000) / 100);
    return std.fmt.allocPrint(allocator, "color-mix(in srgb, {s} {s}%, transparent)", .{ bare, percent });
}

/// The name of a color function and what is in front of its alpha. Null for
/// the older notation with commas, which has no slash.
fn channels(text: []const u8) ?struct { []const u8, []const u8 } {
    const open = std.mem.findScalar(u8, text, '(') orelse return null;
    const name = text[0..open];
    for ([_][]const u8{ "rgb", "hsl", "hwb", "oklch", "oklab", "lch", "lab" }) |known| {
        if (std.ascii.eqlIgnoreCase(name, known)) break;
    } else return null;
    const body = std.mem.cutSuffix(u8, text[open + 1 ..], ")") orelse return null;
    if (std.mem.findAny(u8, body, "(),") != null) return null;
    const values, const alpha = std.mem.cutScalar(u8, body, '/') orelse .{ body, "" };
    if (std.mem.findScalar(u8, alpha, '/') != null) return null;
    return if (std.mem.trim(u8, values, " ").len > 0) .{ name, values } else null;
}

/// Red, green and blue of `#rgb`, `#rgba`, `#rrggbb` or `#rrggbbaa`.
fn hexChannels(color: []const u8) ?[3]u8 {
    if (!isHex(color)) return null;
    const hex = color[1..];
    var result: [3]u8 = undefined;
    switch (hex.len) {
        3, 4 => for (&result, hex[0..3]) |*channel, c| {
            channel.* = (std.fmt.charToDigit(c, 16) catch unreachable) * 17;
        },
        else => for (&result, 0..) |*channel, i| {
            channel.* = std.fmt.parseInt(u8, hex[i * 2 ..][0..2], 16) catch unreachable;
        },
    }
    return result;
}

/// `current`, `transparent` and `inherit`.
pub fn keyword(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "current")) return "currentColor";
    if (std.mem.eql(u8, name, "transparent")) return "transparent";
    if (std.mem.eql(u8, name, "inherit")) return "inherit";
    return null;
}

/// A theme color by its utility name, as a variable when its palette asks
/// for that.
pub fn fromTheme(allocator: Allocator, config: *const Config, name: []const u8) Error!?[]const u8 {
    const found = config.theme.color(name) orelse return null;
    if (!config.usesColorVariable(found.palette)) return found.value;
    return try std.fmt.allocPrint(allocator, "var(--color-{s}, {s})", .{ name, found.value });
}

/// Any color a utility accepts: a keyword, a theme color or a literal, with an
/// optional opacity modifier.
pub fn resolve(allocator: Allocator, config: *const Config, value: []const u8, modifier_arbitrary: bool) Error!?[]const u8 {
    const parts = split(value, modifier_arbitrary) orelse return null;
    const base = keyword(parts.name) orelse
        try fromTheme(allocator, config, parts.name) orelse
        (if (isLiteral(parts.name)) parts.name else return null);
    return if (parts.opacity) |opacity| try applyOpacity(allocator, base, opacity) else base;
}

test "opacity" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("rgb(255 0 0 / 0.5)", try applyOpacity(a, "#f00", .{ .fraction = 0.5 }));
    try std.testing.expectEqualStrings("oklch(50% 0.1 20 / 0.5)", try applyOpacity(a, "oklch(50% 0.1 20)", .{ .fraction = 0.5 }));
    try std.testing.expectEqualStrings("oklch(50% 0.1 20 / 0.5)", try applyOpacity(a, "oklch(50% 0.1 20 / 0.3)", .{ .fraction = 0.5 }));
    try std.testing.expectEqualStrings("rgb(1 2 3 / 0.5)", try applyOpacity(a, "rgb(1 2 3/0.5)", .{ .fraction = 0.5 }));
    try std.testing.expectEqualStrings("color-mix(in srgb, rgba(1,2,3,1) 50%, transparent)", try applyOpacity(a, "rgba(1,2,3,1)", .{ .fraction = 0.5 }));
    try std.testing.expectEqualStrings("color-mix(in srgb, plum 50%, transparent)", try applyOpacity(a, "plum", .{ .fraction = 0.5 }));
    try std.testing.expectEqualStrings("transparent", try applyOpacity(a, "transparent", .{ .fraction = 0.5 }));
    for ([_][]const u8{ "150", "-5", "50%", "5x", "", ".", "1e1" }) |text| try std.testing.expectEqual(null, parseOpacity(text, false));
    try std.testing.expectEqual(0.025, parseOpacity("2.5", false).?.fraction);
    try std.testing.expectEqual(0.005, parseOpacity(".5", false).?.fraction);
    try std.testing.expectEqual(0.07, parseOpacity("7", false).?.fraction);
    try std.testing.expectEqual(0.125, parseOpacity("[12.5%]", false).?.fraction);
    try std.testing.expectEqualStrings("color-mix(in srgb, #f00 var(--x), transparent)", try applyOpacity(a, "#f00", parseOpacity("(--x)", false).?));
    try std.testing.expectEqualStrings("color-mix(in srgb, #f00 var(--x), transparent)", try applyOpacity(a, "#f00", parseOpacity("[var(--x)]", false).?));
}

test isHex {
    for ([_][]const u8{ "#fff", "#FFF8", "#a1b2c3", "#a1b2c3d4" }) |text| try std.testing.expect(isHex(text));
    for ([_][]const u8{ "", "#", "#12", "#12345", "#ggg", "fff" }) |text| try std.testing.expect(!isHex(text));
}

test "only a top-level slash starts a modifier" {
    try std.testing.expectEqual(null, modifierSlash("rgb(0 0 0 / 0.5)"));
    try std.testing.expectEqual(7, modifierSlash("red-500/50").?);
}
