//! Backgrounds, shadows, rings, outlines, filters, opacity and blending.

const std = @import("std");
const context = @import("context.zig");
const color = @import("../color.zig");
const numbers = @import("../numbers.zig");
const tables = @import("../data/tables.zig");
const splitTopLevel = @import("../parser.zig").splitTopLevel;
const Context = context.Context;
const Error = context.Error;
const StringMap = context.StringMap;

pub fn backgroundKeywords(ctx: *Context) Error!bool {
    if (ctx.is("bg-position") or ctx.is("bg-size"))
        return ctx.maybe(if (ctx.is("bg-size")) "background-size" else "background-position", ctx.arbitrary());
    return ctx.emitStyle(tables.background_utilities.get(ctx.class.base));
}

const boxes: StringMap = .initComptime(.{
    .{ "border", "border-box" }, .{ "padding", "padding-box" }, .{ "content", "content-box" }, .{ "text", "text" },
});

pub fn backgroundAttachmentAndClip(ctx: *Context) Error!bool {
    if (!ctx.is("bg") or ctx.class.arbitrary) return false;
    const text = ctx.value() orelse return false;
    if (context.oneOf(text, &.{ "fixed", "local", "scroll" })) return ctx.emit("background-attachment", text);
    return ctx.maybe("background-clip", boxes.get(std.mem.cutPrefix(u8, text, "clip-") orelse return false));
}

const no_shadow = "0 0 #0000";
/// Shadows, rings and their insets each own a variable, so they combine.
const shadow_layers = "var(--tc-inset-shadow, 0 0 #0000), var(--tc-inset-ring-shadow, 0 0 #0000), var(--tc-ring-offset-shadow, 0 0 #0000), var(--tc-ring-shadow, 0 0 #0000), var(--tc-shadow, 0 0 #0000)";

/// Whether `text` has several parts, as a shadow does and `rgb(1 2 3)` does not.
fn hasSpace(text: []const u8) bool {
    var depth: usize = 0;
    for (text) |c| switch (c) {
        '(' => depth += 1,
        ')' => depth -|= 1,
        else => if (depth == 0 and std.ascii.isWhitespace(c)) return true,
    };
    return false;
}

/// An opacity after a whole shadow in brackets, which has its own color.
fn hasStrayOpacity(ctx: *const Context) bool {
    const text = ctx.arbitrary() orelse return false;
    return hasSpace(text) and color.modifierSlash(text) != null;
}

pub fn boxShadow(ctx: *Context) Error!bool {
    if (!ctx.is("shadow")) return false;
    const text = ctx.value();
    if (hasStrayOpacity(ctx)) return false;
    const bracketed = if (ctx.arbitrary()) |value| (if (hasSpace(value) or std.mem.eql(u8, value, "none")) value else null) else null;
    if (bracketed orelse ctx.theme.box_shadow.get(text orelse "DEFAULT")) |shadow| {
        if (std.mem.eql(u8, shadow, "none")) try ctx.put("--tc-shadow", no_shadow) else try putShadow(ctx, shadow);
        return ctx.emit("box-shadow", shadow_layers);
    }
    const name = text orelse return false;
    const parts = color.split(name, ctx.class.modifier_arbitrary) orelse return false;
    if (parts.opacity) |alpha| if (!ctx.class.arbitrary) if (ctx.theme.box_shadow.get(parts.name)) |shadow| {
        if (std.mem.eql(u8, shadow, "none")) return false;
        try putShadow(ctx, try recolor(ctx, shadow, "", try color.applyOpacity(ctx.arena, "#000", alpha)));
        return ctx.emit("box-shadow", shadow_layers);
    };
    const base = try color.fromTheme(ctx.arena, ctx.config, parts.name) orelse
        (if (ctx.class.arbitrary) parts.name else color.keyword(parts.name) orelse return false);
    // Has to replace the shadow whose color it changes.
    ctx.style.rank = 1;
    try ctx.put("--tc-shadow-color", if (parts.opacity) |alpha| try color.applyOpacity(ctx.arena, base, alpha) else base);
    return ctx.emit("--tc-shadow", "var(--tc-shadow-colored)");
}

fn putShadow(ctx: *Context, shadow: []const u8) Error!void {
    try ctx.put("--tc-shadow", shadow);
    try ctx.put("--tc-shadow-colored", try recolor(ctx, shadow, "", "var(--tc-shadow-color)"));
}

/// The shadow with each of its colors replaced by `replacement`, or wrapped in
/// the variable called `variable` if it has one. A name or a variable is a color
/// when nothing else in the shadow is.
fn recolor(ctx: *const Context, shadow: []const u8, variable: []const u8, replacement: ?[]const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (try splitTopLevel(ctx.arena, shadow, ','), 0..) |layer, i| {
        if (i > 0) try out.append(ctx.arena, ',');
        const text = std.mem.trimStart(u8, layer, " ");
        try out.appendSlice(ctx.arena, layer[0 .. layer.len - text.len]);
        const parts = try splitTopLevel(ctx.arena, std.mem.trimEnd(u8, text, " "), ' ');
        if (parts.len < 2) {
            try out.appendSlice(ctx.arena, text);
            continue;
        }
        const at = for (parts, 0..) |part, n| {
            if (color.isLiteral(part) and !std.mem.startsWith(u8, part, "var(")) break n;
        } else last: {
            var n = parts.len;
            while (n > 0) if (!isGeometry(parts[n - 1])) break :last n - 1 else {
                n -= 1;
            };
            break :last parts.len;
        };
        for (parts, 0..) |part, n| {
            if (n > 0) try out.append(ctx.arena, ' ');
            if (n == at) try putColor(ctx, &out, part, variable, replacement) else try out.appendSlice(ctx.arena, part);
        }
        if (at < parts.len) continue;
        try out.append(ctx.arena, ' ');
        try putColor(ctx, &out, "currentcolor", variable, replacement);
    }
    return out.items;
}

fn putColor(ctx: *const Context, out: *std.ArrayList(u8), own: []const u8, variable: []const u8, replacement: ?[]const u8) Error!void {
    const found = replacement orelse own;
    if (variable.len > 0) try out.print(ctx.arena, "var({s}, {s})", .{ variable, found }) else try out.appendSlice(ctx.arena, found);
}

/// What a shadow has besides a color: `inset`, and lengths.
fn isGeometry(part: []const u8) bool {
    if (part.len == 0 or std.ascii.isDigit(part[0]) or std.mem.findScalar(u8, "-+.", part[0]) != null) return true;
    if (std.ascii.eqlIgnoreCase(part, "inset")) return true;
    for ([_][]const u8{ "calc(", "min(", "max(", "clamp(", "round(" }) |function| if (std.ascii.startsWithIgnoreCase(part, function)) return true;
    return false;
}

const inset_geometry: StringMap = .initComptime(.{
    .{ "2xs", "inset 0 1px" }, .{ "xs", "inset 0 1px 1px" }, .{ "sm", "inset 0 2px 4px" },
});

/// `inset-shadow-*` and `inset-ring-*`, which parse as `inset` unless bracketed.
pub fn insetShadow(ctx: *Context) Error!bool {
    const text = ctx.value() orelse return false;
    if (ctx.is("inset-shadow") and ctx.class.arbitrary) {
        if (hasStrayOpacity(ctx)) return false;
        if (!hasSpace(text)) if (try ctx.colorValue(text)) |found| return ctx.emit("--tc-inset-shadow-color", found);
        return insetShadowLayer(ctx, try arbitraryInsetShadow(ctx, text));
    }
    if (ctx.is("inset-ring") and ctx.class.arbitrary) {
        if (try ctx.colorValue(text)) |found| return ctx.emit("--tc-inset-ring-color", found);
        return !ctx.class.modified and try insetRingLayer(ctx, text);
    }
    if (!ctx.is("inset") or ctx.class.arbitrary) return false;
    if (std.mem.cutPrefix(u8, text, "shadow-")) |token| {
        const parts = color.split(token, false) orelse return false;
        if (inset_geometry.get(parts.name)) |geometry|
            return insetShadowLayer(ctx, try ctx.print("{s} var(--tc-inset-shadow-color, {s})", .{ geometry, try shade(ctx, parts, "rgb(0 0 0 / 0.05)") }));
        if (std.mem.eql(u8, token, "none")) return insetShadowLayer(ctx, "inset " ++ no_shadow);
        return ctx.maybe("--tc-inset-shadow-color", try ctx.colorValue(token));
    }
    if (std.mem.eql(u8, text, "ring")) return insetRingLayer(ctx, "1px");
    const token = std.mem.cutPrefix(u8, text, "ring-") orelse return false;
    if (numbers.isDecimal(token)) return insetRingLayer(ctx, try ctx.print("{s}px", .{token}));
    return ctx.maybe("--tc-inset-ring-color", try ctx.colorValue(token));
}

/// Black at the opacity asked for, or `usual`.
fn shade(ctx: *const Context, parts: color.Split, usual: []const u8) Error![]const u8 {
    return if (parts.opacity) |alpha| try color.applyOpacity(ctx.arena, "#000", alpha) else usual;
}

fn insetShadowLayer(ctx: *Context, shadow: []const u8) Error!bool {
    try ctx.put("--tc-inset-shadow", shadow);
    return ctx.emit("box-shadow", shadow_layers);
}

fn insetRingLayer(ctx: *Context, width: []const u8) Error!bool {
    try ctx.put("--tc-inset-ring-shadow", try ctx.print("inset 0 0 0 {s} var(--tc-inset-ring-color, currentcolor)", .{width}));
    return ctx.emit("box-shadow", shadow_layers);
}

/// Keep a trailing color overridable by `inset-shadow-<color>`.
fn arbitraryInsetShadow(ctx: *const Context, text: []const u8) Error![]const u8 {
    const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
    var depth: usize = 0;
    var last: ?usize = null;
    for (trimmed, 0..) |c, i| switch (c) {
        '(' => depth += 1,
        ')' => depth -|= 1,
        ' ' => if (depth == 0) {
            last = i;
        },
        else => {},
    };
    if (last) |at| {
        const tail = trimmed[at + 1 ..];
        if (!isLength(tail)) return ctx.print("inset {s} var(--tc-inset-shadow-color, {s})", .{ trimmed[0..at], tail });
    }
    return ctx.print("inset {s} var(--tc-inset-shadow-color, currentcolor)", .{text});
}

fn isLength(text: []const u8) bool {
    if (std.mem.startsWith(u8, text, "calc(") or std.mem.startsWith(u8, text, "var(")) return true;
    return numbers.leadingFloat(text) != null;
}

pub fn ring(ctx: *Context) Error!bool {
    const text = ctx.value();
    if (ctx.is("ring")) {
        const width = width: {
            const present = text orelse break :width "1px";
            if (std.mem.eql(u8, present, "inset")) return ctx.emit("--tc-ring-inset", "inset");
            if (try ctx.colorValue(present)) |found| return ctx.emit("--tc-ring-color", found);
            if (ctx.class.modified) return false;
            break :width try context.pixels(ctx, present) orelse return false;
        };
        try ctx.put("--tc-ring-offset-shadow", "var(--tc-ring-inset,) 0 0 0 var(--tc-ring-offset-width, 0px) var(--tc-ring-offset-color, #fff)");
        try ctx.put("--tc-ring-shadow", try ctx.print("var(--tc-ring-inset,) 0 0 0 calc({s} + var(--tc-ring-offset-width, 0px)) var(--tc-ring-color, currentcolor)", .{width}));
        return ctx.emit("box-shadow", shadow_layers);
    }
    const present = text orelse return false;
    if (ctx.is("ring-offset")) {
        if (try ctx.colorValue(present)) |found| return ctx.emit("--tc-ring-offset-color", found);
        return ctx.maybe("--tc-ring-offset-width", try context.pixels(ctx, present));
    }
    if (ctx.is("ring-opacity")) return ctx.maybe("--tc-ring-opacity", try opacityValue(ctx, present));
    if (ctx.is("border-opacity")) return ctx.maybe("--tc-border-opacity", try opacityValue(ctx, present));
    return false;
}

pub fn opacity(ctx: *Context) Error!bool {
    if (!ctx.is("opacity")) return false;
    return ctx.maybe("opacity", try opacityValue(ctx, ctx.value() orelse return false));
}

fn opacityValue(ctx: *const Context, text: []const u8) Error!?[]const u8 {
    if (ctx.class.arbitrary) return text;
    if (!numbers.isDecimal(text)) return null;
    const percent = numbers.leadingFloat(text).?;
    return if (percent <= 100) try numbers.print(ctx.arena, percent / 100) else null;
}

pub fn outline(ctx: *Context) Error!bool {
    if (ctx.is("outline-offset")) {
        return ctx.maybe("outline-offset", try context.signedPixels(ctx, ctx.value() orelse return false));
    }
    if (!ctx.is("outline")) return false;
    const text = ctx.value() orelse return ctx.emit("outline-width", "1px");
    if (context.oneOf(text, &.{ "none", "solid", "dashed", "dotted", "double" })) return ctx.emit("outline-style", text);
    if (std.mem.eql(u8, text, "hidden")) {
        try ctx.put("outline", "2px solid transparent");
        return ctx.emit("outline-offset", "2px");
    }
    if (try ctx.colorValue(text)) |found| return ctx.emit("outline-color", found);
    return ctx.maybe("outline-width", try context.pixels(ctx, text));
}

const text_shadows: StringMap = .initComptime(.{
    .{ "2xs", "0 1px 0" }, .{ "xs", "0 1px 1px" }, .{ "sm", "0 1px 2px" }, .{ "DEFAULT", "0 1px 3px" }, .{ "md", "0 4px 6px" }, .{ "lg", "0 10px 15px" }, .{ "xl", "0 20px 25px" },
});

pub fn textShadow(ctx: *Context) Error!bool {
    if (!ctx.is("text-shadow")) return false;
    const text = ctx.value() orelse "DEFAULT";
    if (std.mem.eql(u8, text, "none")) return ctx.emit("text-shadow", "none");
    if (!ctx.class.arbitrary) {
        const parts = color.split(text, false) orelse return false;
        if (text_shadows.get(parts.name)) |offsets|
            return ctx.emitFormat("text-shadow", "{s} var(--tc-text-shadow-color, {s})", .{ offsets, try shade(ctx, parts, "rgba(0, 0, 0, 0.05)") });
    }
    if (ctx.class.arbitrary and hasSpace(text)) return !hasStrayOpacity(ctx) and try ctx.emit("text-shadow", text);
    return ctx.maybe("--tc-text-shadow-color", try ctx.colorValue(text));
}

const blend_modes = [_][]const u8{
    "normal",     "multiply",   "screen",     "overlay",   "darken", "lighten",    "color-dodge", "color-burn",
    "hard-light", "soft-light", "difference", "exclusion", "hue",    "saturation", "color",       "luminosity",
};

pub fn blend(ctx: *Context) Error!bool {
    const property = if (ctx.is("mix-blend")) "mix-blend-mode" else if (ctx.is("bg-blend")) "background-blend-mode" else return false;
    const text = ctx.value() orelse return false;
    return context.oneOf(text, &blend_modes) and try ctx.emit(property, text);
}

const filter_composed = "var(--tc-blur, ) var(--tc-brightness, ) var(--tc-contrast, ) var(--tc-grayscale, ) var(--tc-hue-rotate, ) var(--tc-invert, ) var(--tc-saturate, ) var(--tc-sepia, ) var(--tc-drop-shadow, )";
const backdrop_composed = "var(--tc-backdrop-blur, ) var(--tc-backdrop-brightness, ) var(--tc-backdrop-contrast, ) var(--tc-backdrop-grayscale, ) var(--tc-backdrop-hue-rotate, ) var(--tc-backdrop-invert, ) var(--tc-backdrop-opacity, ) var(--tc-backdrop-saturate, ) var(--tc-backdrop-sepia, )";

const blur_sizes: StringMap = .initComptime(.{
    .{ "none", "0" },  .{ "sm", "4px" },  .{ "DEFAULT", "8px" }, .{ "md", "12px" },
    .{ "lg", "16px" }, .{ "xl", "24px" }, .{ "2xl", "40px" },    .{ "3xl", "64px" },
});

const drop_shadows: std.StaticStringMap([]const []const u8) = .initComptime(.{
    .{ "xs", &.{"0 1px 1px rgb(0 0 0 / 0.05)"} },
    .{ "sm", &.{"0 1px 2px rgb(0 0 0 / 0.15)"} },
    .{ "DEFAULT", &.{ "0 1px 2px rgb(0 0 0 / 0.1)", "0 1px 1px rgb(0 0 0 / 0.06)" } },
    .{ "md", &.{"0 3px 3px rgb(0 0 0 / 0.12)"} },
    .{ "lg", &.{"0 4px 4px rgb(0 0 0 / 0.15)"} },
    .{ "xl", &.{"0 9px 7px rgb(0 0 0 / 0.1)"} },
    .{ "2xl", &.{"0 25px 25px rgb(0 0 0 / 0.15)"} },
});

pub fn filter(ctx: *Context) Error!bool {
    const base = ctx.class.base;
    const plain = std.mem.eql(u8, base, "filter");
    if (plain or std.mem.eql(u8, base, "backdrop-filter") or (ctx.class.arbitrary and (ctx.is("filter") or ctx.is("backdrop-filter")))) {
        const backdrop = !plain and !ctx.is("filter");
        const text = ctx.arbitrary() orelse if (backdrop) backdrop_composed else filter_composed;
        if (backdrop) try ctx.put("-webkit-backdrop-filter", text);
        return ctx.emit(if (backdrop) "backdrop-filter" else "filter", text);
    }
    if (std.mem.cutPrefix(u8, ctx.class.utility, "backdrop-")) |function| {
        const result = try filterFunction(ctx, function, true) orelse return false;
        try ctx.put(try ctx.print("--tc-backdrop-{s}", .{function}), result);
        try ctx.put("-webkit-backdrop-filter", backdrop_composed);
        return ctx.emit("backdrop-filter", backdrop_composed);
    }
    if (ctx.is("drop-shadow")) {
        const text = ctx.value() orelse "DEFAULT";
        if (hasStrayOpacity(ctx)) return false;
        if (std.mem.eql(u8, text, "none")) return emitFilter(ctx, "drop-shadow", "drop-shadow(0 0 #0000)");
        if (!ctx.class.arbitrary) {
            const parts = color.split(text, false) orelse return false;
            if (drop_shadows.get(parts.name)) |shadows| {
                const replacement = if (parts.opacity) |alpha| try color.applyOpacity(ctx.arena, "#000", alpha) else null;
                var functions: std.ArrayList(u8) = .empty;
                for (shadows, 0..) |shadow, i| {
                    if (i > 0) try functions.append(ctx.arena, ' ');
                    try functions.print(ctx.arena, "drop-shadow({s})", .{try recolor(ctx, shadow, "--tc-drop-shadow-color", replacement)});
                }
                return emitFilter(ctx, "drop-shadow", functions.items);
            }
        }
        if (ctx.class.arbitrary and (hasSpace(text) or (!ctx.class.modified and ctx.kind(text) == .unknown)))
            return emitFilter(ctx, "drop-shadow", try ctx.print("drop-shadow({s})", .{text}));
        return ctx.maybe("--tc-drop-shadow-color", try ctx.colorValue(text));
    }
    return emitFilter(ctx, ctx.class.utility, try filterFunction(ctx, ctx.class.utility, false) orelse return false);
}

fn emitFilter(ctx: *Context, function: []const u8, text: []const u8) Error!bool {
    try ctx.put(try ctx.print("--tc-{s}", .{function}), text);
    return ctx.emit("filter", filter_composed);
}

fn filterFunction(ctx: *const Context, function: []const u8, backdrop: bool) Error!?[]const u8 {
    if (std.mem.eql(u8, function, "blur")) {
        const text = ctx.value() orelse "DEFAULT";
        const size = blur_sizes.get(text) orelse try context.pixels(ctx, text) orelse return null;
        return try ctx.print("blur({s})", .{size});
    }
    const text = ctx.value() orelse return null;
    if (std.mem.eql(u8, function, "hue-rotate")) {
        if (ctx.class.arbitrary) return try ctx.print("hue-rotate({s})", .{text});
        return if (numbers.isSignedDecimal(text)) try ctx.print("hue-rotate({s}deg)", .{text}) else null;
    }
    const known = context.oneOf(function, &.{ "brightness", "contrast", "grayscale", "invert", "saturate", "sepia" }) or
        (backdrop and std.mem.eql(u8, function, "opacity"));
    if (!known) return null;
    if (ctx.class.arbitrary) return try ctx.print("{s}({s})", .{ function, text });
    if (!numbers.isDecimal(text)) return null;
    return try ctx.print("{s}({s})", .{ function, try numbers.print(ctx.arena, numbers.leadingFloat(text).? / 100) });
}
