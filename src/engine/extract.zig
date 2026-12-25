//! Finds class names in source text: `class` attributes in any of the usual
//! template dialects, string literals in code, and attributes themselves.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Error = Allocator.Error;
const attributes = @import("attributes.zig");
const groups = @import("groups.zig");
const parser = @import("parser.zig");

const isSpace = std.ascii.isWhitespace;
const isAlphanumeric = std.ascii.isAlphanumeric;

pub const Options = struct {
    /// Look inside string literals, as in `cn('p-4', active && 'bg-red-500')`.
    code_strings: bool = true,
    /// Expand `flex[col center]`.
    groups: ?groups.Options = null,
    /// Read `<div tc-p="4">`.
    attributes: ?attributes.Options = null,
};

/// A set of names, in the order they were found.
pub const Classes = struct {
    arena: Allocator,
    names: std.array_hash_map.String(void) = .empty,

    pub fn add(self: *Classes, name: []const u8) Error!void {
        const entry = try self.names.getOrPut(self.arena, name);
        if (!entry.found_existing) entry.key_ptr.* = try self.arena.dupe(u8, name);
    }
};

pub fn extract(classes: *Classes, content: []const u8, options: Options) Error!void {
    var scanner: Scanner = .{ .classes = classes, .options = &options };
    try scanner.classAttributes(content);
    if (options.code_strings) try scanner.codeStrings(content);
    if (options.attributes) |attribute_options| try attributes.extract(classes, content, attribute_options);
}

const Scanner = struct {
    classes: *Classes,
    options: *const Options,

    /// `class="..."`, `className={...}`, `class:list={...}`, `:class="..."`.
    fn classAttributes(self: *Scanner, content: []const u8) Error!void {
        var from: usize = 0;
        while (std.mem.findPos(u8, content, from, "class")) |at| {
            from = at + "class".len;
            if (at > 0 and isNameCharacter(content[at - 1])) {
                // `x-class` holds an expression, like `:class`.
                if (!std.mem.endsWith(u8, content[0..at], "x-") or (at > 2 and isNameCharacter(content[at - 3]))) continue;
            }
            const bound = at > 0 and (content[at - 1] == ':' or content[at - 1] == '-');
            var rest = content[from..];
            for ([_][]const u8{ "Name", ":list" }) |suffix| rest = std.mem.cutPrefix(u8, rest, suffix) orelse rest;
            rest = std.mem.trimStart(u8, rest, &std.ascii.whitespace);
            rest = std.mem.trimStart(u8, std.mem.cutPrefix(u8, rest, "=") orelse continue, &std.ascii.whitespace);
            if (rest.len == 0) continue;

            const start = content.len - rest.len;
            switch (rest[0]) {
                '"', '\'' => {
                    const end = std.mem.findScalarPos(u8, rest, 1, rest[0]) orelse continue;
                    const value = rest[1..end];
                    if (!bound) try self.markup(value);
                    if (bound or std.mem.findAny(u8, value, "\"'`") != null) try self.expression(value);
                    from = start + end + 1;
                },
                '{' => {
                    const end = closingBrace(rest, 0) orelse continue;
                    try self.expression(rest[1..end]);
                    from = start + end + 1;
                },
                else => {},
            }
        }
    }

    /// Plain attribute text, which a template may have put expressions into.
    fn markup(self: *Scanner, value: []const u8) Error!void {
        const text = try self.classes.arena.dupe(u8, value);
        blankHoles(text, "${", "}");
        blankHoles(text, "{{", "}}");
        std.mem.replaceScalar(u8, text, '`', ' ');
        try self.words(text, .markup);
    }

    /// The string literals of an expression.
    fn expression(self: *Scanner, text: []const u8) Error!void {
        var i: usize = 0;
        while (i < text.len) {
            switch (text[i]) {
                '"', '\'', '`' => {
                    const literal = try self.readLiteral(text, i, .expression) orelse {
                        i += 1;
                        continue;
                    };
                    try self.words(literal.text, .expression);
                    i = literal.end;
                },
                // The quotes in `content-['x']` belong to the class.
                '[' => i = if (i > 0 and text[i - 1] == '-') bracketEnd(text, i) orelse i + 1 else i + 1,
                else => i += 1,
            }
        }
    }

    /// Every string literal of a source file. Words in them are common, so only
    /// names that contain punctuation are taken.
    fn codeStrings(self: *Scanner, content: []const u8) Error!void {
        var tag: Tag = .{};
        var i: usize = 0;
        // The last character that was not a space decides whether `/` divides
        // or starts a regular expression.
        var previous: u8 = 0;
        while (i < content.len) {
            const c = content[i];
            if (c == '/' and i + 1 < content.len) {
                if (content[i + 1] == '/' and previous != ':') {
                    i = std.mem.findScalarPos(u8, content, i, '\n') orelse content.len;
                    continue;
                }
                if (content[i + 1] == '*') {
                    i = if (std.mem.findPos(u8, content, i + 2, "*/")) |end| end + 2 else content.len;
                    continue;
                }
                const divides = isAlphanumeric(previous) or std.mem.findScalar(u8, "_$)]<", previous) != null;
                if (!divides or followsKeyword(content[0..i])) if (regexEnd(content, i)) |end| {
                    i = end;
                    previous = ')';
                    continue;
                };
            }
            tag.update(content, i);
            if ((c != '"' and c != '\'' and c != '`') or (c == '\'' and isApostrophe(content[0..i]))) {
                if (!isSpace(c)) previous = c;
                i += 1;
                continue;
            }
            previous = ')';
            const literal = try self.readLiteral(content, i, .code) orelse {
                i += 1;
                continue;
            };
            try self.words(literal.text, if (tag.isAttribute(content, i)) .attribute else .code);
            i = literal.end;
        }
    }

    const Origin = enum {
        /// A plain class attribute.
        markup,
        /// A string in a class expression.
        expression,
        /// Any other string.
        code,
        /// The value of another attribute, where only icons are certain.
        attribute,
    };

    const Literal = struct {
        text: []const u8,
        end: usize,
    };

    /// The literal whose quote is at `start`, unescaped. What template holes
    /// contain is read separately.
    fn readLiteral(self: *Scanner, content: []const u8, start: usize, origin: Origin) Error!?Literal {
        const quote = content[start];
        var out: std.ArrayList(u8) = .empty;
        var copied = false;
        var i = start + 1;
        while (i < content.len) {
            const c = content[i];
            if (c == quote) return .{ .text = if (copied) out.items else content[start + 1 .. i], .end = i + 1 };
            const hole = quote == '`' and std.mem.startsWith(u8, content[i..], "${");
            if ((c == '\\' or hole) and !copied) {
                try out.appendSlice(self.classes.arena, content[start + 1 .. i]);
                copied = true;
            }
            if (c == '\\') {
                if (i + 1 < content.len) try out.append(self.classes.arena, content[i + 1]);
                i += 2;
            } else if (hole) {
                const end = closingBrace(content, i + 1) orelse return null;
                const inside = content[i + 2 .. end];
                if (origin == .code) try self.codeStrings(inside) else try self.expression(inside);
                try out.append(self.classes.arena, ' ');
                i = end + 1;
            } else {
                if (c == '\n' and quote != '`' and origin == .code) return null;
                if (copied) try out.append(self.classes.arena, c);
                i += 1;
            }
        }
        return null;
    }

    fn words(self: *Scanner, text: []const u8, origin: Origin) Error!void {
        var it: Words = .{ .text = text };
        while (it.next()) |word| {
            const wanted = switch (origin) {
                .markup, .expression => isClassName(word, self.options),
                .code => std.mem.findAny(u8, word, "-:/[") != null and isClassName(word, self.options) and
                    (word[0] != '-' or (word.len > 1 and std.ascii.isAlphabetic(word[1]))),
                .attribute => isIconName(word),
            };
            if (wanted) try self.add(word);
        }
    }

    fn add(self: *Scanner, word: []const u8) Error!void {
        if (self.options.groups) |group_options| {
            if (try groups.expand(self.classes.arena, word, group_options)) |expanded| {
                for (expanded) |name| try self.classes.add(name);
                return;
            }
        }
        try self.classes.add(word);
    }
};

/// Splits at spaces outside square brackets.
const Words = struct {
    text: []const u8,
    index: usize = 0,

    fn next(self: *Words) ?[]const u8 {
        while (self.index < self.text.len and isSpace(self.text[self.index])) self.index += 1;
        const start = self.index;
        var depth: usize = 0;
        while (self.index < self.text.len) : (self.index += 1) {
            const c = self.text[self.index];
            if (c == '[') depth += 1 else if (c == ']') depth -|= 1 else if (depth == 0 and isSpace(c)) break;
        }
        return if (self.index > start) self.text[start..self.index] else null;
    }
};

/// Which tag, if any, the text around an index belongs to.
const Tag = struct {
    start: ?usize = null,

    fn update(self: *Tag, content: []const u8, i: usize) void {
        if (content[i] == '<') {
            const next = if (i + 1 < content.len) content[i + 1] else 0;
            self.start = if (std.ascii.isAlphabetic(next) or next == '/' or next == '!') i else null;
        } else if (content[i] == '>') {
            self.start = null;
        }
    }

    /// Whether the string at `quote` is an attribute's value.
    fn isAttribute(self: Tag, content: []const u8, quote: usize) bool {
        const start = self.start orelse return false;
        var before = std.mem.trimEnd(u8, content[start..quote], &std.ascii.whitespace);
        if (std.mem.cutSuffix(u8, before, "{")) |outside| before = std.mem.trimEnd(u8, outside, &std.ascii.whitespace);
        return std.mem.endsWith(u8, before, "=");
    }
};

fn isNameCharacter(c: u8) bool {
    return isAlphanumeric(c) or c == '-' or c == '_' or c == '$' or c == '.';
}

fn blankHoles(text: []u8, open: []const u8, close: []const u8) void {
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, open)) |start| {
        const end = std.mem.findPos(u8, text, start + open.len, close) orelse return;
        @memset(text[start .. end + close.len], ' ');
        from = end + close.len;
    }
}

/// The `}` matching the `{` at `open`, ignoring braces in strings.
fn closingBrace(text: []const u8, open: usize) ?usize {
    var depth: usize = 0;
    var i = open;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '{' => depth += 1,
        '}' => {
            depth -= 1;
            if (depth == 0) return i;
        },
        '"', '\'', '`' => |quote| {
            var end = i + 1;
            while (end < text.len and text[end] != quote) end += if (text[end] == '\\') @as(usize, 2) else 1;
            // An apostrophe in text is not a string.
            if (end < text.len) i = end;
        },
        else => {},
    };
    return null;
}

const regex_keywords: std.StaticStringMap(void) = .initComptime(.{
    .{"return"}, .{"typeof"}, .{"case"}, .{"in"}, .{"of"},    .{"delete"}, .{"void"},
    .{"throw"},  .{"new"},    .{"else"}, .{"do"}, .{"yield"}, .{"await"},  .{"instanceof"},
});

/// Whether a `'` after `text` is part of a word, as in "don't".
fn isApostrophe(text: []const u8) bool {
    if (text.len < 2 or !isAlphanumeric(text[text.len - 1]) or !isAlphanumeric(text[text.len - 2])) return false;
    return !followsKeyword(text);
}

/// Whether `text` ends in a keyword after which `/` starts a regex.
fn followsKeyword(text: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, text, &std.ascii.whitespace);
    var start = trimmed.len;
    while (start > 0 and (isAlphanumeric(trimmed[start - 1]) or trimmed[start - 1] == '_' or trimmed[start - 1] == '$')) start -= 1;
    if (!regex_keywords.has(trimmed[start..])) return false;
    return !std.mem.endsWith(u8, std.mem.trimEnd(u8, trimmed[0..start], &std.ascii.whitespace), ".");
}

fn regexEnd(content: []const u8, start: usize) ?usize {
    var in_class = false;
    var i = start + 1;
    while (i < content.len) : (i += 1) switch (content[i]) {
        '\n' => return null,
        '\\' => i += 1,
        '[' => in_class = true,
        ']' => in_class = false,
        '/' => if (!in_class) {
            i += 1;
            while (i < content.len and std.ascii.isAlphabetic(content[i])) i += 1;
            return i;
        },
        else => {},
    };
    return null;
}

/// Whether `name` has the shape of a class: this only has to rule out text
/// that cannot be one, since unknown names generate nothing.
fn isClassName(name: []const u8, options: *const Options) bool {
    var bare = std.mem.cutPrefix(u8, name, "!") orelse name;
    bare = std.mem.cutSuffix(u8, bare, "!") orelse bare;
    var depth: usize = 0;
    // Only counted outside square brackets, where text may hold just one.
    var parentheses: usize = 0;
    var start: usize = 0;
    for (bare, 0..) |c, i| switch (c) {
        '[' => depth += 1,
        ']' => depth -|= 1,
        '(' => parentheses += @intFromBool(depth == 0),
        ')' => parentheses -|= @intFromBool(depth == 0),
        ':' => if (depth == 0 and parentheses == 0) {
            if (!isVariant(bare[start..i])) return false;
            start = i + 1;
        },
        else => {},
    };
    return isUtility(std.mem.cutPrefix(u8, bare[start..], "!") orelse bare[start..], options.groups != null);
}

fn isVariant(variant: []const u8) bool {
    // `not-@md`
    const text = if (std.mem.startsWith(u8, variant, "not-@")) variant["not-".len..] else variant;
    if (std.mem.eql(u8, text, "*") or std.mem.eql(u8, text, "**")) return true;
    if (text.len == 0) return false;
    if (text[0] == '[') return parser.bracketed(text) != null;
    if (text[0] != '@' and !isAlphanumeric(text[0])) return false;
    return isShaped(text[1..], true);
}

fn isUtility(text: []const u8, grouped: bool) bool {
    if (text.len == 0) return false;
    if (parser.bracketed(text)) |inner| {
        const colon = std.mem.findScalar(u8, inner, ':') orelse return false;
        return colon > 0 and colon + 1 < inner.len;
    }
    const start: usize = @intFromBool(text[0] == '-' or text[0] == '@');
    if (start == text.len or !std.ascii.isAlphabetic(text[start])) return false;
    return isShaped(text[start + 1 ..], grouped);
}

/// A name, then `-[...]` or `-(--x)` (or, when `loose`, `[...]`), then a
/// modifier.
fn isShaped(text: []const u8, loose: bool) bool {
    var i = nameLength(text);
    if (i < text.len and text[i] == '[') {
        if (!loose and (i == 0 or text[i - 1] != '-')) return false;
        i = bracketEnd(text, i) orelse return false;
    } else if (i < text.len and text[i] == '(') {
        if (i == 0 or text[i - 1] != '-') return false;
        i = variableEnd(text, i) orelse return false;
    }
    if (i == text.len) return true;
    if (text[i] != '/' or i + 1 == text.len) return false;
    i += 1;
    if (text[i] == '[') return bracketEnd(text, i) == text.len;
    if (text[i] == '(') return variableEnd(text, i) == text.len;
    return i + nameLength(text[i..]) == text.len;
}

fn nameLength(text: []const u8) usize {
    for (text, 0..) |c, i| if (!isAlphanumeric(c) and std.mem.findScalar(u8, "-._%", c) == null) return i;
    return text.len;
}

/// Just past the bracket closing the one at `open`; null when it is empty or
/// never closed.
fn bracketEnd(text: []const u8, open: usize) ?usize {
    var depth: usize = 0;
    for (text[open..], open..) |c, i| {
        if (c == '[') depth += 1;
        if (c != ']') continue;
        depth -= 1;
        if (depth == 0) return if (i > open + 1) i + 1 else null;
    }
    return null;
}

/// Just past the parenthesis closing the one at `open`, if there is a variable
/// in between.
fn variableEnd(text: []const u8, open: usize) ?usize {
    if (parser.variableStart(text[open + 1 ..]) == null) return null;
    var depth: usize = 0;
    for (text[open..], open..) |c, i| {
        if (c == '(') depth += 1;
        if (c != ')') continue;
        depth -= 1;
        if (depth == 0) return i + 1;
    }
    return null;
}

/// `i-<collection>-<name>`
fn isIconName(word: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, word, "i-") orelse return false;
    const dash = std.mem.findScalar(u8, rest, '-') orelse return false;
    if (dash == 0 or dash + 1 == rest.len) return false;
    for (rest) |c| if (!isAlphanumeric(c) and c != '-') return false;
    return true;
}

fn expectClasses(content: []const u8, options: Options, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var classes: Classes = .{ .arena = arena.allocator() };
    try extract(&classes, content, options);
    try std.testing.expectEqualStrings(expected, try std.mem.join(arena.allocator(), " ", classes.names.keys()));
}

test "class attributes" {
    try expectClasses("<a class=\"flex p-4\n  md:w-1/2\" id='main-nav'>", .{}, "flex p-4 md:w-1/2");
    try expectClasses("<a className='from-10% [&>p]:mt-2 bg-[url(\"a b\")]'>", .{ .code_strings = false }, "from-10% [&>p]:mt-2 bg-[url(\"a b\")]");
    try expectClasses("<a class=\"p-4 {{ open ? 'x' : y }} m-2\">", .{ .code_strings = false }, "p-4 m-2 x");
    try expectClasses("<a class = \"grid\" subclass=\"nope\">", .{}, "grid");
    try expectClasses("<a class='md:p-(length:--x) bg-(--c)/50 bg-red-500/(--o) f-(x)'>", .{}, "md:p-(length:--x) bg-(--c)/50 bg-red-500/(--o)");
}

test "class expressions" {
    const options: Options = .{ .code_strings = false };
    try expectClasses("<a className={cn('flex', on && \"hidden\", `p-${n ? 'x' : 4} m-1`)}>", options, "flex hidden x p- m-1");
    try expectClasses("<a :class=\"{ 'block': open, active }\" x-class='[\"grid\"]'>", options, "block grid");
    try expectClasses("<a class:list={['flex', { 'p-4': ok }]}>", options, "flex p-4");
}

test "code strings" {
    try expectClasses("const a = 'p-4 flex'; // 'm-4'\nconst b = /'x-1'/; const c = \"md:hover:w-[10px]\"", .{}, "p-4 md:hover:w-[10px]");
    try expectClasses("don't `${ok ? 'px-2' : ''} py-2`", .{}, "px-2 py-2");
    try expectClasses("f('https://example.com', 'a, b', '-1', '-mt-1')", .{}, "-mt-1");
    try expectClasses("<b title='well-known i-hugeicons-home-01'>", .{}, "i-hugeicons-home-01");
}
