//! Display, positioning, flexbox and grid.

const std = @import("std");
const context = @import("context.zig");
const color = @import("../color.zig");
const numbers = @import("../numbers.zig");
const tables = @import("../data/tables.zig");
const Context = context.Context;
const Error = context.Error;
const StringMap = context.StringMap;

pub fn keywords(ctx: *Context) Error!bool {
    return ctx.emitStyle(tables.layout_utilities.get(ctx.class.base));
}

const displays = [_][]const u8{
    "block", "inline-block", "inline", "flex", "inline-flex", "grid", "inline-grid", "none", "contents", "flow-root", "list-item", "table",
};

pub fn display(ctx: *Context) Error!bool {
    const text = ctx.value() orelse {
        if (ctx.is("hidden")) return ctx.emit("display", "none");
        return context.oneOf(ctx.class.utility, &displays) and try ctx.emit("display", ctx.class.utility);
    };
    if (ctx.is("table")) {
        if (context.oneOf(text, &.{ "auto", "fixed" })) return ctx.emit("table-layout", text);
        const parts = [_][]const u8{ "cell", "row", "row-group", "column", "column-group", "header-group", "footer-group", "caption" };
        return context.oneOf(text, &parts) and try ctx.emitFormat("display", "table-{s}", .{text});
    }
    if (ctx.is("inline") and std.mem.eql(u8, text, "table")) return ctx.emit("display", "inline-table");
    if (ctx.is("flow") and std.mem.eql(u8, text, "root")) return ctx.emit("display", "flow-root");
    if (ctx.is("list") and std.mem.eql(u8, text, "item")) return ctx.emit("display", "list-item");
    return false;
}

pub fn position(ctx: *Context) Error!bool {
    const positions = [_][]const u8{ "static", "fixed", "absolute", "relative", "sticky" };
    return ctx.value() == null and context.oneOf(ctx.class.utility, &positions) and try ctx.emit("position", ctx.class.utility);
}

pub fn visibility(ctx: *Context) Error!bool {
    if (ctx.value() != null) return false;
    if (ctx.is("invisible")) return ctx.emit("visibility", "hidden");
    return (ctx.is("visible") or ctx.is("collapse")) and try ctx.emit("visibility", ctx.class.utility);
}

const inset_properties: std.StaticStringMap([]const []const u8) = .initComptime(.{
    .{ "inset", &.{ "top", "right", "bottom", "left" } },
    .{ "inset-x", &.{ "left", "right" } },
    .{ "inset-y", &.{ "top", "bottom" } },
    .{ "top", &.{"top"} },
    .{ "right", &.{"right"} },
    .{ "bottom", &.{"bottom"} },
    .{ "left", &.{"left"} },
    .{ "start", &.{"inset-inline-start"} },
    .{ "end", &.{"inset-inline-end"} },
    .{ "inset-s", &.{"inset-inline-start"} },
    .{ "inset-e", &.{"inset-inline-end"} },
    .{ "inset-bs", &.{"inset-block-start"} },
    .{ "inset-be", &.{"inset-block-end"} },
});
const inset_names: StringMap = .initComptime(.{ .{ "full", "100%" }, .{ "auto", "auto" } });

pub fn inset(ctx: *Context) Error!bool {
    const properties = inset_properties.get(ctx.class.utility) orelse return false;
    const text = ctx.value() orelse return false;
    if (ctx.class.arbitrary) return ctx.emitAll(properties, text);
    if (text[0] != '-') return ctx.emitAll(properties, try ctx.size(text, inset_names));
    const positive = try ctx.size(text[1..], inset_names) orelse return false;
    if (std.mem.eql(u8, positive, "auto")) return false;
    return ctx.emitAll(properties, try ctx.negate(positive));
}

pub fn zIndex(ctx: *Context) Error!bool {
    if (!ctx.is("z")) return false;
    const text = ctx.value() orelse return false;
    return (ctx.class.arbitrary or std.mem.eql(u8, text, "auto") or numbers.isSignedInteger(text)) and try ctx.emit("z-index", text);
}

pub fn aspectRatio(ctx: *Context) Error!bool {
    if (!ctx.is("aspect")) return false;
    const text = ctx.value() orelse return false;
    if (std.mem.eql(u8, text, "square")) return ctx.emit("aspect-ratio", "1 / 1");
    if (std.mem.eql(u8, text, "video")) return ctx.emit("aspect-ratio", "16 / 9");
    if (ctx.class.arbitrary or std.mem.eql(u8, text, "auto") or numbers.isDecimal(text)) return ctx.emit("aspect-ratio", text);
    const width, const height = std.mem.cutScalar(u8, text, '/') orelse return false;
    if (!numbers.isDecimal(width) or !numbers.isDecimal(height)) return false;
    return ctx.emitFormat("aspect-ratio", "{s} / {s}", .{ width, height });
}

pub fn overflow(ctx: *Context) Error!bool {
    if (!ctx.is("overflow") and !ctx.is("overflow-x") and !ctx.is("overflow-y")) return false;
    const text = ctx.value() orelse return false;
    return context.oneOf(text, &.{ "auto", "hidden", "clip", "visible", "scroll" }) and try ctx.emit(ctx.class.utility, text);
}

const contain_keywords = [_][]const u8{ "size", "inline-size", "layout", "paint", "style" };
const contain_composed = "var(--tc-contain-size, ) var(--tc-contain-inline-size, ) var(--tc-contain-layout, ) var(--tc-contain-paint, ) var(--tc-contain-style, )";

pub fn contain(ctx: *Context) Error!bool {
    if (!ctx.is("contain")) return false;
    const text = ctx.value() orelse return false;
    if (ctx.class.arbitrary or context.oneOf(text, &.{ "none", "content", "strict" })) return ctx.emit("contain", text);
    if (!context.oneOf(text, &contain_keywords)) return false;
    try ctx.put(try ctx.print("--tc-contain-{s}", .{text}), text);
    return ctx.emit("contain", contain_composed);
}

const column_widths: StringMap = .initComptime(.{
    .{ "3xs", "16rem" }, .{ "2xs", "18rem" }, .{ "xs", "20rem" },  .{ "sm", "24rem" },  .{ "md", "28rem" },
    .{ "lg", "32rem" },  .{ "xl", "36rem" },  .{ "2xl", "42rem" }, .{ "3xl", "48rem" }, .{ "4xl", "56rem" },
    .{ "5xl", "64rem" }, .{ "6xl", "72rem" }, .{ "7xl", "80rem" },
});

pub fn columns(ctx: *Context) Error!bool {
    const text = ctx.value() orelse return false;
    if (ctx.is("columns")) {
        if (std.mem.eql(u8, text, "auto") or numbers.isCount(text)) return ctx.emit("columns", text);
        return ctx.maybe("columns", column_widths.get(text) orelse ctx.theme.spacing.get(text) orelse ctx.arbitrary());
    }
    if (ctx.is("column-gap")) return ctx.maybe("column-gap", try ctx.spacing(text));
    if (ctx.is("column-rule")) {
        if (context.pixel_widths.get(text)) |width| return ctx.emit("column-rule-width", width);
        if (context.oneOf(text, &.{ "solid", "dashed", "dotted", "double", "hidden", "none" })) return ctx.emit("column-rule-style", text);
        return ctx.maybe("column-rule-color", try ctx.colorValue(text));
    }
    return false;
}

const basis_names: StringMap = .initComptime(.{
    .{ "full", "100%" }, .{ "auto", "auto" }, .{ "content", "content" }, .{ "min", "min-content" }, .{ "max", "max-content" }, .{ "fit", "fit-content" },
});

const flex_values: StringMap = .initComptime(.{
    .{ "flex-1", "1 1 0%" }, .{ "flex-auto", "1 1 auto" }, .{ "flex-initial", "0 1 auto" }, .{ "flex-none", "none" },
});

pub fn flex(ctx: *Context) Error!bool {
    if (flex_values.get(ctx.class.utility)) |shorthand| return ctx.emit("flex", shorthand);
    const text = ctx.value();
    if (ctx.is("flex-grow") or ctx.is("flex-shrink")) {
        const factor = text orelse "1";
        return (ctx.class.arbitrary or numbers.isDecimal(factor)) and try ctx.emit(ctx.class.utility, factor);
    }
    const present = text orelse return false;
    if (ctx.is("flex")) {
        if (ctx.class.arbitrary or numbers.isInteger(present)) return ctx.emit("flex", present);
        return ctx.maybe("flex", try numbers.fractionToPercent(ctx.arena, present));
    }
    if (ctx.is("grow") or ctx.is("shrink"))
        return (ctx.class.arbitrary or numbers.isDecimal(present)) and try ctx.emit(if (ctx.is("grow")) "flex-grow" else "flex-shrink", present);
    if (ctx.is("basis")) return ctx.maybe("flex-basis", try ctx.size(present, basis_names) orelse ctx.theme.containers.get(present));
    if (ctx.is("order")) {
        if (std.mem.eql(u8, present, "first")) return ctx.emit("order", "-9999");
        if (std.mem.eql(u8, present, "last")) return ctx.emit("order", "9999");
        if (std.mem.eql(u8, present, "none")) return ctx.emit("order", "0");
        return (ctx.class.arbitrary or numbers.isSignedInteger(present)) and try ctx.emit("order", present);
    }
    return false;
}

const justify_items: StringMap = .initComptime(.{
    .{ "start", "start" },             .{ "end", "end" },           .{ "center", "center" }, .{ "stretch", "stretch" }, .{ "normal", "normal" },
    .{ "center-safe", "safe center" }, .{ "end-safe", "safe end" },
});
const justify_self: StringMap = .initComptime(.{
    .{ "auto", "auto" },               .{ "start", "start" },       .{ "end", "end" }, .{ "center", "center" }, .{ "stretch", "stretch" },
    .{ "center-safe", "safe center" }, .{ "end-safe", "safe end" },
});

pub fn alignment(ctx: *Context) Error!bool {
    const text = ctx.value() orelse return false;
    if (ctx.is("justify")) {
        if (std.mem.cutPrefix(u8, text, "items-")) |rest| return ctx.maybe("justify-items", justify_items.get(rest));
        return ctx.maybe("justify-content", tables.justify_content.get(text) orelse ctx.arbitrary());
    }
    if (ctx.is("justify-items")) return ctx.maybe("justify-items", ctx.arbitrary());
    if (ctx.is("justify-self")) return ctx.maybe("justify-self", justify_self.get(text) orelse ctx.arbitrary());
    if (ctx.is("items")) return ctx.maybe("align-items", tables.align_items.get(text) orelse ctx.arbitrary());
    if (ctx.is("content")) return ctx.maybe("align-content", tables.align_content.get(text));
    if (ctx.is("self")) return ctx.maybe("align-self", tables.align_self.get(text) orelse ctx.arbitrary());
    if (ctx.is("place")) {
        inline for (.{ "content", "items", "self" }) |part| {
            if (std.mem.cutPrefix(u8, text, part ++ "-")) |rest| {
                if (tables.place_content.get(rest)) |hit| return ctx.emit("place-" ++ part, hit);
                return std.mem.eql(u8, part, "self") and std.mem.eql(u8, rest, "auto") and try ctx.emit("place-self", "auto");
            }
        }
    }
    return false;
}

pub fn gap(ctx: *Context) Error!bool {
    const property = if (ctx.is("gap")) "gap" else if (ctx.is("gap-x")) "column-gap" else if (ctx.is("gap-y")) "row-gap" else return false;
    return ctx.maybe(property, try ctx.spacing(ctx.value() orelse return false));
}

pub fn grid(ctx: *Context) Error!bool {
    const text = ctx.value() orelse return false;
    if (ctx.is("grid-flow")) return ctx.maybe("grid-auto-flow", tables.grid_flow.get(text));
    if (ctx.is("auto-cols")) return ctx.maybe("grid-auto-columns", tables.grid_auto.get(text) orelse ctx.arbitrary());
    if (ctx.is("auto-rows")) return ctx.maybe("grid-auto-rows", tables.grid_auto.get(text) orelse ctx.arbitrary());
    inline for (.{ .{ "grid-cols", "grid-template-columns" }, .{ "grid-rows", "grid-template-rows" } }) |track| {
        if (ctx.is(track[0])) {
            if (numbers.isCount(text)) return ctx.emitFormat(track[1], "repeat({s}, minmax(0, 1fr))", .{text});
            return (ctx.class.arbitrary or context.oneOf(text, &.{ "none", "subgrid" })) and try ctx.emit(track[1], text);
        }
    }
    inline for (.{ .{ "col", "grid-column" }, .{ "row", "grid-row" } }) |line| {
        if (ctx.is(line[0])) {
            if (std.mem.cutPrefix(u8, text, "span-")) |span| if (!ctx.class.arbitrary) return gridSpan(ctx, line[1], span);
            return isGridLine(ctx, text) and try ctx.emit(line[1], text);
        }
        if (ctx.is(line[0] ++ "-span")) return gridSpan(ctx, line[1], text);
        if (ctx.is(line[0] ++ "-start")) return isGridLine(ctx, text) and try ctx.emit(line[1] ++ "-start", text);
        if (ctx.is(line[0] ++ "-end")) return isGridLine(ctx, text) and try ctx.emit(line[1] ++ "-end", text);
    }
    return false;
}

fn isGridLine(ctx: *const Context, text: []const u8) bool {
    // There is no line 0.
    return ctx.class.arbitrary or std.mem.eql(u8, text, "auto") or numbers.isCount(std.mem.cutPrefix(u8, text, "-") orelse text);
}

fn gridSpan(ctx: *Context, property: []const u8, text: []const u8) Error!bool {
    if (std.mem.eql(u8, text, "full")) return ctx.emit(property, "1 / -1");
    if (std.mem.eql(u8, text, "auto")) return ctx.emit(property, "auto");
    return (ctx.class.arbitrary or numbers.isCount(text)) and try ctx.emitFormat(property, "span {s} / span {s}", .{ text, text });
}

const container_widths: StringMap = .initComptime(.{ .{ "full", "100%" }, .{ "prose", "65ch" }, .{ "3xl", "1920px" } });

pub fn container(ctx: *Context) Error!bool {
    if (ctx.is("container")) {
        const text = ctx.value() orelse "xl";
        const width = ctx.theme.screens.get(text) orelse container_widths.get(text) orelse ctx.arbitrary() orelse return false;
        try ctx.put("width", "100%");
        try ctx.put("margin-left", "auto");
        try ctx.put("margin-right", "auto");
        return ctx.emit("max-width", width);
    }
    const query = std.mem.cutPrefix(u8, ctx.class.base, "@container") orelse return false;
    if (query.len == 0) return ctx.emit("container-type", "inline-size");
    if (std.mem.eql(u8, query, "-normal")) return ctx.emit("container-type", "normal");
    const both = std.mem.cutPrefix(u8, query, "-size");
    const container_type = if (both != null) "size" else "inline-size";
    if (both) |rest| if (rest.len == 0) return ctx.emit("container-type", container_type);
    const name = std.mem.cutPrefix(u8, both orelse query, "/") orelse return false;
    if (name.len == 0) return false;
    try ctx.put("container-type", container_type);
    return ctx.emit("container-name", name);
}
