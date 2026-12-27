//! Color utilities and gradients.

const std = @import("std");
const context = @import("context.zig");
const color = @import("../color.zig");
const numbers = @import("../numbers.zig");
const splitTopLevel = @import("../parser.zig").splitTopLevel;
const Context = context.Context;
const Error = context.Error;
const StringMap = context.StringMap;

const color_properties: StringMap = .initComptime(.{
    .{ "bg", "background-color" }, .{ "text", "color" }, .{ "border", "border-color" },
});

const hinted_properties: std.StaticStringMap(StringMap) = .initComptime(.{
    .{ "bg", StringMap.initComptime(.{
        .{ "color", "background-color" },         .{ "image", "background-image" },
        .{ "url", "background-image" },           .{ "position", "background-position" },
        .{ "percentage", "background-position" }, .{ "length", "background-size" },
        .{ "size", "background-size" },           .{ "bg-size", "background-size" },
    }) },
    .{ "text", StringMap.initComptime(.{
        .{ "color", "color" },
        .{ "length", "font-size" },
        .{ "absolute-size", "font-size" },
        .{ "relative-size", "font-size" },
        .{ "family-name", "font-family" },
    }) },
    .{ "border", StringMap.initComptime(.{
        .{ "color", "border-color" }, .{ "length", "border-width" }, .{ "line-width", "border-width" },
    }) },
});

const image_functions = [_][]const u8{
    "url(",                       "linear-gradient(",           "radial-gradient(",          "conic-gradient(",
    "repeating-linear-gradient(", "repeating-radial-gradient(", "repeating-conic-gradient(", "image-set(",
    "-webkit-image-set(",         "cross-fade(",                "element(",                  "paint(",
};

/// `bg-*`, `text-*` and `border-*` colors.
pub fn colors(ctx: *Context) Error!bool {
    const property = color_properties.get(ctx.class.utility) orelse return false;
    const text = ctx.value() orelse return false;
    if (ctx.class.arbitrary) {
        // Only a color can have an opacity.
        const plain = !ctx.class.modified;
        if (ctx.class.type_hint) |hint| {
            const hinted = hinted_properties.get(ctx.class.utility).?;
            const named = hinted.get(hint) orelse return false;
            if (plain) return ctx.emit(named, text);
            if (!std.mem.eql(u8, hint, "color")) return false;
        } else {
            if (hasUnknownHint(text)) return false;
            if (ctx.is("border") and ctx.kind(text) == .measure) return plain and try ctx.emit("border-width", text);
            if (ctx.is("bg")) for (image_functions) |name| {
                if (std.ascii.startsWithIgnoreCase(text, name)) return plain and try ctx.emit("background-image", text);
            };
            const bare = if (plain) text else if (color.split(text, ctx.class.modifier_arbitrary)) |parts| parts.name else text;
            if (ctx.is("bg") and try isPosition(ctx, bare)) return plain and try ctx.emit("background-position", text);
        }
    }
    const parts = color.split(text, ctx.class.modifier_arbitrary) orelse return false;
    if (try color.fromTheme(ctx.arena, ctx.config, parts.name)) |found|
        return ctx.emit(property, if (parts.opacity) |opacity| try color.applyOpacity(ctx.arena, found, opacity) else found);
    if (color.keyword(parts.name)) |keyword| return ctx.emit(property, keyword);
    if (!ctx.class.arbitrary) return false;
    return ctx.emit(property, if (parts.opacity) |opacity| try color.applyOpacity(ctx.arena, parts.name, opacity) else parts.name);
}

/// `center`, `left 10px top` or `50%`: where a background goes, not its color.
fn isPosition(ctx: *const Context, text: []const u8) Error!bool {
    for (try splitTopLevel(ctx.arena, text, ' ')) |part| {
        if (part.len == 0) continue;
        if (std.ascii.startsWithIgnoreCase(part, "calc(")) {
            if (std.mem.findScalar(u8, part, ',') != null or part[part.len - 1] != ')') return false;
            continue;
        }
        const known = for ([_][]const u8{ "center", "top", "right", "bottom", "left" }) |side| {
            if (std.ascii.eqlIgnoreCase(part, side)) break true;
        } else false;
        if (!known and !isMeasure(part)) return false;
    }
    return true;
}

/// A number, with or without a unit.
fn isMeasure(part: []const u8) bool {
    const number = if (part[0] == '-' or part[0] == '+') part[1..] else part;
    const unit = std.mem.trimStart(u8, number, "0123456789.");
    if (unit.len == number.len) return false;
    if (std.mem.eql(u8, unit, "%")) return true;
    for (unit) |c| if (!std.ascii.isAlphabetic(c)) return false;
    return true;
}

/// `word:rest`, which is not a color.
fn hasUnknownHint(text: []const u8) bool {
    const colon = std.mem.findScalar(u8, text, ':') orelse return false;
    if (colon == 0 or !std.ascii.isAlphabetic(text[0])) return false;
    for (text[0..colon]) |c| if (!std.ascii.isAlphabetic(c) and c != '-') return false;
    return true;
}

pub fn placeholder(ctx: *Context) Error!bool {
    if (!ctx.is("placeholder")) return false;
    const text = ctx.value() orelse return false;
    ctx.style.pseudo_element = "::placeholder";
    return ctx.maybe("color", try ctx.colorValue(text));
}

pub fn gradientStops(ctx: *Context) Error!bool {
    const Stop = enum { from, via, to };
    const stop = std.meta.stringToEnum(Stop, ctx.class.utility) orelse return false;
    const text = ctx.value() orelse return false;
    if (stop == .via and std.mem.eql(u8, text, "none")) return ctx.emit("--tc-gradient-via", "initial");
    if (isStopPosition(ctx, text)) return ctx.emit(switch (stop) {
        .from => "--tc-gradient-from-position",
        .via => "--tc-gradient-via-position",
        .to => "--tc-gradient-to-position",
    }, text);
    const found = try stopColor(ctx, text) orelse return false;
    switch (stop) {
        .from => try ctx.put("--tc-gradient-from", found),
        // Brings its comma along, so that nothing is left of it when unset.
        .via => try ctx.put("--tc-gradient-via", try ctx.print("{s} var(--tc-gradient-via-position, ),", .{found})),
        .to => try ctx.put("--tc-gradient-to", found),
    }
    return ctx.emit("--tc-gradient-stops", "var(--tc-gradient-from, transparent) var(--tc-gradient-from-position, ), " ++
        "var(--tc-gradient-via, ) var(--tc-gradient-to, transparent) var(--tc-gradient-to-position, )");
}

fn isStopPosition(ctx: *const Context, text: []const u8) bool {
    if (!ctx.class.arbitrary) return numbers.isPercentage(text);
    if (ctx.class.type_hint) |hint| return context.oneOf(hint, &.{ "length", "percentage", "position" });
    return numbers.leadingFloat(text) != null or std.mem.startsWith(u8, text, "calc(");
}

fn stopColor(ctx: *const Context, text: []const u8) Error!?[]const u8 {
    const parts = color.split(text, ctx.class.modifier_arbitrary) orelse return null;
    const base = try color.fromTheme(ctx.arena, ctx.config, parts.name) orelse
        (if (ctx.class.arbitrary or color.isLiteral(parts.name)) parts.name else return null);
    return if (parts.opacity) |opacity| try color.applyOpacity(ctx.arena, base, opacity) else base;
}

const directions: StringMap = .initComptime(.{
    .{ "t", "to top" },    .{ "tr", "to top right" },   .{ "r", "to right" }, .{ "br", "to bottom right" },
    .{ "b", "to bottom" }, .{ "bl", "to bottom left" }, .{ "l", "to left" },  .{ "tl", "to top left" },
});

const color_spaces = [_][]const u8{
    "srgb",    "srgb-linear", "oklab",   "oklch",        "lab",     "lch", "hsl", "hwb", "xyz", "xyz-d50",
    "xyz-d65", "display-p3",  "a98-rgb", "prophoto-rgb", "rec2020",
};

fn interpolation(ctx: *const Context, modifier: []const u8) Error!?[]const u8 {
    if (context.oneOf(modifier, &color_spaces)) return try ctx.print("in {s}", .{modifier});
    if (context.oneOf(modifier, &.{ "shorter", "longer", "increasing", "decreasing" }))
        return try ctx.print("in oklch {s} hue", .{modifier});
    return null;
}

/// `bg-linear-[25deg,red,blue]` is a whole gradient, `bg-radial-[at_50%_75%]`
/// only where one starts.
fn arbitraryGradient(ctx: *Context, function: []const u8, text: []const u8) Error!bool {
    var depth: usize = 0;
    const whole = for (text) |c| switch (c) {
        '(' => depth += 1,
        ')' => depth -|= 1,
        ',' => if (depth == 0) break true,
        else => {},
    } else false;
    return ctx.emitFormat("background-image", "{s}({s}{s})", .{ function, text, if (whole) "" else ", var(--tc-gradient-stops)" });
}

/// `bg-linear-45`, `bg-gradient-to-r/oklch`, `bg-radial/srgb`, `bg-conic-90`.
pub fn gradients(ctx: *Context) Error!bool {
    const text = ctx.value() orelse return false;
    if (ctx.is("bg-linear") or ctx.is("bg-gradient")) {
        if (std.mem.cutPrefix(u8, text, "to-")) |direction|
            return ctx.emitFormat("background-image", "linear-gradient({s}, var(--tc-gradient-stops))", .{directions.get(direction) orelse return false});
        if (ctx.class.arbitrary) return arbitraryGradient(ctx, "linear-gradient", text);
        if (!numbers.isSignedDecimal(text)) return false;
        return ctx.emitFormat("background-image", "linear-gradient({s}deg, var(--tc-gradient-stops))", .{text});
    }
    if (ctx.class.arbitrary) {
        if (ctx.is("bg-radial")) return arbitraryGradient(ctx, "radial-gradient", text);
        if (ctx.is("bg-conic")) return arbitraryGradient(ctx, "conic-gradient", text);
    }
    if (!ctx.is("bg") or ctx.class.arbitrary or std.mem.findScalar(u8, text, '(') != null) return false;

    const slash = std.mem.findScalarLast(u8, text, '/');
    const token = text[0 .. slash orelse text.len];
    const space = if (slash) |at| try interpolation(ctx, text[at + 1 ..]) orelse return false else null;
    const negative = std.mem.startsWith(u8, token, "-");
    const body = if (negative) token[1..] else token;
    const sign = if (negative) "-" else "";

    var function: []const u8 = "linear-gradient";
    var position: ?[]const u8 = null;
    if (std.mem.eql(u8, body, "conic")) {
        function = "conic-gradient";
    } else if (std.mem.eql(u8, body, "radial")) {
        function = "radial-gradient";
    } else if (std.mem.cutPrefix(u8, body, "conic-")) |angle| {
        if (!numbers.isDecimal(angle)) return false;
        function = "conic-gradient";
        position = try ctx.print("from {s}{s}deg", .{ sign, angle });
    } else if (std.mem.cutPrefix(u8, body, "linear-") orelse std.mem.cutPrefix(u8, body, "gradient-")) |rest| {
        if (std.mem.cutPrefix(u8, rest, "to-")) |direction| {
            position = directions.get(direction) orelse return false;
        } else {
            if (!numbers.isDecimal(rest)) return false;
            position = try ctx.print("{s}{s}deg", .{ sign, rest });
        }
    } else return false;

    if (position) |start| {
        if (space) |in| return ctx.emitFormat("background-image", "{s}({s} {s}, var(--tc-gradient-stops))", .{ function, start, in });
        return ctx.emitFormat("background-image", "{s}({s}, var(--tc-gradient-stops))", .{ function, start });
    }
    if (space) |in| return ctx.emitFormat("background-image", "{s}({s}, var(--tc-gradient-stops))", .{ function, in });
    return ctx.emitFormat("background-image", "{s}(var(--tc-gradient-stops))", .{function});
}
