//! Bracket groups: `flex[col jc-center]` for `flex-col justify-center`, and
//! optionally `p:4` for `p-4`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Error = Allocator.Error;
const numbers = @import("numbers.zig");
const parser = @import("parser.zig");
const tables = @import("data/tables.zig");
const context = @import("rules/context.zig");

const oneOf = context.oneOf;
const eql = std.mem.eql;

pub const Options = struct {
    /// Also read `p:4` as `p-4`.
    colon: bool = false,
    /// Short names of your own, tried before the built-in ones.
    aliases: std.array_hash_map.String([]const u8) = .empty,

    fn alias(self: *const Options, name: []const u8) []const u8 {
        return self.aliases.get(name) orelse tables.bracket_aliases.get(name) orelse name;
    }
};

/// The utilities `class` stands for, or null when it is not a group.
pub fn expand(arena: Allocator, class: []const u8, options: Options) Error!?[]const []const u8 {
    const segments = try parser.splitTopLevel(arena, class, ':');
    const last = segments[segments.len - 1];
    const variants = class[0 .. class.len - last.len];
    const open = std.mem.findScalar(u8, last, '[') orelse {
        if (!options.colon or segments.len < 2 or last.len == 0) return null;
        const name = segments[segments.len - 2];
        if (name.len == 0 or isVariant(name) or context.oneOf(name, &.{ "group", "peer" })) return null;
        const outer = variants[0 .. variants.len - name.len - 1];
        const negative = last[0] == '-';
        const utility = try withValue(arena, name, if (negative) last[1..] else last);
        return try arena.dupe([]const u8, &.{try std.mem.concat(arena, u8, &.{ outer, if (negative) "-" else "", utility })});
    };
    var name = last[0..open];
    const negative = std.mem.startsWith(u8, name, "-");
    if (negative) name = name[1..];
    if (name.len == 0 or name[name.len - 1] == '-') return null;
    const inner = parser.bracketed(last[open..]) orelse return null;

    var parts: std.ArrayList([]const u8) = .empty;
    var words = std.mem.tokenizeAny(u8, inner, &std.ascii.whitespace);
    while (words.next()) |word| try parts.append(arena, word);

    var result: std.ArrayList([]const u8) = .empty;
    if (try pair(arena, name, parts.items)) |utility| {
        try result.append(arena, try std.mem.concat(arena, u8, &.{ variants, if (negative) "-" else "", utility }));
        return result.items;
    }
    for (parts.items) |part| {
        var text = part;
        var inner_variant: []const u8 = "";
        if (std.mem.findScalar(u8, part, ':')) |colon| {
            if (isVariant(part[0..colon])) {
                inner_variant = part[0 .. colon + 1];
                text = part[colon + 1 ..];
            }
        }
        const part_negative = std.mem.startsWith(u8, text, "-");
        if (part_negative) text = text[1..];
        const important = std.mem.endsWith(u8, text, "!");
        if (important) text = text[0 .. text.len - 1];
        if (text.len == 0) continue;
        const utility = try member(arena, name, text, &options) orelse continue;
        try result.append(arena, try std.mem.concat(arena, u8, &.{
            variants, inner_variant, if (important) "!" else "", if (negative != part_negative) "-" else "", utility,
        }));
    }
    return result.items;
}

/// Two words that make one utility: `w[min 10rem]`, `overflow[x auto]`.
fn pair(arena: Allocator, name: []const u8, parts: []const []const u8) Error!?[]const u8 {
    if (parts.len != 2) return null;
    if (oneOf(name, &.{ "w", "h" }) and oneOf(parts[0], &.{ "min", "max" }))
        return try withValue(arena, try std.fmt.allocPrint(arena, "{s}-{s}", .{ parts[0], name }), parts[1]);
    if (oneOf(name, &.{ "overflow", "scroll" }) and oneOf(parts[0], &.{ "x", "y" }))
        return try std.fmt.allocPrint(arena, "overflow-{s}-{s}", .{ parts[0], parts[1] });
    return null;
}

/// Groups whose name is not the prefix of its utilities.
const renamed: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "pointer", "pointer-events" }, .{ "will", "will-change" }, .{ "scroll", "overflow" },
});

const weights = [_][]const u8{ "thin", "extralight", "light", "normal", "medium", "semibold", "bold", "extrabold", "black" };
const palettes = [_][]const u8{
    "red",    "blue",  "green", "yellow",  "purple", "pink", "gray", "slate",  "zinc",   "neutral", "stone",
    "orange", "amber", "lime",  "emerald", "teal",   "cyan", "sky",  "indigo", "violet", "fuchsia", "rose",
};

fn member(arena: Allocator, name: []const u8, part: []const u8, options: *const Options) Error!?[]const u8 {
    const Group = enum { flex, grid, text, font, transition };
    const group = std.meta.stringToEnum(Group, name) orelse {
        const text = if (oneOf(name, &.{ "bg", "w", "h", "inset" })) options.alias(part) else part;
        return try withValue(arena, renamed.get(name) orelse name, text);
    };
    const aliased = options.alias(part);
    switch (group) {
        .flex => {
            const own = [_][]const u8{
                "col",  "row",    "col-reverse", "row-reverse", "wrap", "nowrap", "wrap-reverse",
                "grow", "shrink", "auto",        "initial",     "none",
            };
            if (oneOf(aliased, &own) or numbers.isInteger(aliased)) return try withValue(arena, name, aliased);
            const target, const value = std.mem.cutScalar(u8, part, '-') orelse return null;
            if (!oneOf(target, &.{ "jc", "ji", "js", "ai", "ac", "as" })) return null;
            return try withValue(arena, options.alias(target), options.alias(value));
        },
        .grid => {
            if (std.mem.startsWith(u8, part, "gap-")) return part;
            for ([_][]const u8{ "cols-", "rows-", "flow-" }) |prefix| {
                if (std.mem.startsWith(u8, part, prefix)) return try withValue(arena, name, part);
            }
            return null;
        },
        .text => {
            if (try weight(arena, aliased)) |utility| return utility;
            if (oneOf(aliased, &palettes)) return try std.fmt.allocPrint(arena, "text-{s}-500", .{aliased});
            return try withValue(arena, name, aliased);
        },
        .font => return try weight(arena, aliased) orelse
            if (oneOf(aliased, &.{ "sans", "serif", "mono" })) try withValue(arena, name, aliased) else try std.fmt.allocPrint(arena, "font-[{s}]", .{aliased}),
        .transition => {
            if (numbers.isInteger(part)) return try withValue(arena, "duration", part);
            const easing = std.mem.cutPrefix(u8, part, "ease-") orelse part;
            if (oneOf(easing, &.{ "linear", "in", "out", "in-out" })) return try withValue(arena, "ease", easing);
            return try withValue(arena, name, part);
        },
    }
}

/// `600` and `semibold` as `font-semibold`.
fn weight(arena: Allocator, text: []const u8) Error!?[]const u8 {
    if (text.len == 3 and numbers.isInteger(text)) {
        if (std.mem.endsWith(u8, text, "00") and text[0] != '0') return try withValue(arena, "font", weights[text[0] - '1']);
        return try std.fmt.allocPrint(arena, "font-[{s}]", .{text});
    }
    // `text-black` is a color far more often than it is a weight.
    if (oneOf(text, &weights) and !eql(u8, text, "black")) return try withValue(arena, "font", text);
    return null;
}

/// `w-4`, or `w-[4px]` for a value that is CSS rather than a scale step.
fn withValue(arena: Allocator, name: []const u8, value: []const u8) Error![]const u8 {
    const css = std.mem.findAny(u8, value, "%#()") != null or numbers.hasUnit(value, &.{
        "px", "rem", "em",   "vh",   "vw",  "dvh", "dvw", "svh", "svw",   "lvh",   "lvw", "ch", "ex", "lh", "cap", "ic", "rlh",
        "vi", "vb",  "vmin", "vmax", "cqw", "cqh", "cqi", "cqb", "cqmin", "cqmax", "cm",  "mm", "in", "pt", "pc",  "Q",
    });
    if (css) return std.fmt.allocPrint(arena, "{s}-[{s}]", .{ name, value });
    return std.fmt.allocPrint(arena, "{s}-{s}", .{ name, value });
}

pub fn isVariant(name: []const u8) bool {
    return oneOf(name, &tables.variant_prefixes) or std.mem.startsWith(u8, name, "@") or
        tables.variant_selectors.has(name) or tables.media_feature_variants.has(name) or
        tables.preference_media_variants.has(name) or oneOf(name, &.{ "light", "dark" });
}

test "groups" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "flex[col jc-c ai-center 1]", "flex-col justify-center items-center flex-1" },
        .{ "grid[cols-3 gap-4 nonsense]", "grid-cols-3 gap-4" },
        .{ "text[white 2rem 700 red]", "text-white text-[2rem] font-bold text-red-500" },
        .{ "md:hover:p[4 dark:8!]", "md:hover:p-4 md:hover:dark:!p-8" },
        .{ "-m[4 -2]", "-m-4 m-2" },
        .{ "w[min 10rem]", "min-w-[10rem]" },
        .{ "overflow[x auto]", "overflow-x-auto" },
        .{ "transition[colors 200 ease-in]", "transition-colors duration-200 ease-in" },
    }) |case| {
        const expanded = (try expand(a, case[0], .{})).?;
        try std.testing.expectEqualStrings(case[1], try std.mem.join(a, " ", expanded));
    }
    for ([_][]const u8{ "w-[10px]", "p-4", "hover:p-4", "[color:red]", "p:4", "data-[x]:p-4" }) |class|
        try std.testing.expectEqual(null, try expand(a, class, .{}));
}

test "colon syntax" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{ .{ "p:4", "p-4" }, .{ "md:mt:-4", "md:-mt-4" }, .{ "w:50%", "w-[50%]" } }) |case|
        try std.testing.expectEqualStrings(case[1], (try expand(a, case[0], .{ .colon = true })).?[0]);
    try std.testing.expectEqual(null, try expand(a, "hover:underline", .{ .colon = true }));
}
