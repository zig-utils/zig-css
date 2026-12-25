//! `i-<collection>-<name>`: any Iconify icon as a mask filled with the
//! current color.

const std = @import("std");
const context = @import("context.zig");
const Context = context.Context;
const Error = context.Error;

pub fn icon(ctx: *Context) Error!bool {
    const icons = ctx.icons orelse return false;
    const name = std.mem.cutPrefix(u8, ctx.class.base, "i-") orelse return false;
    const url = try icons.dataUrl(name) orelse return false;
    const mask = try ctx.print("{s} no-repeat", .{url});
    // Any size or color utility has to win.
    ctx.style.defaults = true;
    try ctx.put("display", "inline-block");
    try ctx.put("width", "1em");
    try ctx.put("height", "1em");
    try ctx.put("background-color", "currentColor");
    try ctx.put("-webkit-mask", mask);
    try ctx.put("mask", mask);
    try ctx.put("-webkit-mask-size", "100% 100%");
    try ctx.put("mask-size", "100% 100%");
    return ctx.emit("vertical-align", "-0.125em");
}
