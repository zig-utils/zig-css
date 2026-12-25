//! A syntax tree back to text, either as it was or as short as possible.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Error = Allocator.Error;
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const tokenizer = @import("tokenizer.zig");
const Data = ast.Data;
const Node = ast.Node;

pub const Comments = enum {
    /// Keep `/*! ... */`, which usually holds a license.
    important,
    none,
};

pub const Options = struct {
    /// Shorten numbers, colors and more; otherwise only spaces go.
    minify: bool = false,
    comments: Comments = .important,
};

/// The stylesheet `source`, minified. Owned by `gpa`.
pub fn minify(gpa: Allocator, source: []const u8, comments: Comments) Error![]u8 {
    return reprint(gpa, source, parser.parse, .{ .minify = true, .comments = comments });
}

/// The contents of a `style` attribute, minified.
pub fn minifyDeclarations(gpa: Allocator, source: []const u8, comments: Comments) Error![]u8 {
    return reprint(gpa, source, parser.parseDeclarations, .{ .minify = true, .comments = comments });
}

/// The stylesheet `source` on one line, with every value left alone.
pub fn format(gpa: Allocator, source: []const u8) Error![]u8 {
    return reprint(gpa, source, parser.parse, .{});
}

fn reprint(gpa: Allocator, source: []const u8, parseFn: *const fn (Allocator, []const u8) Error!*Node, options: Options) Error![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const root = try parseFn(arena.allocator(), try tokenizer.complete(arena.allocator(), source));
    return print(gpa, root, options);
}

pub fn print(gpa: Allocator, root: *const Node, options: Options) Error![]u8 {
    var printer: Printer = .{ .gpa = gpa, .options = options };
    errdefer printer.out.deinit(gpa);
    try printer.node(root);
    return printer.out.toOwnedSlice(gpa);
}

const Printer = struct {
    gpa: Allocator,
    options: Options,
    out: std.ArrayList(u8) = .empty,
    /// The declaration being printed takes colors.
    colors: bool = false,
    /// How many functions around the current value do math, where `0px` and
    /// `0` are different things.
    math: usize = 0,

    fn text(self: *Printer, bytes: []const u8) Error!void {
        try self.out.appendSlice(self.gpa, bytes);
    }

    fn node(self: *Printer, current: *const Node) Error!void {
        switch (current.data) {
            .stylesheet, .block, .declaration_list => |children| try self.statements(children),
            .rule => |rule| {
                try self.node(rule.prelude);
                try self.braces(rule.block);
            },
            .atrule => |atrule| {
                try self.text("@");
                try self.text(atrule.name);
                if (atrule.prelude) |prelude| {
                    try self.text(" ");
                    try self.node(prelude);
                }
                if (atrule.block) |block| try self.braces(block) else try self.text(";");
            },
            .declaration => |declaration| {
                try self.text(declaration.property);
                try self.text(":");
                self.colors = color_properties.has(declaration.property);
                defer self.colors = false;
                const before = self.out.items.len;
                try self.node(declaration.value);
                // `--x:;` is invalid in older browsers.
                if (self.out.items.len == before) try self.text(" ");
                if (declaration.important) try self.text("!important");
            },
            .atrule_prelude => |children| try self.values(children, .outside),
            .value => |children| try self.values(children, .inside),
            .selector_list => |children| for (children, 0..) |child, i| {
                if (i > 0) try self.text(",");
                try self.node(child);
            },
            .selector => |children| for (children) |child| try self.node(child),
            .type_selector, .combinator => |name| try self.text(name),
            .identifier => |name| {
                if (self.options.minify and self.colors) if (color_names.get(name)) |hex| return self.text(hex);
                try self.text(name);
            },
            .id_selector => |name| {
                try self.text("#");
                try self.text(name);
            },
            .class_selector => |name| {
                try self.text(".");
                try self.text(name);
            },
            .nesting_selector => try self.text("&"),
            .attribute_selector => |attribute| {
                try self.text("[");
                try self.node(attribute.name);
                if (attribute.value) |value| {
                    try self.text(attribute.matcher.?);
                    try self.node(value);
                    if (attribute.flags) |flags| {
                        try self.text(" ");
                        try self.text(flags);
                    }
                }
                try self.text("]");
            },
            .pseudo_class_selector => |function| try self.pseudo(":", function),
            .pseudo_element_selector => |function| try self.pseudo("::", function),
            .number => |value| try self.number(value),
            .percentage => |value| {
                try self.number(value);
                try self.text("%");
            },
            .dimension => |dimension| {
                const start = self.out.items.len;
                try self.number(dimension.value);
                const zero = self.options.minify and self.math == 0 and std.mem.eql(u8, self.out.items[start..], "0");
                if (!zero or !lengths.has(dimension.unit)) try self.text(dimension.unit);
            },
            .hash => |name| try self.hash(name),
            .string => |string| {
                const quote: u8 = if (self.options.minify and std.mem.findAny(u8, string.text, "\"\\") == null) '"' else string.quote;
                try self.out.append(self.gpa, quote);
                try self.text(string.text);
                try self.out.append(self.gpa, quote);
            },
            .url => |url| {
                const quote = if (url.quote != null and !needsQuotes(url.text)) null else url.quote;
                try self.text("url(");
                if (quote) |char| try self.out.append(self.gpa, char);
                try self.text(url.text);
                if (quote) |char| try self.out.append(self.gpa, char);
                try self.text(")");
            },
            .function => |function| {
                if (self.options.minify) if (rgbHex(current)) |hex| return self.hash(&hex);
                const is_math = math_functions.has(function.name);
                self.math += @intFromBool(is_math);
                defer self.math -= @intFromBool(is_math);
                try self.text(function.name);
                try self.text("(");
                if (function.children) |children| try self.values(children, .inside);
                try self.text(")");
            },
            .parentheses => |children| {
                try self.text("(");
                try self.values(children, .condition);
                try self.text(")");
            },
            .brackets => |children| {
                try self.text("[");
                try self.values(children, .inside);
                try self.text("]");
            },
            .whitespace => try self.text(" "),
            .operator => |value| {
                try self.text(value);
                if (tokenizer.needsNewline(value)) try self.text("\n");
            },
            .raw => |value| try self.raw(value),
            .comment => |value| {
                if (!keepsComment(self.options, value)) return;
                try self.text("/*");
                try self.text(value);
                try self.text("*/");
            },
        }
    }

    fn braces(self: *Printer, block: *const Node) Error!void {
        try self.text("{");
        try self.node(block);
        try self.text("}");
    }

    fn pseudo(self: *Printer, colons: []const u8, function: Data.Function) Error!void {
        try self.text(colons);
        try self.text(function.name);
        const children = function.children orelse return;
        try self.text("(");
        // `2n+1` is not a number to shorten.
        const options = self.options;
        if (std.ascii.startsWithIgnoreCase(function.name, "nth-")) self.options.minify = false;
        defer self.options = options;
        try self.values(children, .outside);
        try self.text(")");
    }

    fn statements(self: *Printer, children: ast.List) Error!void {
        var separate = false;
        for (children, 0..) |child, i| {
            if (child.data == .comment and !keepsComment(self.options, child.data.comment)) continue;
            if (self.options.minify and (isEmpty(self.options, child) or isOverridden(child, children[i + 1 ..]))) continue;
            if (separate) try self.text(";");
            try self.node(child);
            separate = child.data == .declaration or (child.data == .raw and !std.mem.endsWith(u8, child.data.raw, ";"));
        }
    }

    const Place = enum {
        /// In a declaration.
        inside,
        /// In an at-rule, or the arguments of a pseudo-class.
        outside,
        /// In parentheses, as in `(min-width: 10px)`.
        condition,
    };

    fn values(self: *Printer, children: ast.List, place: Place) Error!void {
        for (children, 0..) |child, i| {
            if (child.data == .whitespace) {
                if (i == 0 or i + 1 == children.len or std.mem.endsWith(u8, self.out.items, "\n")) continue;
                if (self.isTight(children[i - 1], place, .after) or self.isTight(children[i + 1], place, .before)) continue;
            }
            const start = self.out.items.len;
            try self.node(child);
            // `0px.5px` must not become `0.5px`, nor `a/**/b` become `ab`.
            const printed = self.out.items[start..];
            if (i > 0 and printed.len > 0 and tokenizer.joins(self.out.items[start - 1], printed)) try self.out.insert(self.gpa, start, ' ');
        }
    }

    /// Whether spaces next to `neighbour` mean nothing.
    fn isTight(self: *const Printer, neighbour: *const Node, place: Place, side: enum { before, after }) bool {
        const operator = switch (neighbour.data) {
            .operator => |value| value[0],
            else => return false,
        };
        return switch (operator) {
            ',', '/' => true,
            // `a :hover` is not `a:hover`.
            ':' => side == .after or place != .outside,
            '<', '>', '=' => self.options.minify and place == .condition,
            else => false,
        };
    }

    fn raw(self: *Printer, value: []const u8) Error!void {
        var lexer: tokenizer.Tokenizer = .{ .source = value };
        var spaced = false;
        while (true) {
            const token = lexer.next();
            switch (token.kind) {
                .eof => return,
                .whitespace, .comment => spaced = true,
                else => {
                    if (spaced and !std.mem.endsWith(u8, self.out.items, "\n")) try self.text(" ");
                    spaced = false;
                    const word = token.slice(value);
                    try self.text(word);
                    if (tokenizer.needsNewline(word)) try self.text("\n");
                },
            }
        }
    }

    fn number(self: *Printer, value: []const u8) Error!void {
        if (!self.options.minify) return self.text(value);
        const exponent = std.mem.findAny(u8, value, "eE") orelse value.len;
        var mantissa = value[0..exponent];
        const negative = mantissa[0] == '-';
        if (mantissa[0] == '-' or mantissa[0] == '+') {
            // In math a sign may be what separates two values.
            if (self.math > 0) return self.text(value);
            mantissa = mantissa[1..];
        }
        if (std.mem.findScalar(u8, mantissa, '.') != null) mantissa = std.mem.trimEnd(u8, std.mem.trimEnd(u8, mantissa, "0"), ".");
        mantissa = std.mem.trimStart(u8, mantissa, "0");
        if (mantissa.len == 0) return self.text("0");
        if (negative) try self.text("-");
        try self.text(mantissa);
        try self.text(value[exponent..]);
    }

    fn hash(self: *Printer, name: []const u8) Error!void {
        if (self.options.minify and self.colors) if (color_hashes.get(name)) |shorter| return self.text(shorter);
        try self.text("#");
        if (!self.options.minify or (name.len != 6 and name.len != 8) or !isHex(name)) return self.text(name);
        var i: usize = 0;
        while (i < name.len) : (i += 2) if (std.ascii.toLower(name[i]) != std.ascii.toLower(name[i + 1])) return self.text(name);
        i = 0;
        while (i < name.len) : (i += 2) try self.out.append(self.gpa, name[i]);
    }
};

fn keepsComment(options: Options, comment: []const u8) bool {
    return options.comments == .important and std.mem.startsWith(u8, comment, "!");
}

/// A rule or condition around nothing. An empty layer or animation still
/// means something.
fn isEmpty(options: Options, node: *const Node) bool {
    const block = switch (node.data) {
        .rule => |rule| rule.block,
        .atrule => |atrule| block: {
            const conditional = std.mem.eql(u8, atrule.name, "media") or std.mem.eql(u8, atrule.name, "supports") or
                std.mem.eql(u8, atrule.name, "container");
            if (!conditional) return false;
            break :block atrule.block orelse return false;
        },
        else => return false,
    };
    for (block.data.block) |child| {
        if (child.data == .comment and !keepsComment(options, child.data.comment)) continue;
        if (!isEmpty(options, child)) return false;
    }
    return true;
}

/// Whether one of the declarations in `later` always replaces `node`. A value
/// some browsers do not know is no replacement: the earlier one is then the
/// fallback for them.
fn isOverridden(node: *const Node, later: ast.List) bool {
    if (node.data != .declaration) return false;
    const declaration = node.data.declaration;
    for (later) |other| {
        if (other.data != .declaration) {
            // Rules in between make the order matter.
            if (other.data == .comment) continue;
            return false;
        }
        const next = other.data.declaration;
        if (!std.mem.eql(u8, declaration.property, next.property)) continue;
        if (declaration.important and !next.important) continue;
        if (isUniversal(next.value)) return true;
    }
    return false;
}

fn isUniversal(value: *const Node) bool {
    const children = switch (value.data) {
        .value => |children| children,
        else => return false,
    };
    if (children.len == 0) return false;
    for (children) |child| switch (child.data) {
        .whitespace, .number, .percentage => {},
        .hash => |name| if (name.len != 3 and name.len != 6) return false,
        .dimension => |dimension| {
            const known: std.StaticStringMap(void) = .initComptime(.{ .{"px"}, .{"em"}, .{"rem"}, .{"pt"}, .{"s"}, .{"ms"}, .{"deg"} });
            if (!known.has(dimension.unit)) return false;
        },
        else => return false,
    };
    return true;
}

fn isHex(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn needsQuotes(url: []const u8) bool {
    if (url.len == 0) return true;
    for (url) |c| if (c <= ' ' or c == 0x7f or std.mem.findScalar(u8, "\"'()\\", c) != null) return true;
    return false;
}

/// The six digits of an opaque `rgb()` with plain channels.
fn rgbHex(node: *const Node) ?[6]u8 {
    const function = node.data.function;
    if (!std.ascii.eqlIgnoreCase(function.name, "rgb") and !std.ascii.eqlIgnoreCase(function.name, "rgba")) return null;
    var channels: [4]f64 = undefined;
    var count: usize = 0;
    for (function.children.?) |child| {
        const value = switch (child.data) {
            .whitespace => continue,
            .operator => |operator| if (operator[0] == ',' or operator[0] == '/') continue else return null,
            .number => |text| std.fmt.parseFloat(f64, text) catch return null,
            .percentage => |text| (std.fmt.parseFloat(f64, text) catch return null) * @as(f64, if (count < 3) 2.55 else 0.01),
            else => return null,
        };
        if (count == channels.len) return null;
        channels[count] = value;
        count += 1;
    }
    if (count < 3 or (count == 4 and channels[3] < 1)) return null;
    var result: [6]u8 = undefined;
    for (channels[0..3], 0..) |channel, i| {
        const byte: u8 = @intFromFloat(std.math.clamp(@round(channel), 0, 255));
        _ = std.fmt.bufPrint(result[i * 2 ..][0..2], "{x:0>2}", .{byte}) catch unreachable;
    }
    return result;
}

/// Hexadecimal colors whose name is shorter.
const color_hashes: std.StaticStringMapWithEql([]const u8, std.static_string_map.eqlAsciiIgnoreCase) = .initComptime(.{
    .{ "f00", "red" },      .{ "ff0000", "red" },    .{ "000080", "navy" },   .{ "008080", "teal" },
    .{ "008000", "green" }, .{ "800000", "maroon" }, .{ "808000", "olive" },  .{ "800080", "purple" },
    .{ "808080", "gray" },  .{ "c0c0c0", "silver" }, .{ "ffa500", "orange" },
});

/// Names whose hexadecimal form is shorter.
const color_names: std.StaticStringMapWithEql([]const u8, std.static_string_map.eqlAsciiIgnoreCase) = .initComptime(.{
    .{ "black", "#000" },   .{ "white", "#fff" },   .{ "yellow", "#ff0" },
    .{ "fuchsia", "#f0f" }, .{ "magenta", "#f0f" },
});

const color_properties: std.StaticStringMapWithEql(void, std.static_string_map.eqlAsciiIgnoreCase) = .initComptime(.{
    .{"color"},                   .{"background"},    .{"background-color"},    .{"border"},
    .{"border-color"},            .{"border-top"},    .{"border-top-color"},    .{"border-right"},
    .{"border-right-color"},      .{"border-bottom"}, .{"border-bottom-color"}, .{"border-left"},
    .{"border-left-color"},       .{"border-block"},  .{"border-block-color"},  .{"border-block-start-color"},
    .{"border-block-end-color"},  .{"border-inline"}, .{"border-inline-color"}, .{"border-inline-start-color"},
    .{"border-inline-end-color"}, .{"outline"},       .{"outline-color"},       .{"caret-color"},
    .{"fill"},                    .{"stroke"},        .{"flood-color"},         .{"lighting-color"},
    .{"stop-color"},              .{"column-rule"},   .{"column-rule-color"},   .{"text-decoration"},
    .{"text-decoration-color"},   .{"text-emphasis"}, .{"text-emphasis-color"}, .{"text-shadow"},
    .{"box-shadow"},              .{"accent-color"},  .{"scrollbar-color"},
});

/// Units a zero does not need.
const lengths: std.StaticStringMapWithEql(void, std.static_string_map.eqlAsciiIgnoreCase) = .initComptime(.{
    .{"px"},    .{"pt"},  .{"pc"},  .{"in"},    .{"cm"},    .{"mm"},    .{"q"},   .{"em"},  .{"rem"},  .{"ex"},    .{"ch"},
    .{"cap"},   .{"ic"},  .{"lh"},  .{"rlh"},   .{"vw"},    .{"vh"},    .{"vi"},  .{"vb"},  .{"vmin"}, .{"vmax"},  .{"svw"},
    .{"svh"},   .{"svi"}, .{"svb"}, .{"svmin"}, .{"svmax"}, .{"lvw"},   .{"lvh"}, .{"lvi"}, .{"lvb"},  .{"lvmin"}, .{"lvmax"},
    .{"dvw"},   .{"dvh"}, .{"dvi"}, .{"dvb"},   .{"dvmin"}, .{"dvmax"}, .{"cqw"}, .{"cqh"}, .{"cqi"},  .{"cqb"},   .{"cqmin"},
    .{"cqmax"},
});

/// Functions that calculate, and those that pass text on to somewhere that
/// might.
const math_functions: std.StaticStringMapWithEql(void, std.static_string_map.eqlAsciiIgnoreCase) = .initComptime(.{
    .{"calc"}, .{"min"},  .{"max"},   .{"clamp"},     .{"round"},        .{"mod"},      .{"rem"}, .{"sin"}, .{"cos"}, .{"tan"},  .{"asin"},
    .{"acos"}, .{"atan"}, .{"atan2"}, .{"pow"},       .{"sqrt"},         .{"hypot"},    .{"log"}, .{"exp"}, .{"abs"}, .{"sign"}, .{"var"},
    .{"env"},  .{"if"},   .{"attr"},  .{"calc-size"}, .{"-webkit-calc"}, .{"progress"},
});

fn expectMinified(source: []const u8, expected: []const u8) !void {
    const css = try minify(std.testing.allocator, source, .important);
    defer std.testing.allocator.free(css);
    try std.testing.expectEqualStrings(expected, css);
}

test "minify" {
    try expectMinified(
        \\/* gone */ /*! kept */
        \\@media (min-width: 10px) and (width >= 2em) {
        \\  .a > b, .c:hover::before { color: red; color: #FFFFFF; background: url("a b.png") !important; }
        \\}
        \\@import url("x.css") layer(base);
        \\.x { } @layer a { }
    ,
        \\/*! kept */@media (min-width:10px) and (width>=2em){.a>b,.c:hover::before{color:#FFF;background:url("a b.png")!important}}@import url(x.css) layer(base);@layer a{}
    );
}

test "values keep their meaning" {
    try expectMinified("a{margin:0px 0.50em -0.5px +1px;width:calc(0px + 10%);--x: 0px  1px;--y:;transition:0s}", "a{margin:0 .5em -.5px 1px;width:calc(0px + 10%);--x:0px 1px;--y: ;transition:0s}");
    try expectMinified("a{color:rgb(255, 0, 0);fill:rgb(1 2 3 / 50%);background:white var(--white)}", "a{color:red;fill:rgb(1 2 3/50%);background:#fff var(--white)}");
    try expectMinified("a{content:'\"';b:c/**/d;animation-name:white}", "a{content:'\"';b:c d;animation-name:white}");
    try expectMinified("a{height:100vh;height:100dvh;top:1px;top:2px}", "a{height:100vh;height:100dvh;top:2px}");
    try expectMinified("@font-face{unicode-range: U+0025-00FF, u+4?? }", "@font-face{unicode-range:U+0025-00FF, u+4??}");
}

test "selectors keep their meaning" {
    try expectMinified("li:nth-child( 2n + 1 ) , a :hover , svg|a , [ data-x = 'y' i ]{a:b}", "li:nth-child(2n + 1),a :hover,svg|a,[data-x=\"y\" i]{a:b}");
    try expectMinified(".md\\:p-4 , .\\32 xl:not( .a , .b > c ){a:b}", ".md\\:p-4,.\\32 xl:not(.a,.b>c){a:b}");
    try expectMinified(".a{&:hover{b:c} .d &{e:f} g:h}", ".a{&:hover{b:c}.d &{e:f}g:h}");
    try expectMinified("@scope (.a :hover) to (.b){c{d:e}}", "@scope (.a :hover) to (.b){c{d:e}}");
}

test "broken input is kept" {
    try expectMinified("a{b:c\\\n}d{e:f \\\n g}", "a{b:c\\\n}d{e:f \\\ng}");
    try expectMinified("a{content:'x\\\r\ny'}d{e:f}", "a{content:'x\\\r\ny'}d{e:f}");
    try expectMinified("a{b:0px/**/.5px 1/**/--x}", "a{b:0 .5px 1 --x}");
    try expectMinified("a{b;c:d", "a{b;c:d}");
    try expectMinified("}a{b:c}", "a{b:c}");
    try expectMinified("a{content:'x", "a{content:\"x\"}");
    try expectMinified("\u{FEFF}a{b:c}", "a{b:c}");
    try expectMinified("a{b:url(x", "a{b:url(x)}");
    try expectMinified("?!{a:b}", "?!{a:b}");
}

test "format and declarations" {
    const css = try format(std.testing.allocator, "a , b {\n color : #ffffff ;\n}\n");
    defer std.testing.allocator.free(css);
    try std.testing.expectEqualStrings("a,b{color:#ffffff}", css);
    const inline_css = try minifyDeclarations(std.testing.allocator, "color: white; margin: 0px;", .important);
    defer std.testing.allocator.free(inline_css);
    try std.testing.expectEqualStrings("color:#fff;margin:0", inline_css);
}
