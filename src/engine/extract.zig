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
    var scanner: Scanner = .{ .classes = classes, .options = &options, .patience = content.len *| 32 +| 1024 };
    try scanner.classAttributes(content);
    if (options.code_strings) {
        try scanner.classCalls(content);
        try scanner.codeStrings(content);
    }
    if (options.attributes) |attribute_options| try attributes.extract(classes, content, attribute_options);
}

const Scanner = struct {
    classes: *Classes,
    options: *const Options,
    /// How many more characters may be looked at for the end of something. In
    /// text that only resembles code every bracket may be one that never
    /// closes; looking for all of them to the end of a large file takes minutes.
    patience: usize,

    /// Count `length` characters as looked at. False when that was too many.
    fn spend(self: *Scanner, length: usize) bool {
        self.patience -|= length;
        return self.patience > 0;
    }

    /// `class="..."`, `className={...}`, `class:list={...}`, `:class="..."`,
    /// `inputClassName="..."`, `class: "..."`, `:class => [...]`, and the ones
    /// that hold a single class, `class:flex={on}` and `[class.flex]="on"`.
    fn classAttributes(self: *Scanner, content: []const u8) Error!void {
        var tags: Tags = .{ .content = content };
        var from: usize = 0;
        while (std.ascii.findIgnoreCasePos(content, from, "class")) |at| {
            const previous = from;
            from = at + "class".len;
            const spelling = content[at..from];
            const lowercase = std.mem.eql(u8, spelling, "class");
            if (!lowercase and !std.mem.eql(u8, spelling, "Class") and !std.mem.eql(u8, spelling, "CLASS")) continue;
            const before = if (at > 0) content[at - 1] else 0;
            // `subclass` is a word of its own, `inputClass` and `enter-class` are not.
            if (lowercase and (isAlphanumeric(before) or before == '$')) continue;
            var start = at;
            while (start > previous and (isNameCharacter(content[start - 1]) or content[start - 1] == ':')) start -= 1;
            const prefix = content[start..at];

            const after = content[from..];
            if (std.mem.startsWith(u8, after, "List.")) {
                const open = from + "List.".len + nameLength(after["List.".len..]);
                if (open < content.len and content[open] == '(') if (self.closing(content, open)) |end| {
                    try self.expression(content[open + 1 .. end]);
                    from = end + 1;
                };
                continue;
            }
            // Blade's `@class(['flex', 'grid' => $on])`
            if (before == '@' and std.mem.startsWith(u8, after, "(")) {
                const end = self.closing(content, from) orelse continue;
                try self.expression(content[from + 1 .. end]);
                from = end + 1;
                continue;
            }
            const alone = prefix.len == 0;
            if (alone and before == '[' and std.mem.startsWith(u8, after, ".")) {
                const end = self.closing(content, at - 1) orelse continue;
                try self.words(content[from + 1 .. end], .expression);
                from = end + 1;
                continue;
            }
            if (alone and std.mem.startsWith(u8, after, ":") and !std.mem.startsWith(u8, after, ":list") and tags.enclose(at)) {
                const name = after[1..][0..self.directiveLength(after[1..])];
                if (name.len > 0) {
                    try self.words(name, .expression);
                    from += 1 + name.len;
                    continue;
                }
            }

            var rest = after;
            const suffix = for ([_][]const u8{ "Names", "Name", "es", ":list", "List" }) |suffix| {
                const remaining = std.mem.cutPrefix(u8, rest, suffix) orelse continue;
                // Solid's `classList={{ flex: on }}`
                if (std.mem.eql(u8, suffix, "List") and !std.mem.startsWith(u8, remaining, "=")) continue;
                rest = remaining;
                break suffix;
            } else "";
            // `[class]`, `[ngClass]`, `"class": ...`, `setAttribute('class', ...)`
            const bracketed = start > 0 and content[start - 1] == '[' and std.mem.startsWith(u8, rest, "]");
            const quoted = start > 0 and rest.len > 0 and (rest[0] == '"' or rest[0] == '\'') and content[start - 1] == rest[0];
            if (bracketed or quoted) rest = rest[1..];
            var bound = bracketed or std.mem.findScalar(u8, prefix, ':') != null or std.mem.eql(u8, prefix, "x-") or std.mem.eql(u8, prefix, "ng-");
            const tight = rest.len > 1 and rest[0] == '=' and rest[1] != '>' and !isSpace(rest[1]);
            rest = std.mem.trimStart(u8, rest, &std.ascii.whitespace);
            // Ruby's `:class => "flex"` is not an expression, unlike `:class="..."`.
            if (std.mem.startsWith(u8, rest, "=>")) bound = false;
            if (std.mem.startsWith(u8, rest, "==")) continue;
            rest = for ([_][]const u8{ "=>", "=", "+=", ":", "," }) |separator| {
                const value = std.mem.cutPrefix(u8, rest, separator) orelse continue;
                if (separator[0] == ',' and !quoted) continue;
                break value;
            } else continue;
            rest = std.mem.trimStart(u8, rest, &std.ascii.whitespace);
            // Lit's `class=${classMap({ flex: on })}`
            if (std.mem.startsWith(u8, rest, "${")) rest = rest[1..];
            if (rest.len == 0) continue;

            const value_start = content.len - rest.len;
            switch (rest[0]) {
                '"', '\'' => {
                    const end = self.attributeEnd(rest) orelse continue;
                    const value = rest[1..end];
                    if (!bound) try self.markup(value);
                    if (bound or std.mem.findAny(u8, value, "\"'`") != null) try self.expression(value);
                    from = value_start + end + 1;
                },
                '`' => {
                    const literal = try self.readLiteral(content, value_start, .expression) orelse continue;
                    try self.words(literal.text, .expression);
                    from = literal.end;
                },
                '{', '[', '(' => {
                    const end = self.closing(rest, 0) orelse continue;
                    try self.expression(rest[1..end]);
                    from = value_start + end + 1;
                },
                // `"<p class=\"flex\">"`
                '\\' => {
                    if (rest.len < 2 or (rest[1] != '"' and rest[1] != '\'') or self.patience == 0) continue;
                    const end = std.mem.findPos(u8, rest, 2, rest[0..2]);
                    if (!self.spend(end orelse rest.len)) continue;
                    try self.markup(rest[2 .. end orelse continue]);
                    from = value_start + end.? + 2;
                },
                // `<p class=flex>`
                else => if (tight and tags.enclose(at)) {
                    const value = rest[0 .. std.mem.findAny(u8, rest, ">\"'`" ++ std.ascii.whitespace) orelse rest.len];
                    try self.words(value, .markup);
                    from = value_start + value.len;
                } else if (std.mem.eql(u8, suffix, "Name")) {
                    // `el.className = open ? 'flex' : 'hidden'`
                    const end = self.expressionEnd(content, value_start);
                    try self.expression(content[value_start..end]);
                    from = end;
                },
            }
        }
    }

    /// The arguments of functions that only take classes, as in `cn('flex')`,
    /// `` tw`flex` ``, `` tw.p`flex` `` and `` tw(Link)`flex` ``.
    fn classCalls(self: *Scanner, content: []const u8) Error!void {
        var from: usize = 0;
        while (std.mem.findAnyPos(u8, content, from, "(`")) |at| {
            from = at + 1;
            var start = at;
            while (start > 0 and (isAlphanumeric(content[start - 1]) or content[start - 1] == '_' or content[start - 1] == '$')) start -= 1;
            const name = content[start..at];
            const tagged = content[at] == '`' and (isStyled(content[0..at]) or (start >= 3 and std.mem.eql(u8, content[start - 3 .. start], "tw.") and !(start > 3 and isWordCharacter(content[start - 4]))));
            if (!tagged and !class_functions.has(name)) continue;
            // The classes in `` tw(Link)`flex` `` come after the call.
            if (content[at] == '(' and std.mem.eql(u8, name, "tw")) {
                const end = at + 1 + nameEnd(content[at + 1 ..]);
                if (std.mem.startsWith(u8, content[end..], ")`")) continue;
            }
            if (content[at] == '`') {
                const literal = try self.readLiteral(content, at, .expression) orelse continue;
                try self.words(literal.text, .expression);
                from = literal.end;
            } else if (self.closing(content, at)) |end| {
                try self.expression(content[at + 1 .. end]);
                from = end + 1;
            }
        }
    }

    /// The quote that ends the attribute value starting with one. Code in between
    /// may have quotes of its own.
    fn attributeEnd(self: *Scanner, text: []const u8) ?usize {
        if (self.patience == 0) return std.mem.findScalarPos(u8, text, 1, text[0]);
        var i: usize = 1;
        outer: while (i < text.len) {
            if (text[i] == text[0]) return i;
            for (holes) |hole| if (std.mem.startsWith(u8, text[i..], hole[0])) {
                const end = std.mem.findPos(u8, text, i + hole[0].len, hole[1]);
                if (!self.spend((end orelse text.len) - i)) return null;
                i = (end orelse continue) + hole[1].len;
                continue :outer;
            };
            // Svelte's `{on ? "a" : "b"}` and Razor's `@(on ? "a" : "b")`
            const embedded = (text[i] == '{' and (i == 1 or isSpace(text[i - 1]))) or (text[i] == '(' and text[i - 1] == '@');
            if (embedded) if (self.closing(text, i)) |end| if (std.mem.findScalar(u8, text[i..end], '\n') == null) {
                i = end;
            };
            i += 1;
        }
        _ = self.spend(text.len);
        return null;
    }

    /// The class in `class:hover:w-[calc(1px+2px)]={on}`.
    fn directiveLength(self: *Scanner, text: []const u8) usize {
        if (self.patience == 0) return 0;
        var depth: usize = 0;
        for (text, 0..) |c, i| switch (c) {
            '[' => depth += 1,
            ']' => depth -|= 1,
            '=', '>', '{', '"', '\'', ' ', '\t', '\r', '\n' => if (depth == 0) return i,
            else => {},
        };
        _ = self.spend(text.len);
        return text.len;
    }

    /// The last character of the string or comment at `start`, or `start` when
    /// nothing closes it.
    fn skip(self: *Scanner, text: []const u8, start: usize) usize {
        if (self.patience == 0) return start;
        const slash = text[start] == '/';
        if (if (slash) commentEnd(text, start) else stringEnd(text, start)) |end| return end;
        // It took reading everything to find out that nothing closes it.
        if (!slash or std.mem.startsWith(u8, text[start..], "/*")) _ = self.spend(text.len - start);
        return start;
    }

    /// What closes the bracket at `open`, ignoring those in strings and comments.
    fn closing(self: *Scanner, text: []const u8, open: usize) ?usize {
        if (self.patience == 0) return null;
        var i = open;
        defer _ = self.spend(@min(i, text.len) - open);
        const opener = text[open];
        const closer: u8 = switch (opener) {
            '(' => ')',
            '[' => ']',
            else => '}',
        };
        var depth: usize = 0;
        while (i < text.len) : (i += 1) switch (text[i]) {
            // An apostrophe in text is not a string.
            '"', '\'', '`' => i = self.skip(text, i),
            '/' => i = self.skip(text, i),
            else => |c| if (c == opener) {
                depth += 1;
            } else if (c == closer) {
                depth -= 1;
                if (depth == 0) return i;
            },
        };
        return null;
    }

    /// Where the expression at `start` ends that no bracket or quote encloses.
    fn expressionEnd(self: *Scanner, text: []const u8, start: usize) usize {
        var i = start;
        while (i < text.len) : (i += 1) switch (text[i]) {
            '"', '\'', '`' => i = self.skip(text, i),
            '(', '[', '{' => i = self.closing(text, i) orelse i,
            ',', ';', '\n', ')', ']', '}', '<', '>' => return i,
            else => {},
        };
        return i;
    }

    /// Plain attribute text, which a template may have put expressions into.
    fn markup(self: *Scanner, value: []const u8) Error!void {
        const text = try self.classes.arena.dupe(u8, value);
        for (holes) |hole| blankHoles(text, hole[0], hole[1]);
        std.mem.replaceScalar(u8, text, '`', ' ');
        try self.words(text, .markup);
        // `class="[&amp;>p]:m-1"` is how HTML writes `[&>p]:m-1`.
        if (std.mem.findScalar(u8, text, '&') != null) try self.words(try decodeEntities(self.classes.arena, text), .markup);
    }

    /// The string literals of an expression, and the names in `{ flex: on }`.
    fn expression(self: *Scanner, text: []const u8) Error!void {
        var i: usize = 0;
        while (i < text.len) {
            switch (text[i]) {
                '"', '\'', '`' => {
                    const literal = try self.readLiteral(text, i, .expression) orelse {
                        i += 1;
                        continue;
                    };
                    // `variant === 'block'` asks about a word, it does not name a class.
                    if (!isCompared(text, i, literal.end)) try self.words(literal.text, .expression);
                    i = literal.end;
                },
                '/' => i = self.skip(text, i) + 1,
                // The quotes in `content-['x']` belong to the class.
                '[' => i = if (i > 0 and text[i - 1] == '-') bracketEnd(text, i) orelse i + 1 else i + 1,
                '{', ',' => {
                    i += 1;
                    if (key(text[i..])) |name| {
                        try self.words(name, .expression);
                        i += std.mem.find(u8, text[i..], name).? + name.len;
                    }
                },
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
                // `'flex\ngrid'` is two classes.
                if (i + 1 < content.len) try out.append(self.classes.arena, switch (content[i + 1]) {
                    'n', 'r', 't' => ' ',
                    else => |escaped| escaped,
                });
                i += 2;
            } else if (hole) {
                const end = self.closing(content, i + 1) orelse return null;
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

/// Splits at spaces outside square brackets, and at a `\n` that is written out.
const Words = struct {
    text: []const u8,
    index: usize = 0,

    fn next(self: *Words) ?[]const u8 {
        while (self.space()) |width| self.index += width;
        const start = self.index;
        var depth: usize = 0;
        while (self.index < self.text.len) : (self.index += 1) {
            const c = self.text[self.index];
            if (c == '[') depth += 1 else if (c == ']') depth -|= 1 else if (depth == 0 and self.space() != null) break;
        }
        return if (self.index > start) self.text[start..self.index] else null;
    }

    /// The length of the space here, if there is one.
    fn space(self: *const Words) ?usize {
        const rest = self.text[self.index..];
        if (rest.len == 0) return null;
        if (isSpace(rest[0])) return 1;
        return if (rest.len > 1 and rest[0] == '\\' and std.mem.findScalar(u8, "nrt", rest[1]) != null) 2 else null;
    }
};

/// The quote that closes the one at `start`.
fn stringEnd(text: []const u8, start: usize) ?usize {
    var i = start + 1;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\') i += 1 else if (text[i] == text[start]) return i;
    }
    return null;
}

/// The last character of the comment at `start`, if there is one: `url(//cdn)`
/// has none.
fn commentEnd(text: []const u8, start: usize) ?usize {
    const rest = text[start..];
    if (std.mem.startsWith(u8, rest, "/*")) return if (std.mem.findPos(u8, text, start + 2, "*/")) |end| end + 1 else null;
    if (!std.mem.startsWith(u8, rest, "//")) return null;
    if (start > 0 and std.mem.findScalar(u8, ",;(){}[]" ++ std.ascii.whitespace, text[start - 1]) == null) return null;
    return std.mem.findScalarPos(u8, text, start, '\n');
}

/// Whether the literal from `start` to `end` is one side of a comparison.
fn isCompared(text: []const u8, start: usize, end: usize) bool {
    const before = std.mem.trimEnd(u8, text[0..start], &std.ascii.whitespace);
    if (std.mem.endsWith(u8, before, "==") or std.mem.endsWith(u8, before, "!=")) return true;
    const after = std.mem.trimStart(u8, text[end..], &std.ascii.whitespace);
    return std.mem.startsWith(u8, after, "==") or std.mem.startsWith(u8, after, "!=");
}

/// Whether `text` ends in `tw(Link)`, called on a component.
fn isStyled(text: []const u8) bool {
    if (!std.mem.endsWith(u8, text, ")")) return false;
    var start = text.len - 1;
    while (start > 0 and (isWordCharacter(text[start - 1]) or text[start - 1] == '.')) start -= 1;
    const before = std.mem.cutSuffix(u8, text[0..start], "tw(") orelse return false;
    return before.len == 0 or !isWordCharacter(before[before.len - 1]);
}

fn isWordCharacter(c: u8) bool {
    return isAlphanumeric(c) or c == '_' or c == '$';
}

/// The length of a name such as `Link` or `Menu.Item`.
fn nameEnd(text: []const u8) usize {
    for (text, 0..) |c, i| if (!isWordCharacter(c) and c != '.') return i;
    return text.len;
}

const entities: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "amp", "&" }, .{ "lt", "<" }, .{ "gt", ">" }, .{ "quot", "\"" }, .{ "apos", "'" }, .{ "#39", "'" }, .{ "#34", "\"" },
});

fn decodeEntities(arena: Allocator, text: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var from: usize = 0;
    while (std.mem.findScalarPos(u8, text, from, '&')) |at| {
        try out.appendSlice(arena, text[from..at]);
        from = at;
        const longest = @min(text.len, at + "&quot;".len);
        const end = std.mem.findScalarPos(u8, text[0..longest], at, ';');
        if (end) |semicolon| if (entities.get(text[at + 1 .. semicolon])) |character| {
            try out.appendSlice(arena, character);
            from = semicolon + 1;
            continue;
        };
        try out.append(arena, '&');
        from += 1;
    }
    try out.appendSlice(arena, text[from..]);
    return out.items;
}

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

const class_functions: std.StaticStringMap(void) = .initComptime(.{
    .{"cn"},     .{"cx"},         .{"clsx"},       .{"cva"},      .{"tv"},          .{"tw"},          .{"twMerge"},
    .{"twJoin"}, .{"classNames"}, .{"classnames"}, .{"addClass"}, .{"toggleClass"}, .{"removeClass"},
});

/// What the template languages put their code between.
const holes = [_][2][]const u8{ .{ "${", "}" }, .{ "{{", "}}" }, .{ "{%", "%}" }, .{ "<%", "%>" }, .{ "<?", "?>" } };

/// The name at the start of `text` when it is the key of a condition, as in
/// `{ flex: on }`. In `{ root: 'flex' }` it only says what the class is for.
fn key(text: []const u8) ?[]const u8 {
    const rest = std.mem.trimStart(u8, text, &std.ascii.whitespace);
    for (rest, 0..) |c, end| {
        if (isAlphanumeric(c)) continue;
        if (end == 0) return null;
        const value = std.mem.trimStart(u8, std.mem.cutPrefix(u8, std.mem.trimStart(u8, rest[end..], &std.ascii.whitespace), ":") orelse return null, &std.ascii.whitespace);
        return if (value.len > 0 and std.mem.findScalar(u8, "\"'`[{", value[0]) == null) rest[0..end] else null;
    }
    return null;
}

/// Which positions of a text are inside tags. They have to be asked in order.
const Tags = struct {
    content: []const u8,
    index: usize = 0,
    inside: bool = false,

    fn enclose(self: *Tags, position: usize) bool {
        while (self.index < position) : (self.index += 1) switch (self.content[self.index]) {
            '<' => self.inside = std.ascii.isAlphabetic(self.content[self.index + 1]), // `position` comes after it
            '>' => if (self.index == 0 or self.content[self.index - 1] != '=') { // `=>` does not end one
                self.inside = false;
            },
            else => {},
        };
        return self.inside;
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

test "frameworks" {
    const options: Options = .{ .code_strings = false };
    try expectClasses("<p on:click={() => go()} class:flex={on} class:hover:w-[calc(1px+2px)] class=\"p-1 {on ? \"m-1\" : 'm-2'}\">", options, "flex hover:w-[calc(1px+2px)] p-1 m-1 m-2");
    try expectClasses("<p [class.flex]=\"on\" [class.w-[1px]]=\"on\" [ngClass]=\"{ grid: on, 'm-1': !on }\" [class]=\"'p-1'\">", options, "flex w-[1px] grid m-1 p-1");
    try expectClasses("<X inputClassName=\"flex\" classNames={{ table: \"grid\", root: 'm-1' }} enter-class=\"p-1\">", options, "flex grid m-1 p-1");
    try expectClasses("<%= f class: [\"flex\", (\"grid\" if x)] %><%= f :class => 'm-1' %>{\"class\": \"p-1\"}", options, "flex grid m-1 p-1");
    try expectClasses("<p class=\"<%= x ? \"flex\" : 'grid' %> m-1{% if x == \"y\" %} p-1{% endif %}\">", options, "m-1 p-1 flex grid");
    try expectClasses("el.className = 'flex'; el.classList.toggle('grid', x); el.className = `m-1`", options, "flex grid m-1");
    try expectClasses("<p class=${classMap({ flex: on, 'm-1': !on })}>", options, "flex m-1");
    try expectClasses("<p class=\"w-(--a,var(--b)) text-(length:--a,calc(var(--b)*2))/[1] w-(1px)\">", options, "w-(--a,var(--b)) text-(length:--a,calc(var(--b)*2))/[1]");
    try expectClasses("<p classList={{ flex: on(), \"grid p-1\": true }}>", options, "flex grid p-1");
    try expectClasses("<p class=flex id=x><p class=>class = later; subclass: 'no', class: string", options, "flex");
}

test "markup" {
    const options: Options = .{ .code_strings = false };
    try expectClasses("<p CLASS=\"flex\">", options, "flex");
    try expectClasses("<p class=\"[&amp;>p]:m-1 [&amp;&gt;p]:p-1\">", options, "[&>p]:m-1 [&>p]:p-1");
    try expectClasses("<p class=\"bg-[url('/a_b.png')] [&_[data-x]]:flex\">", options, "bg-[url('/a_b.png')] [&_[data-x]]:flex");
    try expectClasses("'<p class=\\\"flex p-1\\\">' + \"<p class='grid\\nm-1'>\"", options, "flex p-1 grid m-1");
    try expectClasses("<p @class([\"flex\", \"grid\" => $on])>", options, "flex grid");
}

test "scripts" {
    try expectClasses("cn(\n  \"flex\", // don't remove\n  /* it's */ \"grid\"\n)", .{}, "flex grid");
    try expectClasses("cn(kind === \"block\" && \"flex\", \"table\" != kind)", .{}, "flex");
    try expectClasses("el.className = on ? \"flex\" : \"grid\"; x = \"block\"", .{}, "flex grid");
    try expectClasses("el.className += \" flex\"; if (el.className === \"grid\") {}", .{}, "flex");
    try expectClasses("el.setAttribute(\"class\", \"flex\"); $(el).addClass(\"grid\")", .{}, "flex grid");
    try expectClasses("tw.div`flex` + tw(Link)`grid` + tw(Menu.Item)`block` + atw.p`table` + tw('hidden')", .{}, "flex grid block hidden");
    try expectClasses("const a = \"p-1\\nm-1\"", .{}, "p-1 m-1");
}

test "text that never closes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const count = 20_000;
    for ([_][]const u8{ "x = { class: b, ", "a => class=b; ", "class=\"{ ", "cn(( ", "class={ ", "class=\\\" ", "className = ( ", "cn(/* ", "class={ /* ", "cn('\\", "className = '\\", "[class.a ", "class=\"<% ", "<p class:a[ ", "cn`${ " }) |piece| {
        const content = try arena.allocator().alloc(u8, piece.len * count);
        for (0..count) |i| @memcpy(content[i * piece.len ..][0..piece.len], piece);
        var classes: Classes = .{ .arena = arena.allocator() };
        var scanner: Scanner = .{ .classes = &classes, .options = &.{}, .patience = content.len * 32 };
        try scanner.classAttributes(content);
        try scanner.classCalls(content);
        _ = arena.reset(.retain_capacity);
    }
}

test "class functions" {
    try expectClasses("cva('flex', { variants: { size: { block: 'grid p-1' } }, x: { hidden: on } }) + tw`inline` + other('no')", .{}, "flex grid p-1 hidden inline");
}

test "code strings" {
    try expectClasses("const a = 'p-4 flex'; // 'm-4'\nconst b = /'x-1'/; const c = \"md:hover:w-[10px]\"", .{}, "p-4 md:hover:w-[10px]");
    try expectClasses("don't `${ok ? 'px-2' : ''} py-2`", .{}, "px-2 py-2");
    try expectClasses("f('https://example.com', 'a, b', '-1', '-mt-1')", .{}, "-mt-1");
    try expectClasses("<b title='well-known i-hugeicons-home-01'>", .{}, "i-hugeicons-home-01");
}
