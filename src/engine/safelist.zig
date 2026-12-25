//! Classes that are generated whether or not a file uses them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Error = Allocator.Error;
const Classes = @import("extract.zig").Classes;
const matchesWildcard = @import("generator.zig").matchesWildcard;

pub const Entry = union(enum) {
    /// A class; `bg-{red,blue}-500` stands for both.
    name: []const u8,
    /// Every class already known that matches, also with these variants.
    pattern: struct {
        /// `*` matches any run of characters.
        pattern: []const u8,
        variants: []const []const u8 = &.{},
    },
};

/// Add what `entries` ask for to `classes`.
pub fn apply(classes: *Classes, entries: []const Entry) Error!void {
    for (entries) |entry| switch (entry) {
        .name => |name| {
            var names: std.ArrayList([]const u8) = .empty;
            try expandBraces(classes.arena, name, &names);
            for (names.items) |expanded| try classes.add(expanded);
        },
        .pattern => {},
    };
    // Patterns match what was found and listed, not what other patterns add.
    const known = try classes.arena.dupe([]const u8, classes.names.keys());
    for (entries) |entry| switch (entry) {
        .name => {},
        .pattern => |pattern| for (known) |name| {
            if (!matchesWildcard(pattern.pattern, name)) continue;
            for (pattern.variants) |variant| {
                try classes.add(try std.fmt.allocPrint(classes.arena, "{s}:{s}", .{ variant, name }));
            }
        },
    };
}

/// Append every string `text` stands for: `a{b,c}` is `ab` and `ac`. Braces
/// may nest; a pair without a comma is kept as it is.
pub fn expandBraces(arena: Allocator, text: []const u8, out: *std.ArrayList([]const u8)) Error!void {
    var from: usize = 0;
    while (std.mem.findScalarPos(u8, text, from, '{')) |open| : (from = open + 1) {
        var depth: usize = 0;
        var commas: std.ArrayList(usize) = .empty;
        const close = for (text[open..], open..) |c, i| switch (c) {
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) break i;
            },
            ',' => if (depth == 1) try commas.append(arena, i),
            else => {},
        } else return out.append(arena, text);
        if (commas.items.len == 0) continue;
        try commas.append(arena, close);
        var start = open + 1;
        for (commas.items) |comma| {
            const alternative = std.mem.trim(u8, text[start..comma], &std.ascii.whitespace);
            try expandBraces(arena, try std.mem.concat(arena, u8, &.{ text[0..open], alternative, text[close + 1 ..] }), out);
            start = comma + 1;
        }
        return;
    }
    try out.append(arena, text);
}

fn expectClasses(found: []const []const u8, entries: []const Entry, expected: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var classes: Classes = .{ .arena = arena.allocator() };
    for (found) |name| try classes.add(name);
    try apply(&classes, entries);
    try std.testing.expectEqual(expected.len, classes.names.count());
    for (expected, classes.names.keys()) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "names and braces" {
    try expectClasses(&.{"flex"}, &.{.{ .name = "bg-{red,blue}-{100, 200}" }}, &.{
        "flex", "bg-red-100", "bg-red-200", "bg-blue-100", "bg-blue-200",
    });
    try expectClasses(&.{}, &.{ .{ .name = "p{x,{l,r}}-1" }, .{ .name = "content-['{}']" }, .{ .name = "a{b" } }, &.{
        "px-1", "pl-1", "pr-1", "content-['{}']", "a{b",
    });
}

test "patterns add variants to known classes" {
    try expectClasses(&.{ "bg-red-500", "flex" }, &.{
        .{ .pattern = .{ .pattern = "bg-*", .variants = &.{ "hover", "md" } } },
        .{ .name = "bg-blue-500" },
    }, &.{ "bg-red-500", "flex", "bg-blue-500", "hover:bg-red-500", "md:bg-red-500", "hover:bg-blue-500", "md:bg-blue-500" });
}
