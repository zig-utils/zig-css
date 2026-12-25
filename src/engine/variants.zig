//! What each variant adds to a rule: a selector, or an at-rule around it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Error = Allocator.Error;
const Config = @import("config.zig").Config;
const numbers = @import("numbers.zig");
const parser = @import("parser.zig");
const tables = @import("data/tables.zig");

const startsWith = std.mem.startsWith;
const eql = std.mem.eql;

/// Applies variants one at a time, outermost first. `apply` returns false for
/// a variant that means nothing or is switched off; the class then has to be
/// dropped, since a rule without its condition would always apply.
pub const Applied = struct {
    arena: Allocator,
    config: *const Config,
    /// The element the utility styles.
    selector: []const u8,
    theme: []const u8 = "",
    ancestors: []const u8 = "",
    sibling: []const u8 = "",
    media: std.ArrayList([]const u8) = .empty,
    supports: std.ArrayList([]const u8) = .empty,
    containers: std.ArrayList([]const u8) = .empty,
    other: std.ArrayList([]const u8) = .empty,
    starting_style: bool = false,

    pub fn apply(self: *Applied, variant: []const u8) Error!bool {
        const arena = self.arena;
        if (parser.bracketed(variant)) |inner| return self.applyArbitrary(try spaced(arena, inner));
        if (startsWith(u8, variant, "@")) {
            try self.containers.append(arena, try self.containerQuery(variant[1..]) orelse return false);
            return true;
        }
        if (try self.breakpoint(variant)) |condition| {
            if (!self.config.variantEnabled("responsive")) return false;
            try self.media.append(arena, condition);
            return true;
        }
        // Before the families: `in-range` is not `in-*`.
        if (tables.variant_selectors.get(variant)) |suffix| return self.config.variantEnabled(variant) and try self.append(suffix);
        if (std.mem.findAny(u8, variant, "-/")) |end| {
            const Family = enum { not, nth, in, group, peer, has, aria, data, supports };
            if (std.meta.stringToEnum(Family, variant[0..end])) |family| {
                const rest = variant[end + 1 ..];
                const named = variant[end] == '/';
                if (named and family != .group and family != .peer) return false;
                if (family != .nth and !self.config.variantEnabled(@tagName(family))) return false;
                switch (family) {
                    .not => return self.applyNegation(rest),
                    .nth => return self.append(try nthSelector(arena, variant)),
                    .has => return self.append(try hasCondition(arena, rest)),
                    .aria, .data => return self.append(try attributeCondition(arena, @tagName(family), rest)),
                    .supports => {
                        try self.supports.append(arena, try std.fmt.allocPrint(arena, "@supports {s}", .{try supportsCondition(arena, rest) orelse return false}));
                        return true;
                    },
                    .in => {
                        const condition = try elementCondition(arena, rest, "*") orelse return false;
                        self.ancestors = try std.fmt.allocPrint(arena, "{s}:where({s}) ", .{ self.ancestors, condition });
                        return true;
                    },
                    .group, .peer => return self.applyMarker(family == .peer, rest, named),
                }
            }
        }
        if (!self.config.variantEnabled(variant)) return false;
        if (eql(u8, variant, "*")) return self.wrap(":is({s} > *)");
        if (eql(u8, variant, "**")) return self.wrap(":is({s} *)");
        if (eql(u8, variant, "rtl") or eql(u8, variant, "ltr")) {
            const direction = try std.fmt.allocPrint(arena, ":is([dir=\"{0s}\"], [dir=\"{0s}\"] *)", .{variant});
            // Nothing may follow a pseudo-element.
            const at = std.mem.find(u8, self.selector, "::") orelse self.selector.len;
            self.selector = try std.mem.concat(arena, u8, &.{ self.selector[0..at], direction, self.selector[at..] });
            return true;
        }
        if (eql(u8, variant, "dark") or eql(u8, variant, "light")) {
            if (self.config.dark_mode == .media) {
                try self.media.append(arena, try std.fmt.allocPrint(arena, "(prefers-color-scheme: {s})", .{variant}));
            } else {
                const class = if (eql(u8, variant, "dark")) self.config.dark_class else "light";
                self.theme = try std.fmt.allocPrint(arena, ".{s} ", .{try escape(arena, class)});
            }
            return true;
        }
        if (eql(u8, variant, "starting")) {
            self.starting_style = true;
            return true;
        }
        try self.media.append(arena, fixedMedia(variant) orelse return false);
        return true;
    }

    /// The complete selector.
    pub fn finish(self: *const Applied) Error![]const u8 {
        return std.mem.concat(self.arena, u8, &.{ self.theme, self.ancestors, self.sibling, self.selector });
    }

    /// The at-rules around the rule, outermost first.
    pub fn atRules(self: *const Applied) Error![]const []const u8 {
        const arena = self.arena;
        var rules: std.ArrayList([]const u8) = .empty;
        if (self.media.items.len > 0) {
            // A media type has to come before the features it is combined with.
            const conditions = try arena.dupe([]const u8, self.media.items);
            std.mem.sort([]const u8, conditions, {}, struct {
                fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                    return a[0] != '(' and b[0] == '(';
                }
            }.lessThan);
            try rules.append(arena, try std.fmt.allocPrint(arena, "@media {s}", .{try std.mem.join(arena, " and ", conditions)}));
        }
        try rules.appendSlice(arena, self.supports.items);
        try rules.appendSlice(arena, self.containers.items);
        try rules.appendSlice(arena, self.other.items);
        if (self.starting_style) try rules.append(arena, "@starting-style");
        return rules.items;
    }

    fn append(self: *Applied, suffix: ?[]const u8) Error!bool {
        self.selector = try std.mem.concat(self.arena, u8, &.{ self.selector, suffix orelse return false });
        return true;
    }

    fn wrap(self: *Applied, comptime format: []const u8) Error!bool {
        self.selector = try std.fmt.allocPrint(self.arena, format, .{self.selector});
        return true;
    }

    /// `[&_p]`, `[@media(hover)]` or `[@supports(display:grid)]`.
    fn applyArbitrary(self: *Applied, inner: []const u8) Error!bool {
        // A brace would start the block early.
        if (std.mem.findAny(u8, inner, "{}") != null) return false;
        if (startsWith(u8, inner, "@")) {
            if (std.mem.cutPrefix(u8, inner, "@media")) |rest| {
                const condition = std.mem.trim(u8, rest, " ");
                if (condition.len == 0) return false;
                try self.media.append(self.arena, condition);
            } else {
                // `@supports(` would be a function.
                const name = std.mem.findAny(u8, inner, " (") orelse inner.len;
                const space = if (name < inner.len and inner[name] == '(') " " else "";
                try self.other.append(self.arena, try std.mem.concat(self.arena, u8, &.{ inner[0..name], space, inner[name..] }));
            }
            return true;
        }
        if (std.mem.findScalar(u8, inner, '&') == null) return false;
        self.selector = try std.mem.replaceOwned(u8, self.arena, inner, "&", self.selector);
        return true;
    }

    /// `group-hover`, `group-hover/name`, `group/name`, and the same for peers.
    fn applyMarker(self: *Applied, peer: bool, rest: []const u8, named: bool) Error!bool {
        const arena = self.arena;
        const token, const name = if (named) .{ "", rest } else splitMarkerName(rest);
        const condition = if (named) "" else try elementCondition(arena, token, "") orelse return false;
        if (named and name.len == 0) return false;
        const marker = if (peer) "peer" else "group";
        const class = if (name.len == 0)
            try std.fmt.allocPrint(arena, ".{s}{s}", .{ marker, condition })
        else
            try std.fmt.allocPrint(arena, ".{s}\\/{s}{s}", .{ marker, try escape(arena, name), condition });
        if (peer) {
            self.sibling = try std.fmt.allocPrint(arena, "{s} ~ ", .{class});
        } else {
            self.ancestors = try std.fmt.allocPrint(arena, "{s}{s} ", .{ self.ancestors, class });
        }
        return true;
    }

    fn applyNegation(self: *Applied, token: []const u8) Error!bool {
        const arena = self.arena;
        if (self.config.dark_mode == .class and (eql(u8, token, "dark") or eql(u8, token, "light"))) {
            const class = if (eql(u8, token, "dark")) self.config.dark_class else token;
            return self.append(try std.fmt.allocPrint(arena, ":not(.{s} *)", .{try escape(arena, class)}));
        }
        if (try negatableSelector(arena, token)) |inner| return self.append(try std.fmt.allocPrint(arena, ":not({s})", .{inner}));
        if (std.mem.cutPrefix(u8, token, "supports-")) |rest| {
            try self.supports.append(arena, try std.fmt.allocPrint(arena, "@supports not {s}", .{try supportsCondition(arena, rest) orelse return false}));
            return true;
        }
        const condition = fixedMedia(token) orelse
            try self.minWidth(token) orelse
            (if (self.config.dark_mode == .media and (eql(u8, token, "dark") or eql(u8, token, "light")))
                try std.fmt.allocPrint(arena, "(prefers-color-scheme: {s})", .{token})
            else
                return false);
        try self.media.append(arena, try std.fmt.allocPrint(arena, "not {s}", .{condition}));
        return true;
    }

    fn minWidth(self: *const Applied, name: []const u8) Error!?[]const u8 {
        const width = self.config.theme.screens.get(name) orelse return null;
        return try std.fmt.allocPrint(self.arena, "(min-width: {s})", .{width});
    }

    /// `md`, `min-md`, `max-md`, `min-[500px]` and `max-[40rem]`.
    fn breakpoint(self: *const Applied, variant: []const u8) Error!?[]const u8 {
        if (try self.minWidth(variant)) |condition| return condition;
        const below = startsWith(u8, variant, "max-");
        if (!below and !startsWith(u8, variant, "min-")) return null;
        const name = variant[4..];
        if (parser.bracketed(name)) |inner| {
            const size = std.mem.trim(u8, try spaced(self.arena, inner), " ");
            if (!isMediaLength(size)) return null;
            return try std.fmt.allocPrint(self.arena, "({s}-width: {s})", .{ variant[0..3], size });
        }
        if (!below) return self.minWidth(name);
        const width = self.config.theme.screens.get(name) orelse return null;
        // Stop just short, so `max-md` and `md` never both apply.
        if (std.mem.cutSuffix(u8, width, "px")) |text| if (numbers.parseWhole(text)) |px| {
            return try std.fmt.allocPrint(self.arena, "(max-width: {s}px)", .{try numbers.printRounded(self.arena, px - 0.02)});
        };
        return try std.fmt.allocPrint(self.arena, "not all and (min-width: {s})", .{width});
    }

    /// `md`, `max-md`, `[300px]`, each optionally with a `/name`.
    fn containerQuery(self: *const Applied, token: []const u8) Error!?[]const u8 {
        const size, const name = splitMarkerName(token);
        if (size.len == 0 or (name.len == 0 and size.len != token.len)) return null;
        const below = startsWith(u8, size, "max-");
        const bound = if (below or startsWith(u8, size, "min-")) size[4..] else size;
        const length = if (parser.bracketed(bound)) |inner|
            std.mem.trim(u8, try spaced(self.arena, inner), " ")
        else
            self.config.theme.containers.get(bound) orelse return null;
        if (length.len == 0) return null;
        return try std.fmt.allocPrint(self.arena, "@container {s}{s}(width {s} {s})", .{
            name, if (name.len > 0) " " else "", if (below) "<" else ">=", length,
        });
    }
};

fn fixedMedia(variant: []const u8) ?[]const u8 {
    return tables.media_feature_variants.get(variant) orelse tables.preference_media_variants.get(variant);
}

fn spaced(arena: Allocator, text: []const u8) Error![]const u8 {
    const copy = try arena.dupe(u8, text);
    std.mem.replaceScalar(u8, copy, '_', ' ');
    return copy;
}

fn isMediaLength(text: []const u8) bool {
    for ([_][]const u8{ "calc(", "var(", "min(", "max(", "clamp(" }) |function| {
        if (startsWith(u8, text, function) and std.mem.endsWith(u8, text, ")")) return text.len > function.len + 1;
    }
    const units = [_][]const u8{ "px", "rem", "em", "ch", "ex", "vw", "vh", "vmin", "vmax", "svw", "lvw", "dvw", "cm", "mm", "in", "pt", "pc" };
    for (units) |unit| {
        const number = std.mem.cutSuffix(u8, text, unit) orelse continue;
        if (numbers.isDecimal(number) or (startsWith(u8, number, ".") and numbers.isInteger(number[1..]))) return true;
    }
    return false;
}

/// `hover/name` into its parts; a slash inside brackets is not a name.
fn splitMarkerName(token: []const u8) struct { []const u8, []const u8 } {
    var depth: usize = 0;
    var slash: ?usize = null;
    for (token, 0..) |c, i| switch (c) {
        '[', '(' => depth += 1,
        ']', ')' => depth -|= 1,
        '/' => if (depth == 0) {
            slash = i;
        },
        else => {},
    };
    const at = slash orelse return .{ token, "" };
    return .{ token[0..at], token[at + 1 ..] };
}

/// A pseudo-class; pseudo-elements cannot be tested for.
fn pseudoClass(token: []const u8) ?[]const u8 {
    const selector = tables.variant_selectors.get(token) orelse return null;
    return if (startsWith(u8, selector, "::")) null else selector;
}

/// The condition `in-`, `group-` and `peer-` place on another element. In an
/// arbitrary selector `&` is that element, written as `element`.
fn elementCondition(arena: Allocator, token: []const u8, element: []const u8) Error!?[]const u8 {
    if (parser.bracketed(token)) |inner| {
        const text = std.mem.trim(u8, try spaced(arena, inner), " ");
        if (text.len == 0) return null;
        if (std.mem.findScalar(u8, text, '&') != null) return try std.mem.replaceOwned(u8, arena, text, "&", element);
        return try std.fmt.allocPrint(arena, ":is({s})", .{text});
    }
    if (std.mem.cutPrefix(u8, token, "not-")) |rest|
        return try std.fmt.allocPrint(arena, ":not({s})", .{try elementCondition(arena, rest, "*") orelse return null});
    if (std.mem.cutPrefix(u8, token, "has-")) |rest| return hasCondition(arena, rest);
    if (std.mem.cutPrefix(u8, token, "data-")) |rest| return attributeCondition(arena, "data", rest);
    if (std.mem.cutPrefix(u8, token, "aria-")) |rest| return attributeCondition(arena, "aria", rest);
    if (startsWith(u8, token, "nth-")) return nthSelector(arena, token);
    return pseudoClass(token);
}

fn negatableSelector(arena: Allocator, token: []const u8) Error!?[]const u8 {
    // `in-range` is not `in-*`.
    if (pseudoClass(token)) |selector| return selector;
    if (std.mem.cutPrefix(u8, token, "in-")) |rest| {
        const condition = try elementCondition(arena, rest, "*") orelse return null;
        return try std.fmt.allocPrint(arena, ":where({s}) *", .{condition});
    }
    return elementCondition(arena, token, "*");
}

fn hasCondition(arena: Allocator, token: []const u8) Error!?[]const u8 {
    if (parser.bracketed(token)) |inner| return try std.fmt.allocPrint(arena, ":has({s})", .{try spaced(arena, inner)});
    // One `:has()` cannot contain another.
    if (std.mem.find(u8, token, "has-") != null) return null;
    return try std.fmt.allocPrint(arena, ":has({s})", .{try elementCondition(arena, token, "*") orelse return null});
}

/// `nth-3`, `nth-last-[2n+1]`, `nth-of-type-2`.
fn nthSelector(arena: Allocator, variant: []const u8) Error!?[]const u8 {
    const functions = [_][2][]const u8{
        .{ "nth-last-of-type-", "nth-last-of-type" }, .{ "nth-of-type-", "nth-of-type" },
        .{ "nth-last-", "nth-last-child" },           .{ "nth-", "nth-child" },
    };
    for (functions) |function| {
        const argument = std.mem.cutPrefix(u8, variant, function[0]) orelse continue;
        const text = if (parser.bracketed(argument)) |inner|
            std.mem.trim(u8, try spaced(arena, inner), " ")
        else if (numbers.isInteger(argument)) argument else return null;
        return try std.fmt.allocPrint(arena, ":{s}({s})", .{ function[1], text });
    }
    return null;
}

fn supportsCondition(arena: Allocator, token: []const u8) Error!?[]const u8 {
    if (token.len == 0) return null;
    const inner = try spaced(arena, parser.bracketed(token) orelse return try std.fmt.allocPrint(arena, "({s})", .{token}));
    const property, const value = std.mem.cutScalar(u8, inner, ':') orelse return try std.fmt.allocPrint(arena, "({s})", .{inner});
    return try std.fmt.allocPrint(arena, "({s}: {s})", .{ std.mem.trim(u8, property, " "), std.mem.trim(u8, value, " ") });
}

/// `data-open` tests for presence, `aria-checked` for `"true"`, and
/// `data-[state=open]` for a value, which is quoted so that any value works.
fn attributeCondition(arena: Allocator, kind: []const u8, token: []const u8) Error!?[]const u8 {
    if (token.len == 0) return null;
    const inner = parser.bracketed(token) orelse {
        if (eql(u8, kind, "aria")) return try std.fmt.allocPrint(arena, "[aria-{s}=\"true\"]", .{token});
        return try std.fmt.allocPrint(arena, "[data-{s}]", .{token});
    };
    const test_text = std.mem.trim(u8, try spaced(arena, inner), " ");
    if (test_text.len == 0) return null;
    const equals = std.mem.findScalar(u8, test_text, '=') orelse
        return try std.fmt.allocPrint(arena, "[{s}-{s}]", .{ kind, test_text });

    const has_operator = equals > 0 and std.mem.findScalar(u8, "~|^$*", test_text[equals - 1]) != null;
    const name = test_text[0 .. equals - @intFromBool(has_operator)];
    if (name.len == 0) return null;
    var value = test_text[equals + 1 ..];
    var flag: []const u8 = "";
    if (value.len > 2 and value[value.len - 2] == ' ' and std.mem.findScalar(u8, "isIS", value[value.len - 1]) != null) {
        flag = value[value.len - 2 ..];
        value = std.mem.trimEnd(u8, value[0 .. value.len - 2], " ");
    }
    const quoted = value.len > 1 and (value[0] == '"' or value[0] == '\'') and value[value.len - 1] == value[0];
    if (!quoted) {
        var out: std.ArrayList(u8) = .empty;
        try out.append(arena, '"');
        for (value) |c| {
            if (c == '"' or c == '\\') try out.append(arena, '\\');
            try out.append(arena, c);
        }
        try out.append(arena, '"');
        value = out.items;
    }
    return try std.fmt.allocPrint(arena, "[{s}-{s}{s}{s}]", .{ kind, test_text[0 .. equals + 1], value, flag });
}

/// Write a class name so it can follow a `.` in a selector.
pub fn escape(arena: Allocator, name: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, name.len + 8);
    for (name, 0..) |c, i| {
        const starts_number = std.ascii.isDigit(c) and (i == 0 or (i == 1 and name[0] == '-'));
        if (starts_number) {
            try out.print(arena, "\\3{c} ", .{c});
        } else if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c >= 0x80) {
            try out.append(arena, c);
        } else if (std.ascii.isWhitespace(c) or std.ascii.isControl(c)) {
            try out.print(arena, "\\{x} ", .{c});
        } else {
            try out.appendSlice(arena, &.{ '\\', c });
        }
    }
    return out.items;
}

test "escape" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("w-1\\/2", try escape(a, "w-1/2"));
    try std.testing.expectEqualStrings("\\32 xl\\:p-4", try escape(a, "2xl:p-4"));
    try std.testing.expectEqualStrings("-\\31 x", try escape(a, "-1x"));
    try std.testing.expectEqualStrings("a\\[b\\]", try escape(a, "a[b]"));
}

fn expectSelector(variant: []const u8, expected: []const u8, dark_mode: @FieldType(Config, "dark_mode")) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const config: Config = .{ .theme = try .init(arena.allocator(), null), .dark_mode = dark_mode };
    var applied: Applied = .{ .arena = arena.allocator(), .config = &config, .selector = ".x" };
    try std.testing.expect(try applied.apply(variant));
    const rules = try applied.atRules();
    try std.testing.expectEqualStrings(expected, if (rules.len > 0) rules[0] else try applied.finish());
}

test "negation and conditions on other elements" {
    try expectSelector("not-dark", ".x:not(.dark *)", .class);
    try expectSelector("not-dark", "@media not (prefers-color-scheme: dark)", .media);
    try expectSelector("not-hover", ".x:not(:hover)", .class);
    try expectSelector("group-not-hover", ".group:not(:hover) .x", .class);
    try expectSelector("peer-not-checked/name", ".peer\\/name:not(:checked) ~ .x", .class);
    try expectSelector("has-data-open", ".x:has([data-open])", .class);
    try expectSelector("has-not-checked", ".x:has(:not(:checked))", .class);
    try expectSelector("[@supports(display:grid)]", "@supports (display:grid)", .class);
}
