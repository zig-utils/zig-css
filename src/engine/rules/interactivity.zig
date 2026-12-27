//! Pointer, scrolling, SVG, form and scrollbar utilities.

const std = @import("std");
const context = @import("context.zig");
const numbers = @import("../numbers.zig");
const tables = @import("../data/tables.zig");
const types = @import("../types.zig");
const Context = context.Context;
const Error = context.Error;

pub fn keywords(ctx: *Context) Error!bool {
    return ctx.emitStyle(tables.interactivity_utilities.get(ctx.class.base));
}

const arbitrary_properties: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "align", "vertical-align" },
    .{ "cursor", "cursor" },
    .{ "font-features", "font-feature-settings" },
    .{ "list", "list-style-type" },
    .{ "object", "object-position" },
    .{ "will-change", "will-change" },
});

/// Families of keywords that take any other value in brackets.
pub fn arbitraryKeywords(ctx: *Context) Error!bool {
    return ctx.maybe(arbitrary_properties.get(ctx.class.utility) orelse return false, ctx.arbitrary());
}

pub fn accentAndCaret(ctx: *Context) Error!bool {
    const property = if (ctx.is("accent")) "accent-color" else if (ctx.is("caret")) "caret-color" else return false;
    const text = ctx.value() orelse return false;
    if (std.mem.eql(u8, text, "auto")) return ctx.emit(property, "auto");
    return ctx.maybe(property, try ctx.colorValue(text));
}

const scroll_properties: std.StaticStringMap([]const []const u8) = .initComptime(.{
    .{ "scroll-m", &.{"scroll-margin"} },
    .{ "scroll-mx", &.{ "scroll-margin-left", "scroll-margin-right" } },
    .{ "scroll-my", &.{ "scroll-margin-top", "scroll-margin-bottom" } },
    .{ "scroll-mt", &.{"scroll-margin-top"} },
    .{ "scroll-mr", &.{"scroll-margin-right"} },
    .{ "scroll-mb", &.{"scroll-margin-bottom"} },
    .{ "scroll-ml", &.{"scroll-margin-left"} },
    .{ "scroll-p", &.{"scroll-padding"} },
    .{ "scroll-px", &.{ "scroll-padding-left", "scroll-padding-right" } },
    .{ "scroll-py", &.{ "scroll-padding-top", "scroll-padding-bottom" } },
    .{ "scroll-pt", &.{"scroll-padding-top"} },
    .{ "scroll-pr", &.{"scroll-padding-right"} },
    .{ "scroll-pb", &.{"scroll-padding-bottom"} },
    .{ "scroll-pl", &.{"scroll-padding-left"} },
    .{ "scroll-ms", &.{"scroll-margin-inline-start"} },
    .{ "scroll-me", &.{"scroll-margin-inline-end"} },
    .{ "scroll-mbs", &.{"scroll-margin-block-start"} },
    .{ "scroll-mbe", &.{"scroll-margin-block-end"} },
    .{ "scroll-ps", &.{"scroll-padding-inline-start"} },
    .{ "scroll-pe", &.{"scroll-padding-inline-end"} },
    .{ "scroll-pbs", &.{"scroll-padding-block-start"} },
    .{ "scroll-pbe", &.{"scroll-padding-block-end"} },
});

pub fn scrollSpacing(ctx: *Context) Error!bool {
    const properties = scroll_properties.get(ctx.class.utility) orelse return false;
    const text = ctx.value() orelse return false;
    if (ctx.class.arbitrary or text[0] != '-') return ctx.emitAll(properties, try ctx.spacing(text));
    // Only margins may be negative.
    if (ctx.class.utility["scroll-".len] != 'm') return false;
    return ctx.emitAll(properties, try ctx.negate(try ctx.spacing(text[1..]) orelse return false));
}

/// What fills a shape besides a color: a gradient or pattern, with a fallback.
fn isPaintSource(text: []const u8) bool {
    if (context.oneOf(text, &.{ "context-fill", "context-stroke" })) return true;
    const end = std.mem.findScalarLast(u8, text, ')') orelse return false;
    return std.mem.startsWith(u8, text, "url(") and (end + 1 == text.len or text[end + 1] == ' ');
}

pub fn svg(ctx: *Context) Error!bool {
    const text = ctx.value() orelse return false;
    if (ctx.is("fill") or ctx.is("stroke")) {
        if (std.mem.eql(u8, text, "none") or (ctx.class.arbitrary and isPaintSource(text))) return ctx.emit(ctx.class.utility, text);
        if (try ctx.colorValue(text)) |found| return ctx.emit(ctx.class.utility, found);
        return ctx.is("stroke") and !ctx.class.modified and (ctx.class.arbitrary or numbers.isDecimal(text)) and try ctx.emit("stroke-width", text);
    }
    if (ctx.is("stroke-dasharray"))
        return (ctx.class.arbitrary or numbers.isDecimal(text) or std.mem.eql(u8, text, "none")) and try ctx.emit("stroke-dasharray", text);
    if (ctx.is("stroke-dashoffset"))
        return (ctx.class.arbitrary or numbers.isSignedDecimal(text)) and try ctx.emit("stroke-dashoffset", text);
    return false;
}

pub fn scrollbar(ctx: *Context) Error!bool {
    const text = ctx.value() orelse return false;
    if (ctx.is("scrollbar")) return context.oneOf(text, &.{ "auto", "thin", "none" }) and try ctx.emit("scrollbar-width", text);
    const variable = if (ctx.is("scrollbar-thumb")) "--tc-scrollbar-thumb" else if (ctx.is("scrollbar-track")) "--tc-scrollbar-track" else return false;
    const found = try ctx.colorValue(text) orelse return false;
    if (std.mem.eql(u8, found, "inherit")) return false; // it cannot be one of two colors
    try ctx.put(variable, found);
    return ctx.emit("scrollbar-color", "var(--tc-scrollbar-thumb, currentColor) var(--tc-scrollbar-track, transparent)");
}

const input_styles = [_]types.Declaration{
    .{ .property = "appearance", .value = "none" },
    .{ .property = "background-color", .value = "#fff" },
    .{ .property = "border-color", .value = "#6b7280" },
    .{ .property = "border-width", .value = "1px" },
    .{ .property = "border-radius", .value = "0px" },
    .{ .property = "padding-top", .value = "0.5rem" },
    .{ .property = "padding-right", .value = "0.75rem" },
    .{ .property = "padding-bottom", .value = "0.5rem" },
    .{ .property = "padding-left", .value = "0.75rem" },
    .{ .property = "font-size", .value = "1rem" },
    .{ .property = "line-height", .value = "1.5rem" },
};

/// Two gradients rather than an SVG, so the arrow takes the text's color.
const select_caret = [_]types.Declaration{
    .{ .property = "background-image", .value = "linear-gradient(45deg, transparent 41%, currentColor 43% 57%, transparent 59%), linear-gradient(135deg, transparent 41%, currentColor 43% 57%, transparent 59%)" },
    .{ .property = "background-position", .value = "calc(100% - 1.25em) 50%, calc(100% - 0.875em) 50%" },
    .{ .property = "background-size", .value = "0.375em 0.375em" },
    .{ .property = "background-repeat", .value = "no-repeat" },
    .{ .property = "padding-right", .value = "2.25em" },
    .{ .property = "print-color-adjust", .value = "exact" },
};

const multiselect_reset = [_]types.Declaration{
    .{ .property = "background-image", .value = "initial" },
    .{ .property = "background-position", .value = "initial" },
    .{ .property = "background-repeat", .value = "unset" },
    .{ .property = "background-size", .value = "initial" },
    .{ .property = "print-color-adjust", .value = "unset" },
};

const toggle_styles = [_]types.Declaration{
    .{ .property = "appearance", .value = "none" },
    .{ .property = "padding", .value = "0" },
    .{ .property = "print-color-adjust", .value = "exact" },
    .{ .property = "display", .value = "inline-block" },
    .{ .property = "vertical-align", .value = "middle" },
    .{ .property = "background-origin", .value = "border-box" },
    .{ .property = "user-select", .value = "none" },
    .{ .property = "flex-shrink", .value = "0" },
    .{ .property = "height", .value = "1rem" },
    .{ .property = "width", .value = "1rem" },
    .{ .property = "color", .value = "#2563eb" },
    .{ .property = "background-color", .value = "#fff" },
    .{ .property = "border-color", .value = "#6b7280" },
    .{ .property = "border-width", .value = "1px" },
};

pub fn forms(ctx: *Context) Error!bool {
    if (!ctx.is("form")) return false;
    const Control = enum { input, textarea, select, multiselect, checkbox, radio };
    const control = std.meta.stringToEnum(Control, ctx.value() orelse return false) orelse return false;
    switch (control) {
        .input, .textarea => return ctx.emitStyle(&input_styles),
        .select => {
            _ = try ctx.emitStyle(&input_styles);
            return ctx.emitStyle(&select_caret);
        },
        .multiselect => {
            _ = try ctx.emitStyle(&input_styles);
            return ctx.emitStyle(&multiselect_reset);
        },
        .checkbox, .radio => {
            _ = try ctx.emitStyle(&toggle_styles);
            return ctx.emit("border-radius", if (control == .radio) "100%" else "0px");
        },
    }
}
