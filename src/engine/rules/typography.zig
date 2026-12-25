//! Text and font utilities.

const std = @import("std");
const context = @import("context.zig");
const color = @import("../color.zig");
const numbers = @import("../numbers.zig");
const parser = @import("../parser.zig");
const tables = @import("../data/tables.zig");
const Context = context.Context;
const Error = context.Error;
const StringMap = context.StringMap;

pub fn keywords(ctx: *Context) Error!bool {
    return ctx.emitStyle(tables.typography_utilities.get(ctx.class.base));
}

const numeric_variables: StringMap = .initComptime(.{
    .{ "ordinal", "--tc-numeric-ordinal" },
    .{ "slashed-zero", "--tc-numeric-zero" },
    .{ "lining-nums", "--tc-numeric-figure" },
    .{ "oldstyle-nums", "--tc-numeric-figure" },
    .{ "proportional-nums", "--tc-numeric-spacing" },
    .{ "tabular-nums", "--tc-numeric-spacing" },
    .{ "diagonal-fractions", "--tc-numeric-fraction" },
    .{ "stacked-fractions", "--tc-numeric-fraction" },
});
const ligature_variables: StringMap = .initComptime(.{
    .{ "common-ligatures", "--tc-ligatures-common" },
    .{ "no-common-ligatures", "--tc-ligatures-common" },
    .{ "discretionary-ligatures", "--tc-ligatures-discretionary" },
    .{ "no-discretionary-ligatures", "--tc-ligatures-discretionary" },
    .{ "historical-ligatures", "--tc-ligatures-historical" },
    .{ "no-historical-ligatures", "--tc-ligatures-historical" },
    .{ "contextual", "--tc-ligatures-contextual" },
    .{ "no-contextual", "--tc-ligatures-contextual" },
});

/// Kinds of figures and of ligatures, which can be mixed.
pub fn fontVariants(ctx: *Context) Error!bool {
    const name = ctx.class.base;
    if (numeric_variables.get(name)) |variable| {
        try ctx.put(variable, name);
        return ctx.emit("font-variant-numeric", "var(--tc-numeric-ordinal, ) var(--tc-numeric-zero, ) var(--tc-numeric-figure, ) var(--tc-numeric-spacing, ) var(--tc-numeric-fraction, )");
    }
    try ctx.put(ligature_variables.get(name) orelse return false, name);
    return ctx.emit("font-variant-ligatures", "var(--tc-ligatures-common, ) var(--tc-ligatures-discretionary, ) var(--tc-ligatures-historical, ) var(--tc-ligatures-contextual, )");
}

const line_heights: StringMap = .initComptime(.{
    .{ "none", "1" },     .{ "tight", "1.25" },    .{ "snug", "1.375" },
    .{ "normal", "1.5" }, .{ "relaxed", "1.625" }, .{ "loose", "2" },
});

fn lineHeight(ctx: *const Context, text: []const u8) Error!?[]const u8 {
    return ctx.theme.line_height.get(text) orelse line_heights.get(text) orelse
        try numbers.spacingRem(ctx.arena, text);
}

/// `text-xl`, `text-xl/7`, `text-[13px]`, `text-[13px]/[20px]`.
pub fn fontSize(ctx: *Context) Error!bool {
    if (!ctx.is("text")) return false;
    var text = ctx.value() orelse return false;
    var height: ?[]const u8 = null;
    if (color.modifierSlash(text)) |slash| {
        const before = text[0..slash];
        const after = text[slash + 1 ..];
        if (after.len > 0 and (ctx.theme.font_size.contains(before) or ctx.class.arbitrary)) {
            text = before;
            const bare = try parser.unwrap(ctx.arena, after) orelse after;
            height = if (ctx.class.modifier_arbitrary) bare else try lineHeight(ctx, bare) orelse bare;
        }
    }
    if (ctx.class.arbitrary) {
        if (ctx.class.type_hint) |hint| {
            if (!context.oneOf(hint, &.{ "length", "absolute-size", "relative-size", "percentage", "number" })) return false;
        } else {
            if (std.mem.startsWith(u8, text, "var(--")) return false;
            if (ctx.kind(text) == .color) return false;
        }
        try ctx.put("font-size", text);
        if (height) |override| try ctx.put("line-height", override);
        return true;
    }
    const size = ctx.theme.font_size.get(text) orelse return false;
    try ctx.put("font-size", size.size);
    if (height orelse size.line_height) |line| try ctx.put("line-height", line);
    return true;
}

pub fn textAlign(ctx: *Context) Error!bool {
    const text = ctx.value() orelse return false;
    return ctx.is("text") and context.oneOf(text, &.{ "left", "center", "right", "justify" }) and try ctx.emit("text-align", text);
}

const weights: StringMap = .initComptime(.{
    .{ "thin", "100" },     .{ "extralight", "200" }, .{ "light", "300" },     .{ "normal", "400" }, .{ "medium", "500" },
    .{ "semibold", "600" }, .{ "bold", "700" },       .{ "extrabold", "800" }, .{ "black", "900" },
});

/// The words among weights, with those every property takes.
const weight_keywords: std.StaticStringMapWithEql(void, std.static_string_map.eqlAsciiIgnoreCase) = .initComptime(.{
    .{"normal"},  .{"bold"},  .{"bolder"}, .{"lighter"},      .{"inherit"},
    .{"initial"}, .{"unset"}, .{"revert"}, .{"revert-layer"},
});

/// A function, like `var()` or `calc()`, is taken for a weight.
fn isWeight(text: []const u8) bool {
    if (numbers.isDecimal(text) or weight_keywords.has(text)) return true;
    const name = text[0 .. std.mem.findScalar(u8, text, '(') orelse return false];
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    return name.len > 0;
}

pub fn font(ctx: *Context) Error!bool {
    const text = ctx.value() orelse return false;
    if (ctx.is("font-stretch")) {
        const known = context.oneOf(text, &.{
            "ultra-condensed", "extra-condensed", "condensed",      "semi-condensed", "normal",
            "semi-expanded",   "expanded",        "extra-expanded", "ultra-expanded",
        });
        return (known or ctx.class.arbitrary or numbers.isPercentage(text)) and try ctx.emit("font-stretch", text);
    }
    if (!ctx.is("font")) return false;
    if (ctx.theme.font_family.get(text)) |family|
        return ctx.emit("font-family", try std.mem.join(ctx.arena, ", ", family));
    if (ctx.class.arbitrary) {
        return ctx.emit(if (ctx.class.type_hint) |hint|
            (if (context.oneOf(hint, &.{ "family-name", "string" })) "font-family" else "font-weight")
        else if (isWeight(text))
            "font-weight"
        else if (std.ascii.isAlphabetic(text[0]) or text[0] == '"' or text[0] == '\'')
            "font-family"
        else
            return false, text);
    }
    return ctx.maybe("font-weight", weights.get(text));
}

const tracking: StringMap = .initComptime(.{
    .{ "tighter", "-0.05em" }, .{ "tight", "-0.025em" }, .{ "normal", "0em" },
    .{ "wide", "0.025em" },    .{ "wider", "0.05em" },   .{ "widest", "0.1em" },
});

pub fn letterSpacing(ctx: *Context) Error!bool {
    if (!ctx.is("tracking")) return false;
    const text = ctx.value() orelse return false;
    if (ctx.class.arbitrary) return ctx.emit("letter-spacing", text);
    if (text[0] == '-') {
        const positive = tracking.get(text[1..]) orelse return false;
        // Negating `tight` widens; a double minus would be invalid.
        return ctx.emit("letter-spacing", std.mem.cutPrefix(u8, positive, "-") orelse try ctx.negate(positive));
    }
    return ctx.maybe("letter-spacing", tracking.get(text));
}

pub fn leading(ctx: *Context) Error!bool {
    if (!ctx.is("leading")) return false;
    const text = ctx.value() orelse return false;
    if (ctx.class.arbitrary) return ctx.emit("line-height", text);
    return ctx.maybe("line-height", try lineHeight(ctx, text));
}

pub fn lineClamp(ctx: *Context) Error!bool {
    if (!ctx.is("line-clamp")) return false;
    const text = ctx.value() orelse return false;
    const none = std.mem.eql(u8, text, "none");
    if (!none and !ctx.class.arbitrary and !numbers.isCount(text)) return false;
    try ctx.put("overflow", if (none) "visible" else "hidden");
    try ctx.put("display", if (none) "block" else "-webkit-box");
    try ctx.put("-webkit-box-orient", if (none) "horizontal" else "vertical");
    try ctx.put("-webkit-line-clamp", text);
    return true;
}

pub fn lists(ctx: *Context) Error!bool {
    const text = ctx.value() orelse return false;
    if (ctx.is("list-image")) {
        if (ctx.class.arbitrary or std.mem.eql(u8, text, "none")) return ctx.emit("list-style-image", text);
        return ctx.emitFormat("list-style-image", "url({s})", .{text});
    }
    return ctx.is("list") and context.oneOf(text, &.{ "none", "disc", "decimal" }) and try ctx.emit("list-style-type", text);
}

pub fn decoration(ctx: *Context) Error!bool {
    const text = ctx.value() orelse return false;
    if (ctx.is("underline-offset")) {
        if (std.mem.eql(u8, text, "auto")) return ctx.emit("text-underline-offset", "auto");
        return ctx.maybe("text-underline-offset", try context.signedPixels(ctx, text));
    }
    if (!ctx.is("decoration")) return false;
    if (context.oneOf(text, &.{ "solid", "double", "dotted", "dashed", "wavy" })) return ctx.emit("text-decoration-style", text);
    if (context.oneOf(text, &.{ "auto", "from-font" })) return ctx.emit("text-decoration-thickness", text);
    if (context.pixel_widths.get(text)) |width| return ctx.emit("text-decoration-thickness", width);
    if (ctx.class.arbitrary) {
        if (color.modifierSlash(text) != null or ctx.kind(text) == .color) return ctx.maybe("text-decoration-color", try ctx.colorValue(text));
        return ctx.emit("text-decoration-thickness", text);
    }
    return ctx.maybe("text-decoration-color", try ctx.colorValue(text));
}

pub fn indent(ctx: *Context) Error!bool {
    if (!ctx.is("indent")) return false;
    const text = ctx.value() orelse return false;
    if (ctx.class.arbitrary) return ctx.emit("text-indent", text);
    if (text[0] == '-') {
        const positive = try ctx.spacing(text[1..]) orelse return false;
        return ctx.emit("text-indent", try ctx.negate(positive));
    }
    return ctx.maybe("text-indent", try ctx.spacing(text));
}

pub fn tabSize(ctx: *Context) Error!bool {
    if (!ctx.is("tab")) return false;
    const text = ctx.value() orelse return false;
    return (ctx.class.arbitrary or numbers.isInteger(text)) and try ctx.emit("tab-size", text);
}

pub fn emphasis(ctx: *Context) Error!bool {
    const text = ctx.value() orelse return false;
    if (ctx.is("text-emphasis-color")) return ctx.maybe("text-emphasis-color", try ctx.colorValue(text));
    if (!ctx.is("text-emphasis")) return false;
    const known = context.oneOf(text, &.{ "none", "filled", "open", "dot", "circle", "double-circle", "triangle", "sesame" });
    return (known or ctx.class.arbitrary) and try ctx.emit("text-emphasis", text);
}

pub fn wordSpacing(ctx: *Context) Error!bool {
    if (!ctx.is("word-spacing")) return false;
    const text = ctx.value() orelse return false;
    if (std.mem.eql(u8, text, "normal")) return ctx.emit("word-spacing", "normal");
    return ctx.maybe("word-spacing", tracking.get(text) orelse ctx.theme.spacing.get(text) orelse ctx.arbitrary());
}

/// `content-['x']`, `content-none` and `content-empty`.
pub fn content(ctx: *Context) Error!bool {
    if (!ctx.is("content")) return false;
    const text = ctx.value() orelse return false;
    if (std.mem.eql(u8, text, "empty")) return ctx.emit("content", "\"\"");
    const quoted = text[0] == '"' or text[0] == '\'';
    return (ctx.class.arbitrary or quoted or std.mem.eql(u8, text, "none")) and try ctx.emit("content", text);
}
