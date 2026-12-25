//! Transforms, transitions and animations.

const std = @import("std");
const context = @import("context.zig");
const numbers = @import("../numbers.zig");
const tables = @import("../data/tables.zig");
const Context = context.Context;
const Error = context.Error;
const StringMap = context.StringMap;

pub fn keywords(ctx: *Context) Error!bool {
    return ctx.emitStyle(tables.transform_utilities.get(ctx.class.base));
}

const Transform = struct {
    kind: enum { translate, rotate, skew, scale },
    functions: []const []const u8,
    /// The variable each function goes into.
    variables: []const []const u8,
};

const transforms: std.StaticStringMap(Transform) = .initComptime(.{
    .{ "translate", Transform{ .kind = .translate, .functions = &.{ "translateX", "translateY" }, .variables = &.{ "--tc-translate-x", "--tc-translate-y" } } },
    .{ "translate-x", Transform{ .kind = .translate, .functions = &.{"translateX"}, .variables = &.{"--tc-translate-x"} } },
    .{ "translate-y", Transform{ .kind = .translate, .functions = &.{"translateY"}, .variables = &.{"--tc-translate-y"} } },
    .{ "translate-z", Transform{ .kind = .translate, .functions = &.{"translateZ"}, .variables = &.{"--tc-translate-z"} } },
    .{ "rotate", Transform{ .kind = .rotate, .functions = &.{"rotate"}, .variables = &.{"--tc-rotate"} } },
    .{ "rotate-x", Transform{ .kind = .rotate, .functions = &.{"rotateX"}, .variables = &.{"--tc-rotate-x"} } },
    .{ "rotate-y", Transform{ .kind = .rotate, .functions = &.{"rotateY"}, .variables = &.{"--tc-rotate-y"} } },
    .{ "rotate-z", Transform{ .kind = .rotate, .functions = &.{"rotateZ"}, .variables = &.{"--tc-rotate-z"} } },
    .{ "skew", Transform{ .kind = .skew, .functions = &.{ "skewX", "skewY" }, .variables = &.{ "--tc-skew-x", "--tc-skew-y" } } },
    .{ "skew-x", Transform{ .kind = .skew, .functions = &.{"skewX"}, .variables = &.{"--tc-skew-x"} } },
    .{ "skew-y", Transform{ .kind = .skew, .functions = &.{"skewY"}, .variables = &.{"--tc-skew-y"} } },
    .{ "scale", Transform{ .kind = .scale, .functions = &.{ "scaleX", "scaleY" }, .variables = &.{ "--tc-scale-x", "--tc-scale-y" } } },
    .{ "scale-x", Transform{ .kind = .scale, .functions = &.{"scaleX"}, .variables = &.{"--tc-scale-x"} } },
    .{ "scale-y", Transform{ .kind = .scale, .functions = &.{"scaleY"}, .variables = &.{"--tc-scale-y"} } },
    .{ "scale-z", Transform{ .kind = .scale, .functions = &.{"scaleZ"}, .variables = &.{"--tc-scale-z"} } },
});

/// Every transform owns a variable, so they combine whatever their order.
const transform_composed = "var(--tc-gpu, ) var(--tc-translate-x, ) var(--tc-translate-y, ) var(--tc-translate-z, ) " ++
    "var(--tc-rotate, ) var(--tc-rotate-x, ) var(--tc-rotate-y, ) var(--tc-rotate-z, ) var(--tc-skew-x, ) var(--tc-skew-y, ) " ++
    "var(--tc-scale-x, ) var(--tc-scale-y, ) var(--tc-scale-z, )";

const translate_names: StringMap = .initComptime(.{ .{ "full", "100%" }, .{ "half", "50%" } });

pub fn transform(ctx: *Context) Error!bool {
    if (ctx.is("transform")) {
        if (ctx.arbitrary()) |text| return ctx.emit("transform", text);
        if (ctx.value()) |text| {
            if (std.mem.eql(u8, text, "gpu")) try ctx.put("--tc-gpu", "translateZ(0)") else if (std.mem.eql(u8, text, "cpu")) try ctx.put("--tc-gpu", "initial") else return false;
        }
        return ctx.emit("transform", transform_composed);
    }
    const found = transforms.get(ctx.class.utility) orelse return false;
    const texts = if (ctx.value()) |text| pair(ctx, text) else null;
    for (found.functions, found.variables, 0..) |function, variable, i| {
        // An axis of its own takes everything in the brackets.
        const text = if (texts) |both| (if (found.functions.len == 1) ctx.value().? else both[i]) else null;
        const argument = switch (found.kind) {
            .translate => try translateArgument(ctx, text),
            .rotate, .skew => try angleArgument(ctx, text),
            .scale => try scaleArgument(ctx, text),
        } orelse return false;
        try ctx.put(variable, try ctx.print("{s}({s})", .{ function, argument }));
    }
    return ctx.emit("transform", transform_composed);
}

/// The two axes of `scale-[1.5,2]`; anything else counts for both.
fn pair(ctx: *const Context, text: []const u8) [2][]const u8 {
    var depth: usize = 0;
    if (ctx.class.arbitrary) for (text, 0..) |c, i| switch (c) {
        '(' => depth += 1,
        ')' => depth -|= 1,
        ',', ' ' => if (depth == 0) return .{ text[0..i], std.mem.trimStart(u8, text[i + 1 ..], ", ") },
        else => {},
    };
    return .{ text, text };
}

fn scaleArgument(ctx: *const Context, value: ?[]const u8) Error!?[]const u8 {
    const text = value orelse return "1";
    if (ctx.class.arbitrary) return text;
    const percent = numbers.parseWhole(text) orelse return null;
    return try numbers.print(ctx.arena, percent / 100);
}

fn angleArgument(ctx: *const Context, value: ?[]const u8) Error!?[]const u8 {
    const text = value orelse return null;
    if (ctx.class.arbitrary) return text;
    if (numbers.isSignedDecimal(text)) return try ctx.print("{s}deg", .{text});
    const magnitude = std.mem.cutPrefix(u8, text, "-") orelse text;
    return if (numbers.hasUnit(magnitude, &.{ "deg", "rad", "grad", "turn" })) text else null;
}

fn translateArgument(ctx: *const Context, value: ?[]const u8) Error!?[]const u8 {
    const text = value orelse return null;
    if (ctx.class.arbitrary) return try numbers.fractionToPercent(ctx.arena, text) orelse text;
    if (text[0] != '-') return ctx.size(text, translate_names);
    return try ctx.negate(try ctx.size(text[1..], translate_names) orelse return null);
}

pub fn origin(ctx: *Context) Error!bool {
    const property = if (ctx.is("origin")) "transform-origin" else if (ctx.is("perspective-origin")) "perspective-origin" else return false;
    const text = ctx.value() orelse return false;
    return ctx.maybe(property, tables.transform_origin.get(text) orelse ctx.arbitrary());
}

const perspectives: StringMap = .initComptime(.{
    .{ "none", "none" },      .{ "dramatic", "100px" }, .{ "near", "300px" }, .{ "normal", "500px" },
    .{ "midrange", "800px" }, .{ "distant", "1200px" },
});

pub fn perspective(ctx: *Context) Error!bool {
    if (!ctx.is("perspective")) return false;
    const text = ctx.value() orelse return false;
    if (perspectives.get(text)) |named| return ctx.emit("perspective", named);
    if (ctx.class.arbitrary or numbers.hasUnit(text, &.{ "px", "rem", "em" })) return ctx.emit("perspective", text);
    return numbers.isDecimal(text) and try ctx.emitFormat("perspective", "{s}px", .{text});
}

const time_properties: StringMap = .initComptime(.{
    .{ "duration", "transition-duration" },
    .{ "delay", "transition-delay" },
    .{ "animate-duration", "animation-duration" },
    .{ "animate-delay", "animation-delay" },
});

pub fn timing(ctx: *Context) Error!bool {
    const text = ctx.value() orelse return false;
    if (ctx.is("ease")) return ctx.maybe("transition-timing-function", ctx.arbitrary());
    if (ctx.is("transition")) return ctx.maybe("transition-property", ctx.arbitrary());
    if (ctx.is("animate-iteration")) {
        const known = std.mem.eql(u8, text, "infinite") or numbers.isDecimal(text);
        return (known or ctx.class.arbitrary) and try ctx.emit("animation-iteration-count", text);
    }
    const property = time_properties.get(ctx.class.utility) orelse return false;
    if (ctx.class.arbitrary or std.mem.eql(u8, text, "initial")) return ctx.emit(property, text);
    if (!numbers.isDecimal(text)) return false;
    if (std.mem.eql(u8, text, "0") and std.mem.startsWith(u8, property, "transition")) return ctx.emit(property, "0s");
    return ctx.emitFormat(property, "{s}ms", .{text});
}

/// Animations of the theme, which may replace the built-in ones.
pub fn themeAnimation(ctx: *Context) Error!bool {
    if (!ctx.is("animate") or ctx.class.arbitrary) return false;
    return ctx.maybe("animation", ctx.theme.animation.get(ctx.value() orelse return false));
}

pub fn animation(ctx: *Context) Error!bool {
    if (ctx.is("animate-ease")) return ctx.maybe("animation-timing-function", ctx.arbitrary());
    return ctx.is("animate") and try ctx.maybe("animation", ctx.arbitrary());
}
