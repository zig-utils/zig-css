//! What a rule is given, and the helpers rules are written with.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../types.zig");
const numbers = @import("../numbers.zig");
const color = @import("../color.zig");
const Config = @import("../config.zig").Config;
const Theme = @import("../theme.zig").Theme;
const Icons = @import("../icons.zig").Icons;

pub const StringMap = std.StaticStringMap([]const u8);
pub const Error = Allocator.Error;

/// Fills in the style and returns true when the class is one of its own.
pub const Rule = *const fn (*Context) Error!bool;

pub const Context = struct {
    /// Lives as long as the generator, so rules never free anything.
    arena: Allocator,
    config: *const Config,
    theme: *const Theme,
    class: *const types.ParsedClass,
    /// Where `i-*` finds icons; without it they are not generated.
    icons: ?*Icons = null,
    style: types.Style = .{},

    /// The utility's value; an empty one counts as missing.
    pub fn value(self: *const Context) ?[]const u8 {
        const text = self.class.value orelse return null;
        return if (text.len == 0) null else text;
    }

    pub fn is(self: *const Context, utility: []const u8) bool {
        return std.mem.eql(u8, self.class.utility, utility);
    }

    pub fn arbitrary(self: *const Context) ?[]const u8 {
        return if (self.class.arbitrary) self.value() else null;
    }

    pub fn print(self: *const Context, comptime format: []const u8, args: anytype) Error![]const u8 {
        return std.fmt.allocPrint(self.arena, format, args);
    }

    pub fn put(self: *Context, property: []const u8, text: []const u8) Error!void {
        try self.style.declarations.set(self.arena, property, text);
    }

    pub fn emit(self: *Context, property: []const u8, text: []const u8) Error!bool {
        try self.put(property, text);
        return true;
    }

    /// `emit`, unless there is nothing to emit.
    pub fn maybe(self: *Context, property: []const u8, text: ?[]const u8) Error!bool {
        return self.emit(property, text orelse return false);
    }

    pub fn emitFormat(self: *Context, property: []const u8, comptime format: []const u8, args: anytype) Error!bool {
        return self.emit(property, try self.print(format, args));
    }

    pub fn emitAll(self: *Context, properties: []const []const u8, text: ?[]const u8) Error!bool {
        const present = text orelse return false;
        for (properties) |property| try self.put(property, present);
        return true;
    }

    pub fn emitStyle(self: *Context, declarations: ?[]const types.Declaration) Error!bool {
        for (declarations orelse return false) |declaration| try self.put(declaration.property, declaration.value);
        return true;
    }

    /// Any color the utility's value names.
    pub fn colorValue(self: *const Context, text: []const u8) Error!?[]const u8 {
        if (self.class.type_hint) |hint| if (!std.mem.eql(u8, hint, "color")) return null;
        if (try color.resolve(self.arena, self.config, text, self.class.modifier_arbitrary)) |found| return found;
        if (!self.class.arbitrary) return null;
        const parts = color.split(text, self.class.modifier_arbitrary) orelse return null;
        if (self.kind(parts.name) != .color) return null;
        return if (parts.opacity) |opacity| try color.applyOpacity(self.arena, parts.name, opacity) else parts.name;
    }

    pub const Kind = enum { color, measure, unknown };

    /// What an arbitrary value is, for utilities that take a color as well as a
    /// size. Nothing is known of a variable unless there is a hint.
    pub fn kind(self: *const Context, text: []const u8) Kind {
        if (self.class.type_hint) |hint| {
            if (std.mem.eql(u8, hint, "color")) return .color;
            return if (oneOf(hint, &.{ "length", "percentage", "number", "line-width", "size", "absolute-size", "relative-size" })) .measure else .unknown;
        }
        if (std.mem.startsWith(u8, text, "var(")) return .unknown;
        if (color.isLiteral(text)) return .color;
        if (numbers.leadingFloat(text) != null) return .measure;
        for ([_][]const u8{ "calc(", "min(", "max(", "clamp(" }) |function| if (std.mem.startsWith(u8, text, function)) return .measure;
        if (oneOf(text, &size_keywords)) return .measure;
        for (text) |c| if (!std.ascii.isAlphabetic(c)) return .unknown;
        return if (text.len > 0) .color else .unknown;
    }

    /// A length: on the spacing scale, written in brackets, or a multiple of
    /// the scale's quarter-rem step.
    pub fn spacing(self: *const Context, token: []const u8) Error!?[]const u8 {
        if (self.theme.spacing.get(token)) |hit| return hit;
        if (self.class.arbitrary) return token;
        return numbers.spacingRem(self.arena, token);
    }

    /// `spacing`, also accepting fractions and the names in `names`.
    pub fn size(self: *const Context, token: []const u8, names: StringMap) Error!?[]const u8 {
        if (!self.class.arbitrary and std.mem.findScalar(u8, token, '/') != null)
            return if (token[0] == '-') null else numbers.fractionToPercent(self.arena, token);
        if (self.theme.spacing.get(token)) |hit| return hit;
        if (names.get(token)) |hit| return hit;
        if (self.class.arbitrary) return token;
        return numbers.spacingRem(self.arena, token);
    }

    pub fn negate(self: *const Context, text: []const u8) Error![]const u8 {
        return numbers.negate(self.arena, text);
    }
};

pub fn oneOf(text: []const u8, options: []const []const u8) bool {
    for (options) |option| if (std.mem.eql(u8, text, option)) return true;
    return false;
}

/// Words that are sizes; any other word can only be a color.
const size_keywords = [_][]const u8{
    "auto",  "thin",    "medium",   "thick",     "from-font", "xx-small",     "x-small", "small",
    "large", "x-large", "xx-large", "xxx-large", "smaller",   "larger",       "inherit", "initial",
    "unset", "revert",  "none",     "normal",    "hidden",    "revert-layer",
};

pub const no_names: StringMap = .initComptime(.{});

/// `0` to `8` as pixel widths, shared by outlines, rings and underlines.
pub const pixel_widths: StringMap = .initComptime(.{
    .{ "0", "0px" }, .{ "1", "1px" }, .{ "2", "2px" }, .{ "4", "4px" }, .{ "8", "8px" },
});

/// `pixels` where the value may also be negative.
pub fn signedPixels(ctx: *const Context, text: []const u8) Error!?[]const u8 {
    if (ctx.class.arbitrary or text[0] != '-') return pixels(ctx, text);
    return try ctx.negate(try pixels(ctx, text[1..]) orelse return null);
}

/// Pixels for a value that is a preset, in brackets or a bare number.
pub fn pixels(ctx: *const Context, text: []const u8) Error!?[]const u8 {
    if (pixel_widths.get(text)) |hit| return hit;
    if (ctx.class.arbitrary) return text;
    if (numbers.isDecimal(text)) return try ctx.print("{s}px", .{text});
    return null;
}
