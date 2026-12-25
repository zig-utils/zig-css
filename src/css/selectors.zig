//! Which elements a selector matches, and how specific it is.
//!
//! Elements can be of any type `E` that has
//!
//!     name() []const u8
//!     attribute(name: []const u8) ?[]const u8
//!     parent() ?E, firstChild() ?E, nextSibling() ?E, previousSibling() ?E
//!     isEmpty() bool
//!     eql(other: E) bool
//!
//! where relatives are elements, never text. It may also have
//! `state(name: []const u8) bool` for `:hover`, `:checked` and the like, which
//! do not match without it.

const std = @import("std");
const ast = @import("ast.zig");
const tokenizer = @import("tokenizer.zig");
const Node = ast.Node;
const Parts = []const *const Node;

/// Compares from left to right: one id outweighs any number of classes.
pub const Specificity = struct {
    ids: u32 = 0,
    /// Classes, attributes and pseudo-classes.
    classes: u32 = 0,
    /// Element names and pseudo-elements.
    types: u32 = 0,

    pub fn order(a: Specificity, b: Specificity) std.math.Order {
        if (a.ids != b.ids) return std.math.order(a.ids, b.ids);
        if (a.classes != b.classes) return std.math.order(a.classes, b.classes);
        return std.math.order(a.types, b.types);
    }

    fn add(a: Specificity, b: Specificity) Specificity {
        return .{ .ids = a.ids + b.ids, .classes = a.classes + b.classes, .types = a.types + b.types };
    }
};

/// Of a selector; for a list, of the most specific one in it.
pub fn specificity(node: *const Node) Specificity {
    var result: Specificity = .{};
    switch (node.data) {
        .selector_list => |children| for (children) |child| {
            const found = specificity(child);
            if (found.order(result) == .gt) result = found;
        },
        .selector => |children| for (children) |child| {
            result = result.add(specificity(child));
        },
        .id_selector => result.ids = 1,
        .class_selector, .attribute_selector => result.classes = 1,
        .type_selector => |name| result.types = @intFromBool(!std.mem.endsWith(u8, name, "*")),
        .pseudo_element_selector => result.types = 1,
        .pseudo_class_selector => |function| {
            if (is(function.name, "where")) return result;
            // `:is()` and the like count as what is in them, `:nth-child()` for
            // itself as well.
            const counts_itself = !takesPlaceOfArguments(function.name);
            for (function.children orelse &.{}) |child| {
                if (child.data == .selector_list) result = result.add(specificity(child));
            }
            result.classes += @intFromBool(counts_itself);
        },
        else => {},
    }
    return result;
}

fn takesPlaceOfArguments(name: []const u8) bool {
    return isList(name) or is(name, "not") or is(name, "has");
}

/// Pseudo-classes that match what any selector in them matches.
fn isList(name: []const u8) bool {
    for ([_][]const u8{ "is", "where", "matches", "-moz-any", "-webkit-any" }) |known| if (is(name, known)) return true;
    return false;
}

fn is(name: []const u8, known: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, known);
}

pub const Options = struct {
    /// Tell `A` from `a` in element and attribute names, as XML does.
    case_sensitive: bool = false,
};

/// Whether `element` matches a list of selectors from `parseSelector`.
/// Pseudo-elements match the element they belong to.
pub fn matches(selector: *const Node, element: anytype, options: Options) bool {
    const matcher: Matcher(@TypeOf(element)) = .{ .options = options };
    return matcher.list(selector, element);
}

/// The elements inside `root` that match, in the order of the document. Owned
/// by `gpa`.
pub fn selectAll(gpa: std.mem.Allocator, selector: *const Node, root: anytype, options: Options) std.mem.Allocator.Error![]@TypeOf(root) {
    const E = @TypeOf(root);
    const matcher: Matcher(E) = .{ .options = options, .scope = root };
    var found: std.ArrayList(E) = .empty;
    errdefer found.deinit(gpa);
    var it: Descendants(E) = .{ .root = root, .current = root };
    while (it.next()) |element| if (matcher.list(selector, element)) try found.append(gpa, element);
    return found.toOwnedSlice(gpa);
}

/// The first element inside `root` that matches.
pub fn selectOne(selector: *const Node, root: anytype, options: Options) ?@TypeOf(root) {
    const E = @TypeOf(root);
    const matcher: Matcher(E) = .{ .options = options, .scope = root };
    var it: Descendants(E) = .{ .root = root, .current = root };
    while (it.next()) |element| if (matcher.list(selector, element)) return element;
    return null;
}

fn Descendants(comptime E: type) type {
    return struct {
        const Self = @This();

        root: E,
        current: E,

        fn next(self: *Self) ?E {
            if (self.current.firstChild()) |child| {
                self.current = child;
                return child;
            }
            while (!self.current.eql(self.root)) {
                if (self.current.nextSibling()) |sibling| {
                    self.current = sibling;
                    return sibling;
                }
                self.current = self.current.parent() orelse return null;
            }
            return null;
        }
    };
}

fn Matcher(comptime E: type) type {
    return struct {
        const Self = @This();

        options: Options,
        /// What `:scope` and `&` are.
        scope: ?E = null,

        fn list(self: Self, node: *const Node, element: E) bool {
            for (node.data.selector_list) |selector| {
                if (self.ending(selector.data.selector, element, null)) return true;
            }
            return false;
        }

        /// Whether `element` is what `parts` ends in. With an `anchor` they are
        /// relative to it, as in `:has(> a)`.
        fn ending(self: Self, parts: Parts, element: E, anchor: ?E) bool {
            var first = parts.len;
            while (first > 0 and parts[first - 1].data != .combinator) first -= 1;
            for (parts[first..]) |part| if (!self.simple(part, element)) return false;
            if (first == 0) return if (anchor) |ancestor| isInside(element, ancestor) else true;

            const combinator = parts[first - 1].data.combinator;
            const before = parts[0 .. first - 1];
            switch (combinator[0]) {
                ' ' => {
                    var up = element.parent();
                    while (up) |other| : (up = other.parent()) if (self.reaches(before, other, anchor)) return true;
                },
                '>' => if (element.parent()) |other| return self.reaches(before, other, anchor),
                '+' => if (element.previousSibling()) |other| return self.reaches(before, other, anchor),
                '~' => {
                    var back = element.previousSibling();
                    while (back) |other| : (back = other.previousSibling()) if (self.reaches(before, other, anchor)) return true;
                },
                else => {},
            }
            return false;
        }

        fn reaches(self: Self, before: Parts, element: E, anchor: ?E) bool {
            if (before.len > 0) return self.ending(before, element, anchor);
            return if (anchor orelse self.scope) |start| element.eql(start) else false;
        }

        fn isInside(element: E, ancestor: E) bool {
            var up = element.parent();
            while (up) |other| : (up = other.parent()) if (other.eql(ancestor)) return true;
            return false;
        }

        fn simple(self: Self, part: *const Node, element: E) bool {
            const insensitive = !self.options.case_sensitive;
            switch (part.data) {
                .type_selector => |text| {
                    // The namespace is not known here.
                    const name = if (std.mem.findScalarLast(u8, text, '|')) |bar| text[bar + 1 ..] else text;
                    return std.mem.eql(u8, name, "*") or equal(name, element.name(), insensitive);
                },
                .id_selector => |name| return equal(name, element.attribute("id") orelse return false, false),
                .class_selector => |name| return hasWord(name, element.attribute("class") orelse return false, false),
                .nesting_selector => return self.isScope(element),
                .attribute_selector => |selector| {
                    var buffer: [128]u8 = undefined;
                    const written = selector.name.data.identifier;
                    const local = if (std.mem.findScalarLast(u8, written, '|')) |bar| written[bar + 1 ..] else written;
                    const name = if (insensitive and local.len <= buffer.len) std.ascii.lowerString(&buffer, local) else local;
                    const actual = element.attribute(name) orelse return false;
                    const matcher = selector.matcher orelse return true;
                    const wanted = switch ((selector.value orelse return true).data) {
                        .string => |string| string.text,
                        .identifier => |word| word,
                        else => return false,
                    };
                    const ignore_case = if (selector.flags) |flags| is(flags, "i") else false;
                    return attributeMatches(matcher, wanted, actual, ignore_case);
                },
                .pseudo_element_selector => return true,
                .pseudo_class_selector => |function| return self.pseudoClass(function, element),
                else => return false,
            }
        }

        fn isScope(self: Self, element: E) bool {
            return if (self.scope) |scope| element.eql(scope) else element.parent() == null;
        }

        fn pseudoClass(self: Self, function: ast.Data.Function, element: E) bool {
            const name = function.name;
            if (function.children) |children| {
                if (std.ascii.startsWithIgnoreCase(name, "nth-")) return self.nth(name, children, element);
                if (children.len == 1 and children[0].data == .selector_list) {
                    if (isList(name)) return self.list(children[0], element);
                    if (is(name, "not")) return !self.list(children[0], element);
                    if (is(name, "has")) {
                        for (children[0].data.selector_list) |selector| if (self.has(selector.data.selector, element)) return true;
                        return false;
                    }
                }
                return false;
            }
            const Structural = enum { @"first-child", @"last-child", @"only-child", @"first-of-type", @"last-of-type", @"only-of-type", root, empty, scope };
            var buffer: [32]u8 = undefined;
            const lower = if (name.len <= buffer.len) std.ascii.lowerString(&buffer, name) else name;
            if (std.meta.stringToEnum(Structural, lower)) |structural| return switch (structural) {
                .@"first-child" => element.previousSibling() == null,
                .@"last-child" => element.nextSibling() == null,
                .@"only-child" => element.previousSibling() == null and element.nextSibling() == null,
                .@"first-of-type" => self.position(element, .type, false) == 1,
                .@"last-of-type" => self.position(element, .type, true) == 1,
                .@"only-of-type" => self.position(element, .type, false) == 1 and self.position(element, .type, true) == 1,
                .root => element.parent() == null,
                .empty => element.isEmpty(),
                .scope => self.isScope(element),
            };
            return if (@hasDecl(E, "state")) element.state(lower) else false;
        }

        fn has(self: Self, parts: Parts, element: E) bool {
            const combinator: u8 = if (parts[0].data == .combinator) parts[0].data.combinator[0] else ' ';
            if (combinator == ' ' or combinator == '>') return self.anyInside(parts, element, element);
            // What follows, and what is inside that.
            var after = element.nextSibling();
            while (after) |sibling| : (after = sibling.nextSibling()) {
                if (self.ending(parts, sibling, element) or self.anyInside(parts, sibling, element)) return true;
            }
            return false;
        }

        fn anyInside(self: Self, parts: Parts, root: E, anchor: E) bool {
            var it: Descendants(E) = .{ .root = root, .current = root };
            while (it.next()) |inner| if (self.ending(parts, inner, anchor)) return true;
            return false;
        }

        const Among = union(enum) { all, type, matching: *const Node };

        /// One-based position of `element` among its siblings.
        fn position(self: Self, element: E, among: Among, from_end: bool) i64 {
            var index: i64 = 1;
            var next = if (from_end) element.nextSibling() else element.previousSibling();
            while (next) |sibling| : (next = if (from_end) sibling.nextSibling() else sibling.previousSibling()) {
                index += @intFromBool(switch (among) {
                    .all => true,
                    .type => if (self.options.case_sensitive)
                        std.mem.eql(u8, sibling.name(), element.name())
                    else
                        std.ascii.eqlIgnoreCase(sibling.name(), element.name()),
                    .matching => |node| self.list(node, sibling),
                });
            }
            return index;
        }

        fn nth(self: Self, name: []const u8, children: ast.List, element: E) bool {
            const known: std.StaticStringMapWithEql(struct { Among, bool }, std.static_string_map.eqlAsciiIgnoreCase) = .initComptime(.{
                .{ "nth-child", .{ .all, false } },    .{ "nth-last-child", .{ .all, true } },
                .{ "nth-of-type", .{ .type, false } }, .{ "nth-last-of-type", .{ .type, true } },
            });
            var among, const from_end = known.get(name) orelse return false;
            const last = children[children.len -| 1..];
            if (last.len == 1 and last[0].data == .selector_list) {
                if (!self.list(last[0], element)) return false;
                among = .{ .matching = last[0] };
            }
            const step, const offset = parseNth(children) orelse return false;
            const distance = self.position(element, among, from_end) - offset;
            if (step == 0) return distance == 0;
            return @rem(distance, step) == 0 and @divTrunc(distance, step) >= 0;
        }
    };
}

/// The step and offset of `odd`, `3`, `2n + 1` or `-n+3`, up to `of`.
fn parseNth(children: ast.List) ?struct { i64, i64 } {
    var buffer: [64]u8 = undefined;
    var length: usize = 0;
    for (children) |child| {
        const pieces: [2][]const u8 = switch (child.data) {
            .whitespace => continue,
            .number, .operator => |text| .{ text, "" },
            .identifier => |text| if (is(text, "of")) break else .{ text, "" },
            .dimension => |dimension| .{ dimension.value, dimension.unit },
            else => return null,
        };
        for (pieces) |piece| {
            if (length + piece.len > buffer.len) return null;
            _ = std.ascii.lowerString(buffer[length..], piece);
            length += piece.len;
        }
    }
    const text = buffer[0..length];
    if (std.mem.eql(u8, text, "odd")) return .{ 2, 1 };
    if (std.mem.eql(u8, text, "even")) return .{ 2, 0 };
    const n = std.mem.findScalar(u8, text, 'n') orelse return .{ 0, std.fmt.parseInt(i64, text, 10) catch return null };
    const step: i64 = if (n == 0 or std.mem.eql(u8, text[0..n], "+"))
        1
    else if (std.mem.eql(u8, text[0..n], "-"))
        -1
    else
        std.fmt.parseInt(i64, text[0..n], 10) catch return null;
    const offset = if (n + 1 == text.len) 0 else std.fmt.parseInt(i64, text[n + 1 ..], 10) catch return null;
    return .{ step, offset };
}

fn attributeMatches(matcher: []const u8, wanted: []const u8, actual: []const u8, ignore_case: bool) bool {
    if (matcher[0] == '=') return equal(wanted, actual, ignore_case);
    // An empty value is never found in anything.
    if (wanted.len == 0 and matcher[0] != '|') return false;
    switch (matcher[0]) {
        '~' => return hasWord(wanted, actual, ignore_case),
        '|' => {
            const length = prefixLength(wanted, actual, ignore_case) orelse return false;
            return length == actual.len or actual[length] == '-';
        },
        '^' => return prefixLength(wanted, actual, ignore_case) != null,
        '$', '*' => for (0..actual.len) |start| {
            const length = prefixLength(wanted, actual[start..], ignore_case) orelse continue;
            if (matcher[0] == '*' or start + length == actual.len) return true;
        },
        else => {},
    }
    return false;
}

fn hasWord(wanted: []const u8, actual: []const u8, ignore_case: bool) bool {
    var words = std.mem.tokenizeAny(u8, actual, " \t\n\r\x0c");
    while (words.next()) |word| if (equal(wanted, word, ignore_case)) return true;
    return false;
}

/// Whether `escaped`, as written in CSS, stands for `text`.
fn equal(escaped: []const u8, text: []const u8, ignore_case: bool) bool {
    return prefixLength(escaped, text, ignore_case) == text.len;
}

/// How much of the start of `text` is what `escaped` stands for.
fn prefixLength(escaped: []const u8, text: []const u8, ignore_case: bool) ?usize {
    var length: usize = 0;
    var i: usize = 0;
    while (i < escaped.len) {
        var buffer: [4]u8 = undefined;
        const piece = unescape(escaped, &i, &buffer);
        if (piece.len > text.len - length) return null;
        const found = text[length..][0..piece.len];
        if (!(if (ignore_case) std.ascii.eqlIgnoreCase(piece, found) else std.mem.eql(u8, piece, found))) return null;
        length += piece.len;
    }
    return length;
}

/// The next character of `escaped`, moving `index` past it.
fn unescape(escaped: []const u8, index: *usize, buffer: *[4]u8) []const u8 {
    const start = index.*;
    index.* += 1;
    if (escaped[start] != '\\' or start + 1 == escaped.len) return escaped[start..][0..1];
    var end = start + 1;
    while (end < escaped.len and end < start + 7 and std.ascii.isHex(escaped[end])) end += 1;
    if (end == start + 1) {
        // An escaped newline continues the string.
        const newline = tokenizer.newlineLength(escaped[end..]);
        index.* += @max(newline, 1);
        return if (newline > 0) "" else escaped[end..][0..1];
    }
    const code = std.fmt.parseInt(u21, escaped[start + 1 .. end], 16) catch std.unicode.replacement_character;
    const length = std.unicode.utf8Encode(if (code == 0) std.unicode.replacement_character else code, buffer) catch
        std.unicode.utf8Encode(std.unicode.replacement_character, buffer) catch unreachable;
    index.* = end + tokenizer.spaceLength(escaped[end..]);
    return buffer[0..length];
}

/// A document small enough to write down.
const Element = struct {
    index: u8,

    const Entry = struct { parent: ?u8, name: []const u8, id: ?[]const u8 = null, class: ?[]const u8 = null, lang: ?[]const u8 = null };
    const document = [_]Entry{
        .{ .parent = null, .name = "main", .id = "top" },
        .{ .parent = 0, .name = "h1", .class = "title md:p-4", .lang = "en-US" },
        .{ .parent = 0, .name = "ul", .class = "list" },
        .{ .parent = 2, .name = "li", .class = "a" },
        .{ .parent = 2, .name = "li", .class = "b" },
        .{ .parent = 2, .name = "li", .class = "a last" },
        .{ .parent = 4, .name = "a", .class = "link" },
        .{ .parent = 0, .name = "p", .id = "end" },
    };

    fn entry(self: Element) Entry {
        return document[self.index];
    }
    pub fn name(self: Element) []const u8 {
        return self.entry().name;
    }
    pub fn attribute(self: Element, wanted: []const u8) ?[]const u8 {
        if (is(wanted, "id")) return self.entry().id;
        if (is(wanted, "class")) return self.entry().class;
        return if (is(wanted, "lang")) self.entry().lang else null;
    }
    pub fn parent(self: Element) ?Element {
        return .{ .index = self.entry().parent orelse return null };
    }
    pub fn firstChild(self: Element) ?Element {
        for (document, 0..) |other, i| if (other.parent == self.index) return .{ .index = @intCast(i) };
        return null;
    }
    pub fn nextSibling(self: Element) ?Element {
        for (document[self.index + 1 ..], self.index + 1..) |other, i| {
            if (other.parent != null and other.parent == self.entry().parent) return .{ .index = @intCast(i) };
        }
        return null;
    }
    pub fn previousSibling(self: Element) ?Element {
        var i = self.index;
        while (i > 0) {
            i -= 1;
            if (document[i].parent != null and document[i].parent == self.entry().parent) return .{ .index = i };
        }
        return null;
    }
    pub fn isEmpty(self: Element) bool {
        return self.firstChild() == null;
    }
    pub fn eql(self: Element, other: Element) bool {
        return self.index == other.index;
    }
    pub fn state(self: Element, wanted: []const u8) bool {
        return self.index == 6 and std.mem.eql(u8, wanted, "hover");
    }
};

test selectAll {
    const parser = @import("parser.zig");
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { []const u8, []const u8 }{
        .{ "li", "345" },
        .{ "LI.a", "35" },
        .{ "*|li.a", "35" },
        .{ ".md\\:p-4, #end", "17" },
        .{ ".\\6d d\\:p-4", "1" },
        .{ "main > ul a", "6" },
        .{ "h1 + ul, .a ~ .a", "25" },
        .{ "[lang|=en], [class~=last]", "15" },
        .{ "[class^='a l'], [class$=NK i]", "65" },
        .{ "[class*='']", "" },
        .{ "[lang=\"en-us\" I]", "1" },
        .{ "li:first-child, li:last-child", "35" },
        .{ "li:nth-child(odd)", "35" },
        .{ "li:nth-child(-n + 2)", "34" },
        .{ "li:nth-last-child(1), :nth-child(2 of .a)", "5" },
        .{ "p:only-of-type:empty", "7" },
        .{ ":is(h1, p):not(#end)", "1" },
        .{ "li:has(a), ul:has(> .b > a)", "24" },
        .{ "h1:has(+ ul), h1:has(~ p), h1:has(p)", "1" },
        .{ ":has(ul a)", "" },
        .{ "a:hover", "6" },
        .{ "a:checked", "" },
        .{ "> ul", "2" },
        .{ ":scope > p::before", "7" },
    }) |case| {
        const selector = (try parser.parseSelector(arena, case[0])).?;
        var found: std.ArrayList(u8) = .empty;
        for (try selectAll(arena, selector, Element{ .index = 0 }, .{})) |element| try found.append(arena, '0' + element.index);
        std.testing.expectEqualStrings(case[1], found.items) catch |err| {
            std.debug.print("for {s}\n", .{case[0]});
            return err;
        };
        const first = selectOne(selector, Element{ .index = 0 }, .{});
        try std.testing.expectEqual(if (case[1].len > 0) case[1][0] - '0' else null, if (first) |element| element.index else null);
    }
    const root = (try parser.parseSelector(arena, "main:root")).?;
    try std.testing.expect(matches(root, Element{ .index = 0 }, .{}));
    try std.testing.expect(!matches((try parser.parseSelector(arena, "MAIN")).?, Element{ .index = 0 }, .{ .case_sensitive = true }));
    for ([_][]const u8{ "", "a {", "a,", "?" }) |text| try std.testing.expectEqual(null, try parser.parseSelector(arena, text));
}

test specificity {
    const parser = @import("parser.zig");
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    for ([_]struct { []const u8, [3]u32 }{
        .{ "*", .{ 0, 0, 0 } },
        .{ "a:hover::before", .{ 0, 1, 2 } },
        .{ "#a .b[c] > d", .{ 1, 2, 1 } },
        .{ ":is(a, #b) :where(#c)", .{ 1, 0, 0 } },
        .{ ":not(.a):has(> b)", .{ 0, 1, 1 } },
        .{ "li:nth-child(2n of .a, #b)", .{ 1, 1, 1 } },
        .{ "a, .b, c d", .{ 0, 1, 0 } },
    }) |case| {
        const found = specificity((try parser.parseSelector(arena_state.allocator(), case[0])).?);
        try std.testing.expectEqual(case[1], [3]u32{ found.ids, found.classes, found.types });
    }
}
