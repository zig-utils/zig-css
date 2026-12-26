//! CSS text to a syntax tree. Nothing is ever rejected: what cannot be
//! understood is kept as raw text.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Error = Allocator.Error;
const ast = @import("ast.zig");
const tokenizer = @import("tokenizer.zig");
const Kind = tokenizer.Kind;
const Node = ast.Node;
const Nodes = std.ArrayList(*Node);
const Token = tokenizer.Token;

/// Parse a stylesheet. The tree refers to `source` and lives in `arena`.
pub fn parse(arena: Allocator, source: []const u8) Error!*Node {
    var parser: Parser = try .init(arena, source);
    return parser.stylesheet();
}

/// Parse the contents of a `style` attribute.
pub fn parseDeclarations(arena: Allocator, source: []const u8) Error!*Node {
    var parser: Parser = try .init(arena, source);
    const children = try parser.blockChildren();
    return parser.node(.{ .declaration_list = children }, 0, @intCast(source.len));
}

/// Parse a list of selectors, relative ones included. Null when it is not one.
pub fn parseSelector(arena: Allocator, source: []const u8) Error!?*Node {
    var parser: Parser = try .init(arena, source);
    const last = parser.trimmed(parser.tokens.len - 1);
    return if (last == 0) null else parser.selectorList(last);
}

const selector_functions: std.StaticStringMap(void) = .initComptime(.{
    .{"is"},   .{"not"},          .{"where"},   .{"has"}, .{"matches"}, .{"-moz-any"}, .{"-webkit-any"},
    .{"host"}, .{"host-context"}, .{"slotted"}, .{"cue"},
});

const Parser = struct {
    arena: Allocator,
    source: []const u8,
    /// Ends with `eof`.
    tokens: []const Token,
    index: usize = 0,

    fn init(arena: Allocator, source: []const u8) Error!Parser {
        var tokens: std.ArrayList(Token) = .empty;
        try tokens.ensureTotalCapacity(arena, source.len / 3 + 16);
        var lexer: tokenizer.Tokenizer = .{ .source = source };
        while (true) {
            const next = lexer.next();
            try tokens.append(arena, next);
            if (next.kind == .eof) break;
        }
        return .{ .arena = arena, .source = source, .tokens = tokens.items };
    }

    fn token(self: *const Parser) Token {
        return self.tokens[self.index];
    }

    fn kind(self: *const Parser) Kind {
        return self.tokens[self.index].kind;
    }

    /// The end of the last token taken.
    fn previousEnd(self: *const Parser) u32 {
        return if (self.index == 0) 0 else self.tokens[self.index - 1].end;
    }

    fn take(self: *Parser) Token {
        const current = self.tokens[self.index];
        if (current.kind != .eof) self.index += 1;
        return current;
    }

    fn accept(self: *Parser, wanted: Kind) bool {
        if (self.kind() != wanted) return false;
        self.index += 1;
        return true;
    }

    fn text(self: *const Parser, from: Token) []const u8 {
        return from.slice(self.source);
    }

    fn isDelim(self: *const Parser, index: usize, char: u8) bool {
        const current = self.tokens[@min(index, self.tokens.len - 1)];
        return current.kind == .delim and self.source[current.start] == char;
    }

    fn skipSpace(self: *Parser) void {
        while (self.kind() == .whitespace or self.kind() == .comment) self.index += 1;
    }

    fn node(self: *Parser, data: ast.Data, start: u32, end: u32) Error!*Node {
        const result = try self.arena.create(Node);
        result.* = .{ .data = data, .start = start, .end = end };
        return result;
    }

    fn comment(self: *Parser) Error!*Node {
        const current = self.take();
        const inside = self.text(current)[2..];
        return self.node(.{ .comment = std.mem.cutSuffix(u8, inside, "*/") orelse inside }, current.start, current.end);
    }

    fn stylesheet(self: *Parser) Error!*Node {
        var children: Nodes = .empty;
        while (true) switch (self.kind()) {
            .eof => break,
            .comment => try children.append(self.arena, try self.comment()),
            .at_keyword => try children.append(self.arena, try self.atrule()),
            .whitespace, .cdo, .cdc => self.index += 1,
            // Between rules, a stray `}` or `;` is part of the next one's selector.
            else => try children.append(self.arena, try self.rule(self.findBlock())),
        };
        return self.node(.{ .stylesheet = children.items }, 0, @intCast(self.source.len));
    }

    fn atrule(self: *Parser) Error!*Node {
        const keyword = self.take();
        const name = try std.ascii.allocLowerString(self.arena, self.text(keyword)[1..]);
        self.skipSpace();
        const first = self.index;
        const last = self.findEnd();
        const prelude: ?*Node = if (last == first) null else prelude: {
            // A selector, where spaces mean something else.
            if (std.mem.eql(u8, name, "scope")) break :prelude try self.raw(first, last);
            self.index = first;
            const children = try self.values(last);
            break :prelude try self.node(.{ .atrule_prelude = children }, self.tokens[first].start, self.tokens[last - 1].end);
        };
        self.index = last;
        self.skipSpace();
        const body: ?*Node = if (self.kind() == .left_curly) try self.block() else null;
        if (body == null) _ = self.accept(.semicolon);
        return self.node(.{ .atrule = .{ .name = name, .prelude = prelude, .block = body } }, keyword.start, self.previousEnd());
    }

    /// The end of what comes before the next `{`, `;` or `}`, without the
    /// spaces in front of it.
    fn findEnd(self: *const Parser) usize {
        var depth: usize = 0;
        var end = self.index;
        for (self.tokens[self.index..], self.index..) |current, i| {
            switch (current.kind) {
                .eof => break,
                .left_paren, .function, .left_square => depth += 1,
                .right_paren, .right_square => depth -|= 1,
                .left_curly, .semicolon, .right_curly => if (depth == 0) break,
                else => {},
            }
            if (current.kind != .whitespace and current.kind != .comment) end = i + 1;
        }
        return end;
    }

    /// Like `findEnd`, for what only a `{` ends.
    fn findBlock(self: *const Parser) usize {
        var depth: usize = 0;
        var end = self.index;
        for (self.tokens[self.index..], self.index..) |current, i| {
            switch (current.kind) {
                .eof => break,
                .left_paren, .function, .left_square => depth += 1,
                .right_paren, .right_square => depth -|= 1,
                .left_curly => if (depth == 0) break,
                else => {},
            }
            if (current.kind != .whitespace and current.kind != .comment) end = i + 1;
        }
        return end;
    }

    fn raw(self: *Parser, first: usize, last: usize) Error!*Node {
        if (first == last) return self.node(.{ .raw = "" }, self.tokens[first].start, self.tokens[first].start);
        const start = self.tokens[first].start;
        const end = self.tokens[last - 1].end;
        return self.node(.{ .raw = self.source[start..end] }, start, end);
    }

    /// The rule whose selector ends at `last`.
    fn rule(self: *Parser, last: usize) Error!*Node {
        const first = self.index;
        const prelude = try self.selectorList(last) orelse try self.raw(first, last);
        self.index = last;
        self.skipSpace();
        const start = self.tokens[first].start;
        if (self.kind() == .left_curly) {
            const body = try self.block();
            return self.node(.{ .rule = .{ .prelude = prelude, .block = body } }, start, body.end);
        }
        // No block follows: keep the text, so that nothing is lost.
        _ = self.accept(.semicolon);
        const end = self.previousEnd();
        if (end <= start) {
            self.index = first + 1;
            return self.raw(first, first + 1);
        }
        return self.node(.{ .raw = self.source[start..end] }, start, end);
    }

    fn block(self: *Parser) Error!*Node {
        const open = self.take();
        const children = try self.blockChildren();
        _ = self.accept(.right_curly);
        return self.node(.{ .block = children }, open.start, self.previousEnd());
    }

    fn blockChildren(self: *Parser) Error!ast.List {
        var children: Nodes = .empty;
        while (true) switch (self.kind()) {
            .eof, .right_curly => break,
            .whitespace, .semicolon => self.index += 1,
            .comment => try children.append(self.arena, try self.comment()),
            .at_keyword => try children.append(self.arena, try self.atrule()),
            else => {
                const start = self.index;
                const child = if (self.isRule()) try self.rule(self.findEnd()) else try self.declaration();
                try children.append(self.arena, child);
                if (self.index == start) self.index += 1;
            },
        };
        return children.items;
    }

    /// `a:hover { }` rather than `a: hover;`.
    fn isRule(self: *const Parser) bool {
        const current = self.token();
        if (current.kind == .ident and std.mem.startsWith(u8, self.text(current), "--")) return false;
        const end = self.findEnd();
        for (self.tokens[end..]) |after| switch (after.kind) {
            .whitespace, .comment => {},
            else => return after.kind == .left_curly,
        };
        return false;
    }

    fn declaration(self: *Parser) Error!*Node {
        const first = self.index;
        const start = self.token().start;
        // `*zoom: 1` is an old hack for Internet Explorer.
        if (self.isDelim(self.index, '*')) self.index += 1;
        const name = self.take();
        const property = self.source[start..name.end];
        self.skipSpace();
        if (name.kind != .ident or !self.accept(.colon)) {
            self.index = first;
            const last = @max(self.findEnd(), first + 1);
            self.index = last;
            return self.raw(first, last);
        }
        self.skipSpace();
        const value_first = self.index;
        const custom = std.mem.startsWith(u8, property, "--");
        const end = if (custom) self.customEnd() else self.findEnd();
        var last = end;
        const important = self.importantAt(value_first, &last);
        const as_text = custom or std.ascii.eqlIgnoreCase(property, "unicode-range");
        const value = if (as_text) try self.raw(value_first, last) else value: {
            const children = try self.values(last);
            const from = self.tokens[value_first].start;
            break :value try self.node(.{ .value = children }, from, if (last > value_first) self.tokens[last - 1].end else from);
        };
        self.index = end;
        return self.node(.{ .declaration = .{ .property = property, .value = value, .important = important } }, start, self.previousEnd());
    }

    /// A custom property may hold anything, blocks included.
    fn customEnd(self: *const Parser) usize {
        var depth: usize = 0;
        var end = self.index;
        for (self.tokens[self.index..], self.index..) |current, i| {
            switch (current.kind) {
                .eof => break,
                .left_paren, .function, .left_square, .left_curly => depth += 1,
                .right_paren, .right_square => depth -|= 1,
                .right_curly => {
                    if (depth == 0) break;
                    depth -= 1;
                },
                .semicolon => if (depth == 0) break,
                else => {},
            }
            if (current.kind != .whitespace and current.kind != .comment) end = i + 1;
        }
        return end;
    }

    /// Whether the value ends in `!important`, in which case `last` is moved
    /// in front of it.
    fn importantAt(self: *const Parser, first: usize, last: *usize) bool {
        if (last.* < first + 2) return false;
        const word = self.tokens[last.* - 1];
        if (word.kind != .ident or !std.ascii.eqlIgnoreCase(self.text(word), "important")) return false;
        var bang = last.* - 2;
        while (bang > first and (self.tokens[bang].kind == .whitespace or self.tokens[bang].kind == .comment)) bang -= 1;
        if (!self.isDelim(bang, '!')) return false;
        while (bang > first and (self.tokens[bang - 1].kind == .whitespace or self.tokens[bang - 1].kind == .comment)) bang -= 1;
        last.* = bang;
        return true;
    }

    fn values(self: *Parser, last: usize) Error!ast.List {
        var children: Nodes = .empty;
        while (self.index < last) try self.addValue(&children, last);
        return children.items;
    }

    /// Children up to `close`, which is taken.
    fn enclosed(self: *Parser, close: Kind, last: usize) Error!ast.List {
        var children: Nodes = .empty;
        while (self.index < last and self.kind() != close) try self.addValue(&children, last);
        if (self.index < last) self.index += 1;
        return children.items;
    }

    fn addValue(self: *Parser, children: *Nodes, last: usize) Error!void {
        const current = self.take();
        const word = self.text(current);
        const data: ast.Data = switch (current.kind) {
            // A comment separates what is around it.
            .whitespace, .comment => {
                if (children.items.len > 0 and children.items[children.items.len - 1].data == .whitespace) return;
                return children.append(self.arena, try self.node(.whitespace, current.start, current.end));
            },
            .number => .{ .number = word },
            .percentage => .{ .percentage = word[0 .. word.len - 1] },
            .dimension => dimension: {
                const length = tokenizer.numberLength(word);
                break :dimension .{ .dimension = .{ .value = word[0..length], .unit = word[length..] } };
            },
            .ident => .{ .identifier = word },
            .string => .{ .string = quoted(word) },
            .url => .{ .url = .{
                .text = std.mem.trim(u8, std.mem.cutSuffix(u8, word[4..], ")") orelse word[4..], " \t\n\r\x0c"),
                .quote = null,
            } },
            .hash => .{ .hash = word[1..] },
            .comma, .colon, .delim => .{ .operator = word },
            .left_paren => .{ .parentheses = try self.enclosed(.right_paren, last) },
            .left_square => .{ .brackets = try self.enclosed(.right_square, last) },
            .function => function: {
                const inside = try self.enclosed(.right_paren, last);
                const name = word[0 .. word.len - 1];
                if (std.ascii.eqlIgnoreCase(name, "url")) if (onlyString(inside)) |string|
                    break :function .{ .url = .{ .text = string.data.string.text, .quote = string.data.string.quote } };
                break :function .{ .function = .{ .name = name, .children = inside } };
            },
            else => .{ .raw = word },
        };
        try children.append(self.arena, try self.node(data, current.start, self.previousEnd()));
    }

    fn onlyString(children: ast.List) ?*Node {
        var found: ?*Node = null;
        for (children) |child| switch (child.data) {
            .whitespace => {},
            .string => found = if (found == null) child else return null,
            else => return null,
        };
        return found;
    }

    /// Null when something in it is not a selector.
    fn selectorList(self: *Parser, last: usize) Error!?*Node {
        const start = self.token().start;
        var children: Nodes = .empty;
        while (true) {
            try children.append(self.arena, try self.selector(last) orelse return null);
            if (self.index >= last or !self.accept(.comma)) break;
        }
        if (self.index < last) return null;
        return try self.node(.{ .selector_list = children.items }, start, self.tokens[last - 1].end);
    }

    fn selector(self: *Parser, last: usize) Error!?*Node {
        var children: Nodes = .empty;
        while (self.index < last and (self.kind() == .whitespace or self.kind() == .comment)) self.index += 1;
        if (self.index >= last) return null;
        const start = self.token().start;
        var end = start;
        var spaced = false;
        while (self.index < last and self.kind() != .comma) {
            const current = self.token();
            if (current.kind == .whitespace or current.kind == .comment) {
                spaced = spaced or current.kind == .whitespace;
                self.index += 1;
                continue;
            }
            // `a/**/b` is two names in a row, not `ab`.
            const apart = current.kind == .ident and self.index > 0 and self.tokens[self.index - 1].kind == .comment;
            if (apart and !spaced and children.items.len > 0 and children.items[children.items.len - 1].data != .combinator) return null;
            const char = self.source[current.start];
            const column = self.isDelim(self.index, '|') and self.isDelim(self.index + 1, '|');
            if (column or (current.kind == .delim and (char == '>' or char == '+' or char == '~'))) {
                self.index += if (column) 2 else 1;
                try children.append(self.arena, try self.node(.{ .combinator = self.source[current.start..self.previousEnd()] }, current.start, self.previousEnd()));
                spaced = false;
                end = self.previousEnd();
                continue;
            }
            if (spaced and children.items.len > 0 and children.items[children.items.len - 1].data != .combinator)
                try children.append(self.arena, try self.node(.{ .combinator = " " }, end, current.start));
            spaced = false;
            const data = try self.compound(last) orelse return null;
            end = self.previousEnd();
            try children.append(self.arena, try self.node(data, current.start, end));
        }
        if (children.items.len == 0) return null;
        return try self.node(.{ .selector = children.items }, start, end);
    }

    /// One part of a compound selector.
    fn compound(self: *Parser, last: usize) Error!?ast.Data {
        const current = self.take();
        switch (current.kind) {
            // Percentages are the selectors of `@keyframes`.
            .percentage => return .{ .type_selector = self.text(current) },
            .hash => return .{ .id_selector = self.text(current)[1..] },
            .ident => return .{ .type_selector = self.namespaced(current, last) },
            .delim => switch (self.source[current.start]) {
                '*', '|' => return .{ .type_selector = self.namespaced(current, last) },
                '&' => return .nesting_selector,
                '.' => {
                    if (self.index >= last or self.kind() != .ident) return null;
                    return .{ .class_selector = self.text(self.take()) };
                },
                else => return null,
            },
            .colon => {
                const element = self.index < last and self.accept(.colon);
                if (self.index >= last) return null;
                const name = self.take();
                const function: ast.Data.Function = switch (name.kind) {
                    .ident => .{ .name = self.text(name), .children = null },
                    .function => .{
                        .name = self.text(name)[0 .. self.text(name).len - 1],
                        .children = try self.pseudoArguments(self.text(name)[0 .. self.text(name).len - 1], last) orelse return null,
                    },
                    else => return null,
                };
                return if (element) .{ .pseudo_element_selector = function } else .{ .pseudo_class_selector = function };
            },
            .left_square => return self.attribute(last),
            else => return null,
        }
    }

    /// `svg|rect`, `*|*` or `|a`; most often just the one token.
    fn namespaced(self: *Parser, first: Token, last: usize) []const u8 {
        const bar = if (self.isDelimToken(first, '|')) self.index - 1 else self.index;
        if (bar < last and self.isDelim(bar, '|') and bar + 1 < last) {
            const local = self.tokens[bar + 1];
            if (local.kind == .ident or self.isDelim(bar + 1, '*')) self.index = bar + 2;
        }
        return self.source[first.start..self.previousEnd()];
    }

    fn isDelimToken(self: *const Parser, current: Token, char: u8) bool {
        return current.kind == .delim and self.source[current.start] == char;
    }

    fn pseudoArguments(self: *Parser, name: []const u8, last: usize) Error!?ast.List {
        if (std.ascii.eqlIgnoreCase(name, "nth-child") or std.ascii.eqlIgnoreCase(name, "nth-last-child")) return self.nthArguments(last);
        if (!selector_functions.has(name)) return try self.enclosed(.right_paren, last);
        var depth: usize = 0;
        const close = for (self.tokens[self.index..last], self.index..) |current, i| switch (current.kind) {
            .left_paren, .function => depth += 1,
            .right_paren => {
                if (depth == 0) break i;
                depth -= 1;
            },
            else => {},
        } else return null;
        const list = try self.selectorList(self.trimmed(close)) orelse return null;
        self.index = close + 1;
        return try self.arena.dupe(*Node, &.{list});
    }

    /// `2n + 1`, or `2n + 1 of .a, .b`.
    fn nthArguments(self: *Parser, last: usize) Error!?ast.List {
        var children: Nodes = .empty;
        while (self.index < last and self.kind() != .right_paren) {
            const is_of = self.kind() == .ident and std.ascii.eqlIgnoreCase(self.text(self.token()), "of");
            try self.addValue(&children, last);
            if (!is_of) continue;
            try children.append(self.arena, try self.node(.whitespace, self.previousEnd(), self.previousEnd()));
            const list = try self.pseudoArguments("is", last) orelse return null;
            try children.appendSlice(self.arena, list);
            return children.items;
        }
        if (self.index < last) self.index += 1;
        return children.items;
    }

    fn trimmed(self: *const Parser, end: usize) usize {
        var last = end;
        while (last > self.index and (self.tokens[last - 1].kind == .whitespace or self.tokens[last - 1].kind == .comment)) last -= 1;
        return last;
    }

    fn attribute(self: *Parser, last: usize) Error!?ast.Data {
        self.skipSpace();
        const name_start = self.token().start;
        var name_end = name_start;
        while (self.kind() == .ident or self.isDelim(self.index, '|') or self.isDelim(self.index, '*')) {
            if (self.isDelim(self.index + 1, '=') and self.kind() == .delim) break;
            name_end = self.take().end;
        }
        if (name_end == name_start) return null;
        self.skipSpace();
        var matcher: ?[]const u8 = null;
        var value: ?*Node = null;
        var flags: ?[]const u8 = null;
        if (self.kind() == .delim) {
            const start = self.take().start;
            if (self.source[start] != '=' and !self.isDelim(self.index, '=')) return null;
            if (self.source[start] != '=') self.index += 1;
            matcher = self.source[start..self.previousEnd()];
            self.skipSpace();
            const current = self.take();
            const word = self.text(current);
            value = try self.node(switch (current.kind) {
                .string => .{ .string = quoted(word) },
                .ident => .{ .identifier = word },
                else => return null,
            }, current.start, current.end);
            self.skipSpace();
            if (self.kind() == .ident) flags = self.text(self.take());
            self.skipSpace();
        }
        if (self.index >= last or !self.accept(.right_square)) return null;
        return .{ .attribute_selector = .{
            .name = try self.node(.{ .identifier = self.source[name_start..name_end] }, name_start, name_end),
            .matcher = matcher,
            .value = value,
            .flags = flags,
        } };
    }
};

fn quoted(word: []const u8) @FieldType(ast.Data, "string") {
    const closed = word.len > 1 and word[word.len - 1] == word[0];
    return .{ .text = word[1 .. word.len - @intFromBool(closed)], .quote = word[0] };
}
