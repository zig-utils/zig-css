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

const functions: StringMap = .initComptime(.{
    .{ "scale", "scale" },            .{ "scale-x", "scaleX" },         .{ "scale-y", "scaleY" },         .{ "scale-z", "scaleZ" },
    .{ "rotate", "rotate" },          .{ "rotate-x", "rotateX" },       .{ "rotate-y", "rotateY" },       .{ "rotate-z", "rotateZ" },
    .{ "translate-x", "translateX" }, .{ "translate-y", "translateY" }, .{ "translate-z", "translateZ" }, .{ "skew-x", "skewX" },
    .{ "skew-y", "skewY" },
});
const translate_names: StringMap = .initComptime(.{ .{ "full", "100%" }, .{ "half", "50%" } });

pub fn transform(ctx: *Context) Error!bool {
    const function = functions.get(ctx.class.utility) orelse return false;
    const argument = switch (function[0]) {
        's' => if (function[1] == 'c') try scaleArgument(ctx) else try angleArgument(ctx),
        'r' => try angleArgument(ctx),
        else => try translateArgument(ctx),
    } orelse return false;
    return ctx.emitFormat("transform", "{s}({s})", .{ function, argument });
}

fn scaleArgument(ctx: *const Context) Error!?[]const u8 {
    const text = ctx.value() orelse return "1";
    if (ctx.class.arbitrary) return text;
    const percent = numbers.parseWhole(text) orelse return null;
    return try numbers.print(ctx.arena, percent / 100);
}

fn angleArgument(ctx: *const Context) Error!?[]const u8 {
    const text = ctx.value() orelse return null;
    if (ctx.class.arbitrary) return text;
    if (numbers.isSignedDecimal(text)) return try ctx.print("{s}deg", .{text});
    const magnitude = std.mem.cutPrefix(u8, text, "-") orelse text;
    return if (numbers.hasUnit(magnitude, &.{ "deg", "rad", "grad", "turn" })) text else null;
}

fn translateArgument(ctx: *const Context) Error!?[]const u8 {
    const text = ctx.value() orelse return null;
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
    if (ctx.class.arbitrary) return ctx.emit(property, text);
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
    return ctx.is("animate") and try ctx.maybe("animation", ctx.arbitrary());
}
