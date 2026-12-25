//! Resolving color names and applying opacity modifiers.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Config = @import("config.zig").Config;
const numbers = @import("numbers.zig");

const Error = Allocator.Error;

const functions = [_][]const u8{
    "var(", "rgb(", "rgba(", "hsl(", "hsla(", "hwb(", "oklch(", "oklab(", "lab(", "lch(", "color(", "color-mix(",
};

/// `#abc`, `rgb(...)`, `var(...)` and the like.
pub fn isLiteral(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "#") or isFunction(text);
}

pub fn isFunction(text: []const u8) bool {
    for (functions) |name| if (std.mem.startsWith(u8, text, name)) return true;
    return false;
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
    const number = numbers.leadingFloat(text) orelse return null;
    if (arbitrary and !numbers.isPercentage(text)) return if (number >= 0 and number <= 1) .{ .fraction = number } else null;
    const percent = if (arbitrary) number else @trunc(number);
    return if (percent >= 0 and percent <= 100) .{ .fraction = percent / 100 } else null;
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
    if (hexChannels(bare)) |rgb| {
        return std.fmt.allocPrint(allocator, "rgb({d} {d} {d} / {s})", .{ rgb[0], rgb[1], rgb[2], alpha });
    }
    if (functionBody(bare, "rgb(")) |body| {
        if (integerChannels(body)) |rgb| {
            return std.fmt.allocPrint(allocator, "rgb({s} {s} {s} / {s})", .{ rgb[0], rgb[1], rgb[2], alpha });
        }
    }
    inline for (.{ "oklch", "hsl" }) |name| {
        if (functionBody(bare, name ++ "(")) |body| {
            // A color that already carries an alpha cannot take a second one.
            if (std.mem.findScalar(u8, body, '/') == null) {
                return std.fmt.allocPrint(allocator, name ++ "({s} / {s})", .{ body, alpha });
            }
        }
    }
    const percent = try numbers.print(allocator, @round(fraction * 10_000) / 100);
    return std.fmt.allocPrint(allocator, "color-mix(in srgb, {s} {s}%, transparent)", .{ bare, percent });
}

fn functionBody(color: []const u8, prefix: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, color, prefix) or !std.mem.endsWith(u8, color, ")")) return null;
    const body = color[prefix.len .. color.len - 1];
    if (body.len == 0 or std.mem.findAny(u8, body, "()") != null) return null;
    return body;
}

/// The three leading channels of `12 34 56`, when they are plain integers.
fn integerChannels(body: []const u8) ?[3][]const u8 {
    var it = std.mem.tokenizeScalar(u8, body, ' ');
    var result: [3][]const u8 = undefined;
    for (&result) |*channel| {
        channel.* = it.next() orelse return null;
        if (!numbers.isInteger(channel.*)) return null;
    }
    return result;
}

/// Red, green and blue of `#rgb`, `#rgba`, `#rrggbb` or `#rrggbbaa`.
fn hexChannels(color: []const u8) ?[3]u8 {
    if (color.len == 0 or color[0] != '#') return null;
    const hex = color[1..];
    for (hex) |c| if (!std.ascii.isHex(c)) return null;
    var result: [3]u8 = undefined;
    switch (hex.len) {
        3, 4 => for (&result, hex[0..3]) |*channel, c| {
            channel.* = (std.fmt.charToDigit(c, 16) catch unreachable) * 17;
        },
        6, 8 => for (&result, 0..) |*channel, i| {
            channel.* = std.fmt.parseInt(u8, hex[i * 2 ..][0..2], 16) catch unreachable;
        },
        else => return null,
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
        (if (std.mem.eql(u8, parts.name, "auto")) @as([]const u8, "auto") else null) orelse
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
    try std.testing.expectEqualStrings(
        "color-mix(in srgb, oklch(50% 0.1 20 / 0.3) 50%, transparent)",
        try applyOpacity(a, "oklch(50% 0.1 20 / 0.3)", .{ .fraction = 0.5 }),
    );
    try std.testing.expectEqualStrings("color-mix(in srgb, #xyz 50%, transparent)", try applyOpacity(a, "#xyz", .{ .fraction = 0.5 }));
    try std.testing.expectEqualStrings("transparent", try applyOpacity(a, "transparent", .{ .fraction = 0.5 }));
    try std.testing.expectEqual(null, parseOpacity("150", false));
    try std.testing.expectEqual(0.125, parseOpacity("[12.5%]", false).?.fraction);
    try std.testing.expectEqualStrings("color-mix(in srgb, #f00 var(--x), transparent)", try applyOpacity(a, "#f00", parseOpacity("(--x)", false).?));
    try std.testing.expectEqualStrings("color-mix(in srgb, #f00 var(--x), transparent)", try applyOpacity(a, "#f00", parseOpacity("[var(--x)]", false).?));
}

test "only a top-level slash starts a modifier" {
    try std.testing.expectEqual(null, modifierSlash("rgb(0 0 0 / 0.5)"));
    try std.testing.expectEqual(7, modifierSlash("red-500/50").?);
}
