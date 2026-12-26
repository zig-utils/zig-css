//! The syntax tree of a stylesheet, and its JSON form.

const std = @import("std");
const tokenizer = @import("tokenizer.zig");

pub const List = []const *Node;

pub const Node = struct {
    data: Data,
    /// Byte offsets into the source.
    start: u32,
    end: u32,
};

pub const Data = union(enum) {
    stylesheet: List,
    rule: struct { prelude: *Node, block: *Node },
    atrule: struct { name: []const u8, prelude: ?*Node, block: ?*Node },
    atrule_prelude: List,
    block: List,
    declaration: Declaration,
    declaration_list: List,
    value: List,

    selector_list: List,
    selector: List,
    type_selector: []const u8,
    id_selector: []const u8,
    class_selector: []const u8,
    nesting_selector,
    attribute_selector: struct { name: *Node, matcher: ?[]const u8, value: ?*Node, flags: ?[]const u8 },
    pseudo_class_selector: Function,
    pseudo_element_selector: Function,
    combinator: []const u8,

    identifier: []const u8,
    number: []const u8,
    percentage: []const u8,
    dimension: struct { value: []const u8, unit: []const u8 },
    /// The inside of the quotes, as it was written.
    string: struct { text: []const u8, quote: u8 },
    url: struct { text: []const u8, quote: ?u8 },
    hash: []const u8,
    operator: []const u8,
    function: Function,
    parentheses: List,
    brackets: List,
    whitespace,
    comment: []const u8,
    /// Text kept as it was written.
    raw: []const u8,

    pub const Declaration = struct { property: []const u8, value: *Node, important: bool };
    pub const Function = struct { name: []const u8, children: ?List };

    fn typeName(self: Data) []const u8 {
        return switch (self) {
            .stylesheet => "StyleSheet",
            .rule => "Rule",
            .atrule => "Atrule",
            .atrule_prelude => "AtrulePrelude",
            .block => "Block",
            .declaration => "Declaration",
            .declaration_list => "DeclarationList",
            .value => "Value",
            .selector_list => "SelectorList",
            .selector => "Selector",
            .type_selector => "TypeSelector",
            .id_selector => "IdSelector",
            .class_selector => "ClassSelector",
            .nesting_selector => "NestingSelector",
            .attribute_selector => "AttributeSelector",
            .pseudo_class_selector => "PseudoClassSelector",
            .pseudo_element_selector => "PseudoElementSelector",
            .combinator => "Combinator",
            .identifier => "Identifier",
            .number => "Number",
            .percentage => "Percentage",
            .dimension => "Dimension",
            .string => "String",
            .url => "Url",
            .hash => "Hash",
            .operator => "Operator",
            .function => "Function",
            .parentheses => "Parentheses",
            .brackets => "Brackets",
            .whitespace => "WhiteSpace",
            .comment => "Comment",
            .raw => "Raw",
        };
    }
};

/// Whether to go on after a node.
pub const Next = enum {
    /// With what is inside it.
    into,
    /// With what comes after it.
    over,
    stop,
};

/// Call `visit` for `node` and everything in it, in the order of the source.
/// Returns false when it was stopped.
pub fn walk(node: *Node, context: anytype, comptime visit: fn (@TypeOf(context), *Node) Next) bool {
    switch (visit(context, node)) {
        .into => {},
        .over => return true,
        .stop => return false,
    }
    switch (node.data) {
        .stylesheet, .atrule_prelude, .block, .declaration_list, .value, .selector_list, .selector, .parentheses, .brackets => |children| {
            for (children) |child| if (!walk(child, context, visit)) return false;
        },
        .rule => |rule| return walk(rule.prelude, context, visit) and walk(rule.block, context, visit),
        .atrule => |atrule| {
            if (atrule.prelude) |prelude| if (!walk(prelude, context, visit)) return false;
            if (atrule.block) |block| return walk(block, context, visit);
        },
        .declaration => |declaration| return walk(declaration.value, context, visit),
        .attribute_selector => |attribute| {
            if (!walk(attribute.name, context, visit)) return false;
            if (attribute.value) |value| return walk(value, context, visit);
        },
        .pseudo_class_selector, .pseudo_element_selector, .function => |function| {
            for (function.children orelse return true) |child| if (!walk(child, context, visit)) return false;
        },
        else => {},
    }
    return true;
}

/// A copy of `node` that can be changed without changing the original. The text
/// in it is shared.
pub fn clone(arena: std.mem.Allocator, node: *const Node) std.mem.Allocator.Error!*Node {
    const copy = try arena.create(Node);
    copy.* = node.*;
    switch (copy.data) {
        .stylesheet, .atrule_prelude, .block, .declaration_list, .value, .selector_list, .selector, .parentheses, .brackets => |*children| {
            children.* = try cloneList(arena, children.*);
        },
        .rule => |*rule| {
            rule.prelude = try clone(arena, rule.prelude);
            rule.block = try clone(arena, rule.block);
        },
        .atrule => |*atrule| {
            if (atrule.prelude) |prelude| atrule.prelude = try clone(arena, prelude);
            if (atrule.block) |block| atrule.block = try clone(arena, block);
        },
        .declaration => |*declaration| declaration.value = try clone(arena, declaration.value),
        .attribute_selector => |*attribute| {
            attribute.name = try clone(arena, attribute.name);
            if (attribute.value) |value| attribute.value = try clone(arena, value);
        },
        .pseudo_class_selector, .pseudo_element_selector, .function => |*function| {
            if (function.children) |children| function.children = try cloneList(arena, children);
        },
        else => {},
    }
    return copy;
}

fn cloneList(arena: std.mem.Allocator, children: List) std.mem.Allocator.Error!List {
    const copies = try arena.alloc(*Node, children.len);
    for (copies, children) |*copy, child| copy.* = try clone(arena, child);
    return copies;
}

pub const JsonOptions = struct {
    /// Add where in `source` each node came from.
    positions: bool = false,
    source: []const u8,
    filename: []const u8 = "<unknown>",
};

/// The tree in the shape css-tree and ts-css use.
pub fn writeJson(node: *const Node, json: *std.json.Stringify, options: JsonOptions) std.json.Stringify.Error!void {
    try json.beginObject();
    try field(json, "type", node.data.typeName());
    switch (node.data) {
        .stylesheet, .atrule_prelude, .block, .declaration_list, .value, .selector_list, .selector, .parentheses, .brackets => |children| {
            try writeChildren(children, json, options);
        },
        .rule => |rule| {
            try json.objectField("prelude");
            try writeJson(rule.prelude, json, options);
            try json.objectField("block");
            try writeJson(rule.block, json, options);
        },
        .atrule => |atrule| {
            try field(json, "name", atrule.name);
            try writeOptional("prelude", atrule.prelude, json, options);
            try writeOptional("block", atrule.block, json, options);
        },
        .declaration => |declaration| {
            try field(json, "property", declaration.property);
            try field(json, "important", declaration.important);
            try json.objectField("value");
            try writeJson(declaration.value, json, options);
        },
        .attribute_selector => |attribute| {
            try json.objectField("name");
            try writeJson(attribute.name, json, options);
            try field(json, "matcher", attribute.matcher);
            try writeOptional("value", attribute.value, json, options);
            try field(json, "flags", attribute.flags);
        },
        .pseudo_class_selector, .pseudo_element_selector, .function => |function| {
            try field(json, "name", function.name);
            if (function.children) |children| try writeChildren(children, json, options) else try field(json, "children", null);
        },
        .type_selector, .id_selector, .class_selector, .combinator, .identifier, .hash => |name| try field(json, "name", name),
        .number, .percentage, .operator, .comment, .raw => |value| try field(json, "value", value),
        .dimension => |dimension| {
            try field(json, "value", dimension.value);
            try field(json, "unit", dimension.unit);
        },
        .string => |string| {
            try json.objectField("value");
            try writeUnescaped(json, string.text);
        },
        .url => |url| {
            try json.objectField("value");
            try writeUnescaped(json, url.text);
        },
        .nesting_selector => {},
        .whitespace => try field(json, "value", " "),
    }
    if (options.positions) {
        try json.objectField("loc");
        try json.beginObject();
        try field(json, "source", options.filename);
        try writePosition("start", node.start, json, options.source);
        try writePosition("end", node.end, json, options.source);
        try json.endObject();
    }
    try json.endObject();
}

fn field(json: *std.json.Stringify, name: []const u8, value: anytype) !void {
    try json.objectField(name);
    try json.write(value);
}

fn writeOptional(name: []const u8, node: ?*const Node, json: *std.json.Stringify, options: JsonOptions) !void {
    if (node) |present| {
        try json.objectField(name);
        try writeJson(present, json, options);
    } else try field(json, name, null);
}

fn writeChildren(children: List, json: *std.json.Stringify, options: JsonOptions) !void {
    try json.objectField("children");
    try json.beginArray();
    for (children) |child| try writeJson(child, json, options);
    try json.endArray();
}

pub const Position = struct { line: usize, column: usize };

/// One-based line and column of a byte offset.
pub fn locate(source: []const u8, offset: usize) Position {
    const before = source[0..@min(offset, source.len)];
    const line_start = if (std.mem.findScalarLast(u8, before, '\n')) |newline| newline + 1 else 0;
    return .{ .line = std.mem.countScalar(u8, before, '\n') + 1, .column = before.len - line_start + 1 };
}

fn writePosition(name: []const u8, offset: u32, json: *std.json.Stringify, source: []const u8) !void {
    const position = locate(source, offset);
    try field(json, name, .{ .offset = offset, .line = position.line, .column = position.column });
}

/// Write the text a string stands for.
fn writeUnescaped(json: *std.json.Stringify, text: []const u8) !void {
    try json.beginWriteRaw();
    try json.writer.writeByte('"');
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != '\\' or i + 1 == text.len) {
            const end = std.mem.findScalarPos(u8, text, i + 1, '\\') orelse text.len;
            try std.json.Stringify.encodeJsonStringChars(text[i..end], .{}, json.writer);
            i = end;
            continue;
        }
        i += 1;
        var digits: usize = 0;
        while (digits < 6 and i + digits < text.len and std.ascii.isHex(text[i + digits])) digits += 1;
        if (digits == 0) {
            // An escaped newline continues the string.
            const newline = tokenizer.newlineLength(text[i..]);
            if (newline == 0) try std.json.Stringify.encodeJsonStringChars(text[i .. i + 1], .{}, json.writer);
            i += @max(newline, 1);
            continue;
        }
        const code = std.fmt.parseInt(u21, text[i .. i + digits], 16) catch std.unicode.replacement_character;
        var buffer: [4]u8 = undefined;
        const length = std.unicode.utf8Encode(code, &buffer) catch std.unicode.utf8Encode(std.unicode.replacement_character, &buffer) catch unreachable;
        try std.json.Stringify.encodeJsonStringChars(buffer[0..length], .{}, json.writer);
        i += digits;
        i += tokenizer.spaceLength(text[i..]);
    }
    try json.writer.writeByte('"');
    json.endWriteRaw();
}

test "walk and clone" {
    const parser = @import("parser.zig");
    const printer = @import("printer.zig");
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const original = try parser.parse(arena, "@media print{a:not(.b){color:f(red)}}");
    const copy = try clone(arena, original);
    const Rename = struct {
        words: usize = 0,

        fn visit(self: *@This(), node: *Node) Next {
            switch (node.data) {
                .identifier => |*name| {
                    self.words += 1;
                    name.* = "x";
                },
                .selector_list => return .over,
                else => {},
            }
            return .into;
        }
    };
    var rename: Rename = .{};
    try std.testing.expect(walk(copy, &rename, Rename.visit));
    try std.testing.expectEqual(2, rename.words);
    try std.testing.expectEqualStrings("@media x{a:not(.b){color:f(x)}}", try printer.print(arena, copy, .{}));
    try std.testing.expectEqualStrings("@media print{a:not(.b){color:f(red)}}", try printer.print(arena, original, .{}));
}
