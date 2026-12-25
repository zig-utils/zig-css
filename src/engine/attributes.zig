//! Utilities written as attributes: `<div tc-p="4 md:8" tc-flex>`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Classes = @import("extract.zig").Classes;
const groups = @import("groups.zig");

pub const Options = struct {
    /// What marks an attribute as a utility. Without a prefix, every attribute
    /// that is not plain HTML counts.
    prefix: []const u8 = "tc-",
    /// Attributes never read, on top of those of HTML; may end in `*`.
    ignore: []const []const u8 = &.{},
};

const html: std.StaticStringMap(void) = .initComptime(.{
    .{"class"},     .{"className"}, .{"style"},     .{"id"},          .{"name"},         .{"type"},      .{"value"},    .{"href"},
    .{"src"},       .{"alt"},       .{"title"},     .{"role"},        .{"for"},          .{"action"},    .{"method"},   .{"target"},
    .{"rel"},       .{"disabled"},  .{"checked"},   .{"placeholder"}, .{"selected"},     .{"readonly"},  .{"required"}, .{"maxlength"},
    .{"minlength"}, .{"pattern"},   .{"autofocus"}, .{"tabindex"},    .{"autocomplete"}, .{"draggable"}, .{"lang"},     .{"spellcheck"},
    .{"dir"},       .{"hidden"},    .{"slot"},      .{"part"},        .{"is"},           .{"key"},       .{"ref"},      .{"contenteditable"},
});

pub fn extract(classes: *Classes, content: []const u8, options: Options) Allocator.Error!void {
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, content, i, '<')) |start| {
        i = start + 1;
        if (i == content.len or !std.ascii.isAlphabetic(content[i])) continue;
        while (i < content.len and !std.ascii.isWhitespace(content[i]) and content[i] != '>') i += 1;
        var tag: AttributeIterator = .{ .content = content, .index = i };
        while (tag.next()) |attribute| {
            const name = std.mem.cutPrefix(u8, attribute.name, options.prefix) orelse continue;
            try add(classes, name, attribute.value, options);
        }
        i = tag.index;
    }
}

fn add(classes: *Classes, name: []const u8, value: ?[]const u8, options: Options) Allocator.Error!void {
    const split = if (std.mem.findScalarLast(u8, name, ':')) |colon| colon + 1 else 0;
    const utility = name[split..];
    if (utility.len == 0 or !std.ascii.isAlphabetic(utility[0]) or isIgnored(utility, options)) return;
    const present = value orelse return classes.add(name);
    var words = std.mem.tokenizeAny(u8, present, &std.ascii.whitespace);
    while (words.next()) |word| {
        // `p="md:8"` is `md:p-8`.
        const inner = if (std.mem.findScalar(u8, word, ':')) |colon| (if (groups.isVariant(word[0..colon])) colon + 1 else 0) else 0;
        const negative = std.mem.startsWith(u8, word[inner..], "-");
        const text = word[inner + @intFromBool(negative) ..];
        if (text.len == 0) continue;
        try classes.add(try std.mem.concat(classes.arena, u8, &.{
            name[0..split], word[0..inner], if (negative) "-" else "", utility, "-", text,
        }));
    }
}

fn isIgnored(name: []const u8, options: Options) bool {
    if (html.has(name)) return true;
    for ([_][]const u8{ "on", "data-", "aria-" }) |prefix| if (std.mem.startsWith(u8, name, prefix)) return true;
    for (options.ignore) |pattern| {
        if (std.mem.cutSuffix(u8, pattern, "*")) |prefix| {
            if (std.mem.startsWith(u8, name, prefix)) return true;
        } else if (std.mem.eql(u8, name, pattern)) return true;
    }
    return false;
}

const AttributeIterator = struct {
    content: []const u8,
    index: usize,

    const Attribute = struct { name: []const u8, value: ?[]const u8 };

    /// Null at the end of the tag.
    fn next(self: *AttributeIterator) ?Attribute {
        const content = self.content;
        self.skipSpace();
        while (self.index < content.len and content[self.index] == '/') {
            self.index += 1;
            self.skipSpace();
        }
        const start = self.index;
        if (start == content.len or content[start] == '>') return null;
        while (self.index < content.len and !std.ascii.isWhitespace(content[self.index]) and
            std.mem.findScalar(u8, "=>/", content[self.index]) == null) self.index += 1;
        const name = content[start..self.index];
        self.skipSpace();
        if (self.index == content.len or content[self.index] != '=') return .{ .name = name, .value = null };
        self.index += 1;
        self.skipSpace();
        if (self.index == content.len) return null;
        const quote = content[self.index];
        if (quote == '"' or quote == '\'') {
            const end = std.mem.findScalarPos(u8, content, self.index + 1, quote) orelse {
                self.index = content.len;
                return null;
            };
            defer self.index = end + 1;
            return .{ .name = name, .value = content[self.index + 1 .. end] };
        }
        const value = self.index;
        while (self.index < content.len and !std.ascii.isWhitespace(content[self.index]) and content[self.index] != '>') self.index += 1;
        return .{ .name = name, .value = content[value..self.index] };
    }

    fn skipSpace(self: *AttributeIterator) void {
        while (self.index < self.content.len and std.ascii.isWhitespace(self.content[self.index])) self.index += 1;
    }
};

test "attributes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var classes: Classes = .{ .arena = arena.allocator() };
    try extract(&classes, "<div tc-flex tc-p=\"4 md:8\" tc-hover:mt='-2' title=\"a > b\" tc-class=\"x\" tc-w=full ><p tc-m=1>", .{});
    try std.testing.expectEqualStrings("flex p-4 md:p-8 hover:-mt-2 w-full m-1", try std.mem.join(arena.allocator(), " ", classes.names.keys()));
}
