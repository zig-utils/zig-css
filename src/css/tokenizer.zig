//! CSS tokens, as CSS Syntax Level 3 defines them. Tokens are slices of the
//! source; nothing is allocated.

const std = @import("std");

pub const Kind = enum {
    ident,
    function,
    at_keyword,
    hash,
    string,
    bad_string,
    /// `url(...)` without quotes.
    url,
    bad_url,
    delim,
    number,
    percentage,
    dimension,
    whitespace,
    comment,
    colon,
    semicolon,
    comma,
    left_square,
    right_square,
    left_paren,
    right_paren,
    left_curly,
    right_curly,
    cdo,
    cdc,
    eof,
};

pub const Token = struct {
    kind: Kind,
    start: u32,
    end: u32,

    pub fn slice(self: Token, source: []const u8) []const u8 {
        return source[self.start..self.end];
    }
};

/// `source` with everything closed that is still open where it ends, the way
/// a browser reads it. Text can then follow it without becoming part of it.
pub fn complete(arena: std.mem.Allocator, source: []const u8) std.mem.Allocator.Error![]const u8 {
    var open: std.ArrayList(u8) = .empty;
    var lexer: Tokenizer = .{ .source = source };
    var last: Token = .{ .kind = .eof, .start = 0, .end = 0 };
    while (true) {
        const token = lexer.next();
        if (token.kind == .eof) break;
        last = token;
        const closer: u8 = if (open.items.len > 0) open.items[open.items.len - 1] else 0;
        const in_value = closer == ')' or closer == ']';
        switch (token.kind) {
            .function, .left_paren => try open.append(arena, ')'),
            .left_square => try open.append(arena, ']'),
            // In parentheses, braces are like any other character.
            .left_curly => if (!in_value) try open.append(arena, '}'),
            .right_paren, .right_square => if (in_value) {
                _ = open.pop();
            },
            .right_curly => if (closer == '}') {
                _ = open.pop();
            },
            else => {},
        }
    }
    const text = last.slice(source);
    const escaping = endsInBackslash(text);
    const ending: []const u8 = switch (last.kind) {
        .comment => if (text.len >= 4 and std.mem.endsWith(u8, text, "*/")) "" else "*/",
        .string => if (isClosedString(text)) "" else text[0..1],
        .url => if (std.mem.endsWith(u8, text, ")") and !endsInBackslash(text[0 .. text.len - 1])) "" else if (escaping) replacement ++ ")" else ")",
        .bad_url => if (std.mem.endsWith(u8, text, ")")) "" else ")",
        else => if (escaping) replacement else "",
    };
    if (ending.len == 0 and open.items.len == 0) return source;
    // An escaped end of file is nothing in a string.
    const end = source.len - @intFromBool(last.kind == .string and ending.len > 0 and escaping);
    std.mem.reverse(u8, open.items);
    return std.mem.concat(arena, u8, &.{ source[0..end], ending, open.items });
}

/// U+FFFD, which an escaped end of file stands for.
const replacement = "\u{FFFD}";

/// Whether `text` ends in a backslash that is not itself escaped.
fn endsInBackslash(text: []const u8) bool {
    const slashes = text.len - std.mem.trimEnd(u8, text, "\\").len;
    return slashes % 2 == 1;
}

/// Whether the string `text`, which starts with its quote, also ends with it.
fn isClosedString(text: []const u8) bool {
    return text.len >= 2 and text[text.len - 1] == text[0] and !endsInBackslash(text[0 .. text.len - 1]);
}

/// Whether only the end of the line kept what follows `word`, a single token,
/// from becoming part of it: a string without its closing quote, or a backslash.
pub fn needsNewline(word: []const u8) bool {
    if (word.len == 0) return false;
    return switch (word[0]) {
        '"', '\'' => !isClosedString(word),
        '\\' => word.len == 1,
        else => false,
    };
}

/// Whether `text` can stand inside a declaration or a selector without
/// changing where that ends.
pub fn isSelfContained(text: []const u8) bool {
    var buffer: [64]Kind = undefined;
    var open: std.ArrayList(Kind) = .initBuffer(&buffer);
    var lexer: Tokenizer = .{ .source = text };
    while (true) {
        const token = lexer.next();
        const word = token.slice(text);
        const closer: Kind = switch (token.kind) {
            .eof => return open.items.len == 0,
            .function, .left_paren => .right_paren,
            .left_square => .right_square,
            .left_curly => .right_curly,
            .right_paren, .right_square, .right_curly => {
                if (open.pop() != token.kind) return false;
                continue;
            },
            .semicolon => if (open.items.len == 0) return false else continue,
            .bad_string, .bad_url => return false,
            .string => if (!isClosedString(word)) return false else continue,
            .url => if (!std.mem.endsWith(u8, word, ")") or endsInBackslash(word[0 .. word.len - 1])) return false else continue,
            .comment => if (word.len < 4 or !std.mem.endsWith(u8, word, "*/")) return false else continue,
            else => if (endsInBackslash(word)) return false else continue,
        };
        open.appendBounded(closer) catch return false;
    }
}

const byte_order_mark = "\u{FEFF}";

/// `text` without the mark some editors put at the start of a file.
pub fn skipMark(text: anytype) @TypeOf(text) {
    return if (std.mem.startsWith(u8, text, byte_order_mark)) text[byte_order_mark.len..] else text;
}

pub const Tokenizer = struct {
    source: []const u8,
    index: usize = 0,

    pub fn next(self: *Tokenizer) Token {
        if (self.index == 0) self.index = self.source.len - skipMark(self.source).len;
        const start = self.index;
        const kind = self.scan();
        return .{ .kind = kind, .start = @intCast(start), .end = @intCast(self.index) };
    }

    fn at(self: *const Tokenizer, offset: usize) u8 {
        const i = self.index + offset;
        return if (i < self.source.len) self.source[i] else 0;
    }

    fn single(self: *Tokenizer, kind: Kind) Kind {
        self.index += 1;
        return kind;
    }

    fn scan(self: *Tokenizer) Kind {
        const source = self.source;
        if (self.index >= source.len) return .eof;
        const c = source[self.index];
        switch (c) {
            ' ', '\t', '\n', '\r', 0x0c => {
                while (self.index < source.len and isWhitespace(source[self.index])) self.index += 1;
                return .whitespace;
            },
            '/' => {
                if (self.at(1) != '*') return self.single(.delim);
                self.index = if (std.mem.findPos(u8, source, self.index + 2, "*/")) |end| end + 2 else source.len;
                return .comment;
            },
            '"', '\'' => return self.string(c),
            '#' => {
                if (!isName(self.at(1)) and !self.escapes(1)) return self.single(.delim);
                self.index += 1;
                self.name();
                return .hash;
            },
            '+', '.' => return if (self.startsNumber()) self.number() else self.single(.delim),
            '-' => {
                if (self.startsNumber()) return self.number();
                if (std.mem.startsWith(u8, source[self.index..], "-->")) {
                    self.index += 3;
                    return .cdc;
                }
                return if (self.startsIdent(0)) self.identLike() else self.single(.delim);
            },
            '<' => {
                if (!std.mem.startsWith(u8, source[self.index..], "<!--")) return self.single(.delim);
                self.index += 4;
                return .cdo;
            },
            '@' => {
                if (!self.startsIdent(1)) return self.single(.delim);
                self.index += 1;
                self.name();
                return .at_keyword;
            },
            '\\' => return if (self.escapes(0)) self.identLike() else self.single(.delim),
            '0'...'9' => return self.number(),
            ':' => return self.single(.colon),
            ';' => return self.single(.semicolon),
            ',' => return self.single(.comma),
            '[' => return self.single(.left_square),
            ']' => return self.single(.right_square),
            '(' => return self.single(.left_paren),
            ')' => return self.single(.right_paren),
            '{' => return self.single(.left_curly),
            '}' => return self.single(.right_curly),
            else => return if (isNameStart(c)) self.identLike() else self.single(.delim),
        }
    }

    fn string(self: *Tokenizer, quote: u8) Kind {
        self.index += 1;
        while (self.index < self.source.len) {
            const c = self.source[self.index];
            if (c == quote) return self.single(.string);
            if (newlineLength(self.source[self.index..]) > 0) return .bad_string;
            self.index += 1;
            if (c == '\\' and self.index < self.source.len) self.index += @max(newlineLength(self.source[self.index..]), 1);
        }
        // The end of the file closes a string.
        return .string;
    }

    fn number(self: *Tokenizer) Kind {
        self.index += numberLength(self.source[self.index..]);
        if (self.at(0) == '%') return self.single(.percentage);
        if (!self.startsIdent(0)) return .number;
        self.name();
        return .dimension;
    }

    fn identLike(self: *Tokenizer) Kind {
        const start = self.index;
        self.name();
        if (self.at(0) != '(') return .ident;
        const is_url = std.ascii.eqlIgnoreCase(self.source[start..self.index], "url");
        self.index += 1;
        if (!is_url) return .function;
        const rest = std.mem.trimStart(u8, self.source[self.index..], " \t\n\r\x0c");
        if (rest.len > 0 and (rest[0] == '"' or rest[0] == '\'')) return .function;

        self.index = self.source.len - rest.len;
        while (self.index < self.source.len) {
            const c = self.source[self.index];
            if (c == ')') return self.single(.url);
            if (isWhitespace(c)) {
                while (self.index < self.source.len and isWhitespace(self.source[self.index])) self.index += 1;
                if (self.at(0) == ')') return self.single(.url);
                if (self.index < self.source.len) return self.badUrl();
            } else if (c == '"' or c == '\'' or c == '(' or (c == '\\' and newlineLength(self.source[self.index + 1 ..]) > 0)) {
                return self.badUrl();
            } else {
                self.index += if (c == '\\' and self.index + 1 < self.source.len) 2 else 1;
            }
        }
        return .url;
    }

    fn badUrl(self: *Tokenizer) Kind {
        self.index = if (std.mem.findScalarPos(u8, self.source, self.index, ')')) |end| end + 1 else self.source.len;
        return .bad_url;
    }

    fn name(self: *Tokenizer) void {
        while (self.index < self.source.len) {
            if (isName(self.source[self.index])) {
                self.index += 1;
            } else if (self.escapes(0)) {
                self.index += 2;
                // `\32 xl`: hex digits take the space after them along.
                if (!std.ascii.isHex(self.source[self.index - 1])) continue;
                var length: usize = 1;
                while (length < 6 and std.ascii.isHex(self.at(0))) : (length += 1) self.index += 1;
                self.index += spaceLength(self.source[self.index..]);
            } else return;
        }
    }

    fn escapes(self: *const Tokenizer, offset: usize) bool {
        return self.at(offset) == '\\' and self.index + offset + 1 < self.source.len and newlineLength(self.source[self.index + offset + 1 ..]) == 0;
    }

    fn startsIdent(self: *const Tokenizer, offset: usize) bool {
        const c = self.at(offset);
        if (c == '-') return isNameStart(self.at(offset + 1)) or self.at(offset + 1) == '-' or self.escapes(offset + 1);
        return isNameStart(c) or self.escapes(offset);
    }

    fn startsNumber(self: *const Tokenizer) bool {
        return numberLength(self.source[self.index..]) > 0;
    }
};

/// How much of `text` is a number, including its sign and exponent.
pub fn numberLength(text: []const u8) usize {
    var i: usize = 0;
    if (i < text.len and (text[i] == '+' or text[i] == '-')) i += 1;
    const integer = digits(text[i..]);
    i += integer;
    var fraction: usize = 0;
    if (i < text.len and text[i] == '.') fraction = digits(text[i + 1 ..]);
    if (fraction > 0) i += fraction + 1;
    if (integer + fraction == 0) return 0;
    if (i < text.len and (text[i] == 'e' or text[i] == 'E')) {
        const sign: usize = @intFromBool(i + 1 < text.len and (text[i + 1] == '+' or text[i + 1] == '-'));
        const exponent = digits(text[@min(i + 1 + sign, text.len)..]);
        if (exponent > 0) i += 1 + sign + exponent;
    }
    return i;
}

fn digits(text: []const u8) usize {
    for (text, 0..) |c, i| if (!std.ascii.isDigit(c)) return i;
    return text.len;
}

/// How long the line ending at the start of `text` is; 0 when there is none.
pub fn newlineLength(text: []const u8) usize {
    if (std.mem.startsWith(u8, text, "\r\n")) return 2;
    return @intFromBool(text.len > 0 and (text[0] == '\n' or text[0] == '\r' or text[0] == 0x0c));
}

/// How much of `text` belongs to a numeric escape in front of it: one space.
pub fn spaceLength(text: []const u8) usize {
    return @max(newlineLength(text), @intFromBool(text.len > 0 and isWhitespace(text[0])));
}

pub fn isWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0c;
}

/// Whether text that ends in `a` has to be kept apart from `b`, so that they
/// are not read as one token.
pub fn joins(a: u8, b: []const u8) bool {
    if (std.ascii.isDigit(a)) {
        if (b[0] == '.' or b[0] == '%') return true;
        // As in `U+25-50`; `1--x` would be a dimension.
        if (b[0] == '-' and b.len > 1 and std.ascii.isDigit(b[1])) return false;
    }
    return isName(a) and (isName(b[0]) or b[0] == '(');
}

test joins {
    try std.testing.expect(joins('0', ".5px") and joins('a', "b") and joins('1', "--x") and joins('a', "("));
    try std.testing.expect(!joins('5', "-50") and !joins(')', "a") and !joins('a', ","));
}

fn isNameStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c >= 0x80;
}

fn isName(c: u8) bool {
    return isNameStart(c) or std.ascii.isDigit(c) or c == '-';
}

fn expectKinds(source: []const u8, expected: []const Kind) !void {
    var tokenizer: Tokenizer = .{ .source = source };
    for (expected) |kind| try std.testing.expectEqual(kind, tokenizer.next().kind);
    try std.testing.expectEqual(.eof, tokenizer.next().kind);
}

test "line endings" {
    for ([_][]const u8{ "\n", "\r\n", "\r", "\x0c" }) |newline| {
        var buffer: [16]u8 = undefined;
        // A backslash continues a string, and is nothing special elsewhere.
        try expectKinds(try std.fmt.bufPrint(&buffer, "'a\\{s}b'c", .{newline}), &.{ .string, .ident });
        try expectKinds(try std.fmt.bufPrint(&buffer, "'a{s}b", .{newline}), &.{ .bad_string, .whitespace, .ident });
        try expectKinds(try std.fmt.bufPrint(&buffer, "a\\{s}b", .{newline}), &.{ .ident, .delim, .whitespace, .ident });
        try expectKinds(try std.fmt.bufPrint(&buffer, "\\31{s}b", .{newline}), &.{.ident});
    }
}

test "tokens" {
    try expectKinds("a{b:1.5e3px -2% +.5}", &.{ .ident, .left_curly, .ident, .colon, .dimension, .whitespace, .percentage, .whitespace, .number, .right_curly });
    try expectKinds("@media --x -y -->", &.{ .at_keyword, .whitespace, .ident, .whitespace, .ident, .whitespace, .cdc });
    try expectKinds("url( a.png ) url('a') url(a b)", &.{ .url, .whitespace, .function, .string, .right_paren, .whitespace, .bad_url });
    try expectKinds(".\\32 xl\\:p-4 #a \"\\\"\" /**/", &.{ .delim, .ident, .whitespace, .hash, .whitespace, .string, .whitespace, .comment });
    try expectKinds("'a", &.{.string});
    try expectKinds("/* a", &.{.comment});
}

test complete {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "a{b:c}", "a{b:c}" },
        .{ "a{b:c", "a{b:c}" },
        .{ "a{'x", "a{'x'}" },
        .{ "a{'x\\", "a{'x'}" },
        .{ "a{'x\\'", "a{'x\\''}" },
        .{ "a{b:url(x", "a{b:url(x)}" },
        .{ "a{b:f([1", "a{b:f([1])}" },
        .{ "a{(}", "a{(})}" },
        .{ "a{b\\", "a{b\\\u{FFFD}}" },
        .{ "/* x", "/* x*/" },
        .{ "'x'", "'x'" },
    }) |case| try std.testing.expectEqualStrings(case[1], try complete(arena.allocator(), case[0]));
}

test isSelfContained {
    for ([_][]const u8{ "", "a:b", "'a;b'", "url(data:image/png;base64,x)", "f([1]{;})", "\\;", "a\\_b" }) |text| try std.testing.expect(isSelfContained(text));
    for ([_][]const u8{ ";", "&quot;x", "'a", "'a\\'", "url(a", "(", ")", "([)]", "}", "/*", "a\\" }) |text| try std.testing.expect(!isSelfContained(text));
}
