//! Spacing, sizing, borders and corners.

const std = @import("std");
const context = @import("context.zig");
const color = @import("../color.zig");
const numbers = @import("../numbers.zig");
const tables = @import("../data/tables.zig");
const Context = context.Context;
const Error = context.Error;
const StringMap = context.StringMap;

const PropertyMap = std.StaticStringMap([]const []const u8);

const spacing_properties: PropertyMap = .initComptime(.{
    .{ "p", &.{"padding"} },
    .{ "px", &.{ "padding-left", "padding-right" } },
    .{ "py", &.{ "padding-top", "padding-bottom" } },
    .{ "pt", &.{"padding-top"} },
    .{ "pr", &.{"padding-right"} },
    .{ "pb", &.{"padding-bottom"} },
    .{ "pl", &.{"padding-left"} },
    .{ "ps", &.{"padding-inline-start"} },
    .{ "pe", &.{"padding-inline-end"} },
    .{ "m", &.{"margin"} },
    .{ "mx", &.{ "margin-left", "margin-right" } },
    .{ "my", &.{ "margin-top", "margin-bottom" } },
    .{ "mt", &.{"margin-top"} },
    .{ "mr", &.{"margin-right"} },
    .{ "mb", &.{"margin-bottom"} },
    .{ "ml", &.{"margin-left"} },
    .{ "ms", &.{"margin-inline-start"} },
    .{ "me", &.{"margin-inline-end"} },
});

pub fn spacing(ctx: *Context) Error!bool {
    const properties = spacing_properties.get(ctx.class.utility) orelse return false;
    const text = ctx.value() orelse return false;
    const is_margin = ctx.class.utility[0] == 'm';
    if (std.mem.eql(u8, text, "auto")) return is_margin and try ctx.emitAll(properties, "auto");
    if (text[0] != '-') return ctx.emitAll(properties, try ctx.spacing(text));
    // Padding cannot be negative.
    if (!is_margin) return false;
    const positive = try ctx.spacing(text[1..]) orelse return false;
    return ctx.emitAll(properties, try ctx.negate(positive));
}

const content_sizes = .{
    .{ "full", "100%" },       .{ "auto", "auto" },       .{ "min", "min-content" },
    .{ "max", "max-content" }, .{ "fit", "fit-content" },
};
const width_sizes: StringMap = .initComptime(content_sizes ++ .{
    .{ "screen", "100vw" }, .{ "svw", "100svw" }, .{ "lvw", "100lvw" }, .{ "dvw", "100dvw" },
});
const height_sizes: StringMap = .initComptime(content_sizes ++ .{
    .{ "screen", "100vh" }, .{ "svh", "100svh" }, .{ "lvh", "100lvh" }, .{ "dvh", "100dvh" },
});
const both_sizes: StringMap = .initComptime(content_sizes);

pub fn sizing(ctx: *Context) Error!bool {
    const text = ctx.value() orelse return false;
    // `w-[1/2]` is the fraction, not an invalid length.
    const fraction = if (ctx.class.arbitrary) try numbers.fractionToPercent(ctx.arena, text) else null;
    if (ctx.is("w")) return ctx.maybe("width", fraction orelse try ctx.size(text, width_sizes));
    if (ctx.is("h")) return ctx.maybe("height", fraction orelse try ctx.size(text, height_sizes));
    if (ctx.is("size")) return ctx.emitAll(&.{ "width", "height" }, try ctx.size(text, both_sizes));
    return false;
}

pub fn minMaxSizing(ctx: *Context) Error!bool {
    const text = ctx.value() orelse return false;
    const screen_height = std.mem.eql(u8, text, "screen");
    if (ctx.is("min-w")) return ctx.maybe("min-width", try ctx.size(text, tables.min_max_sizes));
    if (ctx.is("max-w")) {
        if (std.mem.eql(u8, text, "prose")) return ctx.emit("max-width", "65ch");
        return ctx.maybe("max-width", try ctx.size(text, tables.min_max_sizes));
    }
    if (ctx.is("min-h")) return ctx.maybe("min-height", if (screen_height) "100vh" else try ctx.size(text, tables.min_max_sizes));
    if (ctx.is("max-h")) return ctx.maybe("max-height", if (screen_height) "100vh" else try ctx.size(text, tables.min_max_sizes));
    return false;
}

/// `space-*` and `divide-*` style every child but the first.
const between_children = "> :not([hidden]) ~ :not([hidden])";

pub fn space(ctx: *Context) Error!bool {
    const text = ctx.value() orelse return false;
    const horizontal = ctx.is("space-x");
    if (!horizontal and !ctx.is("space-y")) return false;
    ctx.style.child_selector = between_children;
    const reverse = if (horizontal) "--tc-space-x-reverse" else "--tc-space-y-reverse";
    if (std.mem.eql(u8, text, "reverse")) return ctx.emit(reverse, "1");

    const negative = !ctx.class.arbitrary and text[0] == '-';
    const positive = try ctx.spacing(if (negative) text[1..] else text) orelse return false;
    const gap = if (negative) try ctx.negate(positive) else positive;
    try ctx.put(reverse, "0");
    if (horizontal) {
        try ctx.put("margin-right", try ctx.print("calc({s} * var({s}))", .{ gap, reverse }));
        try ctx.put("margin-left", try ctx.print("calc({s} * calc(1 - var({s})))", .{ gap, reverse }));
    } else {
        try ctx.put("margin-top", try ctx.print("calc({s} * calc(1 - var({s})))", .{ gap, reverse }));
        try ctx.put("margin-bottom", try ctx.print("calc({s} * var({s}))", .{ gap, reverse }));
    }
    return true;
}

pub fn divide(ctx: *Context) Error!bool {
    ctx.style.child_selector = between_children;
    if (ctx.is("divide")) {
        const text = ctx.value() orelse return false;
        if (context.oneOf(text, &.{ "solid", "dashed", "dotted", "double", "none" })) return ctx.emit("border-style", text);
        if (std.mem.eql(u8, text, "auto")) return false;
        return ctx.maybe("border-color", try ctx.colorValue(text));
    }
    const horizontal = ctx.is("divide-x");
    if (!horizontal and !ctx.is("divide-y")) return false;
    const reverse = if (horizontal) "--tc-divide-x-reverse" else "--tc-divide-y-reverse";
    const raw = ctx.value();
    if (raw) |text| if (std.mem.eql(u8, text, "reverse")) return ctx.emit(reverse, "1");

    const width = if (raw) |text| try dividerWidth(ctx, text) orelse return false else "1px";
    try ctx.put(reverse, "0");
    if (horizontal) {
        try ctx.put("border-right-width", try ctx.print("calc({s} * var({s}))", .{ width, reverse }));
        try ctx.put("border-left-width", try ctx.print("calc({s} * calc(1 - var({s})))", .{ width, reverse }));
    } else {
        try ctx.put("border-top-width", try ctx.print("calc({s} * calc(1 - var({s})))", .{ width, reverse }));
        try ctx.put("border-bottom-width", try ctx.print("calc({s} * var({s}))", .{ width, reverse }));
    }
    return true;
}

fn dividerWidth(ctx: *const Context, text: []const u8) Error!?[]const u8 {
    if (std.mem.eql(u8, text, "0")) return "0";
    return context.pixels(ctx, text);
}

const border_styles = [_][]const u8{ "solid", "dashed", "dotted", "double", "hidden", "none" };

pub fn borderStyle(ctx: *Context) Error!bool {
    const text = ctx.value() orelse return false;
    return ctx.is("border") and context.oneOf(text, &border_styles) and try ctx.emit("border-style", text);
}

const border_widths: StringMap = .initComptime(.{ .{ "0", "0px" }, .{ "2", "2px" }, .{ "4", "4px" }, .{ "8", "8px" } });

const Side = struct { widths: []const []const u8, colors: []const []const u8 };

const border_sides: std.StaticStringMap(Side) = .initComptime(.{
    .{ "t", Side{ .widths = &.{"border-top-width"}, .colors = &.{"border-top-color"} } },
    .{ "r", Side{ .widths = &.{"border-right-width"}, .colors = &.{"border-right-color"} } },
    .{ "b", Side{ .widths = &.{"border-bottom-width"}, .colors = &.{"border-bottom-color"} } },
    .{ "l", Side{ .widths = &.{"border-left-width"}, .colors = &.{"border-left-color"} } },
    .{ "x", Side{ .widths = &.{ "border-left-width", "border-right-width" }, .colors = &.{ "border-left-color", "border-right-color" } } },
    .{ "y", Side{ .widths = &.{ "border-top-width", "border-bottom-width" }, .colors = &.{ "border-top-color", "border-bottom-color" } } },
    .{ "s", Side{ .widths = &.{"border-inline-start-width"}, .colors = &.{"border-inline-start-color"} } },
    .{ "e", Side{ .widths = &.{"border-inline-end-width"}, .colors = &.{"border-inline-end-color"} } },
});

pub fn borderWidth(ctx: *Context) Error!bool {
    if (!ctx.is("border")) return false;
    const text = ctx.value() orelse return ctx.emit("border-width", "1px");
    if (border_widths.get(text)) |width| return ctx.emit("border-width", width);
    const side = border_sides.get(text) orelse return false;
    return ctx.emitAll(side.widths, "1px");
}

pub fn borderSide(ctx: *Context) Error!bool {
    const name = std.mem.cutPrefix(u8, ctx.class.utility, "border-") orelse return false;
    const side = border_sides.get(name) orelse return false;
    const text = ctx.value() orelse return ctx.emitAll(side.widths, "1px");
    if (ctx.class.arbitrary) {
        const is_color = if (ctx.class.type_hint) |hint| std.mem.eql(u8, hint, "color") else isBorderColor(text);
        return ctx.emitAll(if (is_color) side.colors else side.widths, text);
    }
    if (border_widths.get(text)) |width| return ctx.emitAll(side.widths, width);
    if (std.mem.eql(u8, text, "auto")) return false;
    return ctx.emitAll(side.colors, try ctx.colorValue(text));
}

fn isBorderColor(text: []const u8) bool {
    if (std.mem.startsWith(u8, text, "var(")) return false;
    return color.isLiteral(text) or context.oneOf(text, &.{ "currentColor", "transparent", "inherit" });
}

pub fn borderSpacing(ctx: *Context) Error!bool {
    if (!std.mem.startsWith(u8, ctx.class.utility, "border-spacing")) return false;
    const text = ctx.value() orelse return false;
    const length = try ctx.spacing(text) orelse return false;
    if (ctx.is("border-spacing")) return ctx.emitFormat("border-spacing", "{s} {s}", .{ length, length });
    if (ctx.is("border-spacing-x")) return ctx.emitFormat("border-spacing", "{s} 0", .{length});
    if (ctx.is("border-spacing-y")) return ctx.emitFormat("border-spacing", "0 {s}", .{length});
    return false;
}

const corners: PropertyMap = .initComptime(.{
    .{ "t", &.{ "border-top-left-radius", "border-top-right-radius" } },
    .{ "r", &.{ "border-top-right-radius", "border-bottom-right-radius" } },
    .{ "b", &.{ "border-bottom-left-radius", "border-bottom-right-radius" } },
    .{ "l", &.{ "border-top-left-radius", "border-bottom-left-radius" } },
    .{ "tl", &.{"border-top-left-radius"} },
    .{ "tr", &.{"border-top-right-radius"} },
    .{ "bl", &.{"border-bottom-left-radius"} },
    .{ "br", &.{"border-bottom-right-radius"} },
    .{ "s", &.{ "border-start-start-radius", "border-end-start-radius" } },
    .{ "e", &.{ "border-start-end-radius", "border-end-end-radius" } },
    .{ "ss", &.{"border-start-start-radius"} },
    .{ "se", &.{"border-start-end-radius"} },
    .{ "es", &.{"border-end-start-radius"} },
    .{ "ee", &.{"border-end-end-radius"} },
});

pub fn borderRadius(ctx: *Context) Error!bool {
    const radii = &ctx.theme.border_radius;
    if (ctx.is("rounded")) {
        const text = ctx.value() orelse return ctx.maybe("border-radius", radii.get("DEFAULT"));
        if (ctx.class.arbitrary) return ctx.emit("border-radius", text);
        if (corners.get(text)) |properties| return ctx.emitAll(properties, radii.get("DEFAULT"));
        return ctx.maybe("border-radius", radii.get(text));
    }
    const corner = std.mem.cutPrefix(u8, ctx.class.utility, "rounded-") orelse return false;
    const properties = corners.get(corner) orelse return false;
    const text = ctx.value() orelse return ctx.emitAll(properties, radii.get("DEFAULT"));
    return ctx.emitAll(properties, radii.get(text) orelse ctx.arbitrary());
}
