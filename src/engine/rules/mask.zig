//! Mask utilities. Linear, radial and conic masks each own a variable and are
//! intersected, so `mask-t-from-50% mask-radial-to-75%` combine.

const std = @import("std");
const context = @import("context.zig");
const color = @import("../color.zig");
const numbers = @import("../numbers.zig");
const Context = context.Context;
const Error = context.Error;
const StringMap = context.StringMap;

const Family = enum { linear, radial, conic };

/// A layer that hides nothing.
const opaque_layer = "linear-gradient(#fff, #fff)";
const composed = "var(--tc-mask-linear, " ++ opaque_layer ++ "), var(--tc-mask-radial, " ++ opaque_layer ++ "), var(--tc-mask-conic, " ++ opaque_layer ++ ")";
const edges = "var(--tc-mask-left, " ++ opaque_layer ++ "), var(--tc-mask-right, " ++ opaque_layer ++ "), var(--tc-mask-bottom, " ++ opaque_layer ++ "), var(--tc-mask-top, " ++ opaque_layer ++ ")";

fn stops(comptime name: []const u8) []const u8 {
    return "var(--tc-mask-" ++ name ++ "-from-color, black) var(--tc-mask-" ++ name ++ "-from-position, 0%), " ++
        "var(--tc-mask-" ++ name ++ "-to-color, transparent) var(--tc-mask-" ++ name ++ "-to-position, 100%)";
}

const linear_stops = "var(--tc-mask-linear-position, 0deg), " ++ stops("linear");
const radial_stops = "var(--tc-mask-radial-shape, ellipse) var(--tc-mask-radial-size, farthest-corner) at var(--tc-mask-radial-position, center), " ++ stops("radial");
const conic_stops = "from var(--tc-mask-conic-position, 0deg), " ++ stops("conic");

const edge_sides: std.StaticStringMap([]const []const u8) = .initComptime(.{
    .{ "t", &.{"top"} },  .{ "r", &.{"right"} },           .{ "b", &.{"bottom"} },
    .{ "l", &.{"left"} }, .{ "x", &.{ "right", "left" } }, .{ "y", &.{ "top", "bottom" } },
});

const positions: StringMap = .initComptime(.{
    .{ "center", "center" },       .{ "top", "top" },                 .{ "right", "right" },
    .{ "bottom", "bottom" },       .{ "left", "left" },               .{ "top-left", "top left" },
    .{ "top-right", "top right" }, .{ "bottom-left", "bottom left" }, .{ "bottom-right", "bottom right" },
});

/// The same corners, horizontal keyword first.
const preset_positions: StringMap = .initComptime(.{
    .{ "center", "center" },       .{ "top", "top" },                 .{ "right", "right" },
    .{ "bottom", "bottom" },       .{ "left", "left" },               .{ "top-left", "left top" },
    .{ "top-right", "right top" }, .{ "bottom-left", "left bottom" }, .{ "bottom-right", "right bottom" },
});

const boxes: StringMap = .initComptime(.{
    .{ "border", "border-box" }, .{ "padding", "padding-box" }, .{ "content", "content-box" },
    .{ "fill", "fill-box" },     .{ "stroke", "stroke-box" },   .{ "view", "view-box" },
});

pub fn masks(ctx: *Context) Error!bool {
    if (!std.mem.startsWith(u8, ctx.class.utility, "mask")) return false;
    if (ctx.is("mask-radial")) {
        const size = ctx.arbitrary() orelse return false;
        try compose(ctx);
        try ctx.put("--tc-mask-radial", "radial-gradient(var(--tc-mask-radial-stops, var(--tc-mask-radial-size, farthest-corner)))");
        return ctx.emit("--tc-mask-radial-size", size);
    }
    const text = ctx.value() orelse return false;
    if (ctx.class.arbitrary) if (std.mem.cutPrefix(u8, ctx.class.utility, "mask-")) |rest| {
        // `mask-t-from-[3px]` differs from `mask-t-from-4` only in its value.
        const complete = for ([_][]const u8{ "-from", "-to" }) |end| {
            if (std.mem.endsWith(u8, rest, end)) break true;
        } else std.mem.eql(u8, rest, "radial-at") or std.mem.findScalar(u8, rest, '-') == null;
        if (complete and try gradient(ctx, try ctx.print("{s}-{s}", .{ rest, text }))) return true;
        ctx.style = .{};
    };
    if (!ctx.is("mask")) return longhand(ctx, text);
    if (ctx.class.arbitrary) return ctx.emit("mask-image", text);
    return try gradient(ctx, text) or try preset(ctx, text);
}

fn compose(ctx: *Context) Error!void {
    try ctx.put("mask-image", composed);
    try ctx.put("mask-composite", "intersect");
}

fn gradient(ctx: *Context, text: []const u8) Error!bool {
    if (context.oneOf(text, &.{ "circle", "ellipse" })) return ctx.emit("--tc-mask-radial-shape", text);
    const negative = text[0] == '-';
    const body = if (negative) text[1..] else text;
    const name, const tail = std.mem.cutScalar(u8, body, '-') orelse return false;

    if (edge_sides.get(name)) |sides| {
        if (negative) return false;
        const stop = try Stop.parse(ctx, tail) orelse return false;
        try compose(ctx);
        try ctx.put("--tc-mask-linear", edges);
        for (sides) |side| {
            try ctx.put(try ctx.print("--tc-mask-{s}", .{side}), try ctx.print(
                "linear-gradient(to {0s}, var(--tc-mask-{0s}-from-color, black) var(--tc-mask-{0s}-from-position, 0%), var(--tc-mask-{0s}-to-color, transparent) var(--tc-mask-{0s}-to-position, 100%))",
                .{side},
            ));
            try stop.put(ctx, side);
        }
        return true;
    }

    const family = std.meta.stringToEnum(Family, name) orelse return false;
    if (family == .radial and !negative) {
        if (std.mem.cutPrefix(u8, tail, "at-")) |at| return ctx.maybe("--tc-mask-radial-position", positions.get(at) orelse ctx.arbitrary());
        if (context.oneOf(tail, &.{ "closest-side", "closest-corner", "farthest-side", "farthest-corner" }))
            return ctx.emit("--tc-mask-radial-size", tail);
    }
    const is_stop = std.mem.startsWith(u8, tail, "from-") or std.mem.startsWith(u8, tail, "to-");
    if (family != .radial and (numbers.isDecimal(tail) or (ctx.class.arbitrary and !is_stop))) {
        try compose(ctx);
        try ctx.put(try ctx.print("--tc-mask-{s}", .{name}), try ctx.print("{0s}-gradient(var(--tc-mask-{0s}-stops, var(--tc-mask-{0s}-position, 0deg)))", .{name}));
        const angle = if (ctx.class.arbitrary) tail else try ctx.print("calc(1deg * {s}{s})", .{ if (negative) "-" else "", tail });
        return ctx.emit(try ctx.print("--tc-mask-{s}-position", .{name}), angle);
    }
    if (negative) return false;
    const stop = try Stop.parse(ctx, tail) orelse return false;
    try compose(ctx);
    try ctx.put(try ctx.print("--tc-mask-{s}-stops", .{name}), switch (family) {
        .linear => linear_stops,
        .radial => radial_stops,
        .conic => conic_stops,
    });
    try ctx.put(try ctx.print("--tc-mask-{s}", .{name}), try ctx.print("{0s}-gradient(var(--tc-mask-{0s}-stops))", .{name}));
    try stop.put(ctx, name);
    return true;
}

/// `from-50%`, `to-red-500`, `from-4`.
const Stop = struct {
    end: []const u8,
    kind: []const u8,
    text: []const u8,

    fn parse(ctx: *const Context, tail: []const u8) Error!?Stop {
        const end, const token = std.mem.cutScalar(u8, tail, '-') orelse return null;
        if (!context.oneOf(end, &.{ "from", "to" }) or token.len == 0) return null;
        if (ctx.class.arbitrary) {
            const is_color = ctx.kind(token) == .color;
            return .{ .end = end, .kind = if (is_color) "color" else "position", .text = token };
        }
        if (numbers.isPercentage(token)) return .{ .end = end, .kind = "position", .text = token };
        if (numbers.isDecimal(token)) return .{ .end = end, .kind = "position", .text = (try ctx.spacing(token)).? };
        const found = try color.resolve(ctx.arena, ctx.config, token, false) orelse return null;
        return .{ .end = end, .kind = "color", .text = found };
    }

    fn put(self: Stop, ctx: *Context, name: []const u8) Error!void {
        try ctx.put(try ctx.print("--tc-mask-{s}-{s}-{s}", .{ name, self.end, self.kind }), self.text);
    }
};

fn preset(ctx: *Context, text: []const u8) Error!bool {
    if (std.mem.eql(u8, text, "none")) return ctx.emit("mask-image", "none");
    if (context.oneOf(text, &.{ "add", "subtract", "intersect", "exclude" })) return ctx.emit("mask-composite", text);
    if (context.oneOf(text, &.{ "alpha", "luminance" })) return ctx.emit("mask-mode", text);
    if (std.mem.eql(u8, text, "match")) return ctx.emit("mask-mode", "match-source");
    if (context.oneOf(text, &.{ "auto", "cover", "contain" })) return ctx.emit("mask-size", text);
    if (preset_positions.get(text)) |position| return ctx.emit("mask-position", position);
    if (context.oneOf(text, &.{ "repeat", "no-repeat" })) return ctx.emit("mask-repeat", text);
    return std.mem.eql(u8, text, "no-clip") and try ctx.emit("mask-clip", "no-clip");
}

/// `mask-<property>-<value>`.
fn longhand(ctx: *Context, text: []const u8) Error!bool {
    const Property = enum { clip, composite, image, mode, origin, position, repeat, size, type };
    const name = std.mem.cutPrefix(u8, ctx.class.utility, "mask-") orelse return false;
    const property = std.meta.stringToEnum(Property, name) orelse return false;
    const known: ?[]const u8 = switch (property) {
        .clip => boxes.get(text) orelse if (context.oneOf(text, &.{ "text", "no-clip" })) text else ctx.arbitrary(),
        .origin => boxes.get(text) orelse ctx.arbitrary(),
        .position => positions.get(text) orelse ctx.arbitrary(),
        .size => if (context.oneOf(text, &.{ "auto", "cover", "contain" })) text else ctx.arbitrary(),
        .composite => if (context.oneOf(text, &.{ "add", "subtract", "intersect", "exclude" })) text else null,
        .mode => if (context.oneOf(text, &.{ "alpha", "luminance", "match-source" })) text else null,
        .type => if (context.oneOf(text, &.{ "alpha", "luminance" })) text else null,
        .repeat => repeat: {
            if (!ctx.class.arbitrary and std.mem.eql(u8, text, "x")) break :repeat "repeat-x";
            if (!ctx.class.arbitrary and std.mem.eql(u8, text, "y")) break :repeat "repeat-y";
            const names = [_][]const u8{ "repeat", "no-repeat", "repeat-x", "repeat-y", "round", "space" };
            break :repeat if (context.oneOf(text, &names)) text else ctx.arbitrary();
        },
        .image => image: {
            if (std.mem.eql(u8, text, "none")) break :image "none";
            const value = ctx.arbitrary() orelse break :image null;
            const is_image = std.mem.startsWith(u8, value, "url(") or std.mem.find(u8, value, "gradient(") != null;
            break :image if (is_image) value else try ctx.print("url({s})", .{value});
        },
    };
    return ctx.maybe(ctx.class.utility, known);
}
