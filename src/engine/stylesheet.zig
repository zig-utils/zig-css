//! Expands `@apply` and `theme()` in a stylesheet someone wrote. Everything
//! else stays exactly as it is.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Error = Allocator.Error;
const color = @import("color.zig");
const Config = @import("config.zig").Config;
const css = @import("../css/css.zig");
const Generator = @import("generator.zig").Generator;

pub const Problem = struct {
    kind: Kind,
    /// What could not be used.
    name: []const u8,
    /// Where it is in the source.
    offset: usize,

    pub const Kind = enum {
        /// `@apply` of something that is not a utility.
        unknown_utility,
        /// `theme()` of a value that is not in the theme.
        unknown_value,
        /// `@apply` that is not inside a rule.
        misplaced_apply,
    };
};

pub const Result = struct {
    /// `@charset` and `@import`, which only work at the top of a file.
    head: []const u8,
    body: []const u8,
    problems: []const Problem,
};

/// Animations that are applied are added to `generator`. The result lives in
/// `arena`.
pub fn process(arena: Allocator, source: []const u8, generator: *Generator) Error!Result {
    var probe: Generator = .init(arena, generator.config);
    probe.icons = generator.icons;
    var processor: Processor = .{ .arena = arena, .source = source, .generator = generator, .probe = &probe };
    const root = try css.parse(arena, source);
    try processor.visit(root, false);
    try processor.copyUntil(source.len);
    return .{ .head = processor.head.items, .body = processor.body.items, .problems = processor.problems.items };
}

const Processor = struct {
    arena: Allocator,
    source: []const u8,
    generator: *Generator,
    /// Generates what is applied, one `@apply` at a time.
    probe: *Generator,
    head: std.ArrayList(u8) = .empty,
    body: std.ArrayList(u8) = .empty,
    problems: std.ArrayList(Problem) = .empty,
    /// How much of the source has been dealt with.
    done: usize = 0,

    fn visit(self: *Processor, node: *const css.ast.Node, in_rule: bool) Error!void {
        switch (node.data) {
            .stylesheet, .block => |children| for (children) |child| try self.visit(child, in_rule),
            .rule => |rule| try self.visit(rule.block, true),
            .atrule => |atrule| {
                if (std.mem.eql(u8, atrule.name, "apply")) return self.apply(node, in_rule);
                if (!in_rule and (std.mem.eql(u8, atrule.name, "import") or std.mem.eql(u8, atrule.name, "charset"))) {
                    try self.copyUntil(node.start);
                    try self.head.print(self.arena, "{s}\n", .{self.source[node.start..node.end]});
                    self.done = node.end;
                    return;
                }
                if (atrule.block) |block| try self.visit(block, in_rule);
            },
            else => {},
        }
    }

    fn problem(self: *Processor, kind: Problem.Kind, name: []const u8, offset: usize) Error!void {
        try self.problems.append(self.arena, .{ .kind = kind, .name = name, .offset = offset });
    }

    /// Copy what is in front of `end`.
    fn copyUntil(self: *Processor, end: usize) Error!void {
        try self.copyResolved(self.done, end, &self.body);
        self.done = end;
    }

    fn apply(self: *Processor, node: *const css.ast.Node, in_rule: bool) Error!void {
        if (!in_rule) return self.problem(.misplaced_apply, self.source[node.start..node.end], node.start);
        try self.copyUntil(node.start);

        const start = node.start + "@apply".len;
        var text: std.ArrayList(u8) = .empty;
        try self.copyResolved(start, node.end, &text);
        var list = std.mem.trimEnd(u8, text.items, ";" ++ std.ascii.whitespace);
        const important = if (std.mem.cutSuffix(u8, list, "!important")) |rest| blk: {
            list = rest;
            break :blk true;
        } else false;

        self.probe.reset();
        var words = std.mem.tokenizeAny(u8, list, &std.ascii.whitespace);
        while (words.next()) |word| {
            if (try self.probe.addTo("&", word, important)) continue;
            const offset = std.mem.findPos(u8, self.source[0..node.end], start, word) orelse node.start;
            try self.problem(.unknown_utility, try self.arena.dupe(u8, word), offset);
        }
        const line = if (std.mem.findScalarLast(u8, self.source[0..node.start], '\n')) |newline| newline + 1 else 0;
        const indent = self.source[line..node.start];
        const before_text = std.mem.trimStart(u8, indent, " \t");
        try self.body.appendSlice(self.arena, try self.probe.toNestedCss(self.arena, indent[0 .. indent.len - before_text.len]));
        for (self.probe.keyframes.keys()) |name| try self.generator.addKeyframes(name);
        try self.generator.addProperties(self.probe);
        self.done = node.end;
    }

    /// Append part of the source to `out` with its `theme()` calls replaced.
    fn copyResolved(self: *Processor, start: usize, end: usize, out: *std.ArrayList(u8)) Error!void {
        var unknown: std.ArrayList(Unknown) = .empty;
        try resolveTheme(self.arena, self.generator.config, self.source[start..end], out, &unknown);
        for (unknown.items) |call| try self.problem(.unknown_value, call.path, start + call.offset);
    }
};

/// A `theme()` call for something that is not in the theme.
pub const Unknown = struct {
    path: []const u8,
    offset: usize,
};

/// Append `text` to `out` with its `theme()` calls replaced. Those in `unknown`
/// stay as they are.
pub fn resolveTheme(arena: Allocator, config: *const Config, text: []const u8, out: *std.ArrayList(u8), unknown: *std.ArrayList(Unknown)) Error!void {
    var lexer: css.tokenizer.Tokenizer = .{ .source = text };
    var copied: usize = 0;
    while (true) {
        const token = lexer.next();
        if (token.kind == .eof) break;
        if (token.kind != .function or !std.ascii.eqlIgnoreCase(token.slice(text), "theme(")) continue;
        var depth: usize = 1;
        var comma: ?usize = null;
        const last: ?css.tokenizer.Token = while (true) {
            const inner = lexer.next();
            switch (inner.kind) {
                .eof => break null,
                .function, .left_paren => depth += 1,
                .right_paren => {
                    depth -= 1;
                    if (depth == 0) break inner;
                },
                .comma => if (depth == 1 and comma == null) {
                    comma = inner.start;
                },
                else => {},
            }
        };
        const close = last orelse break;

        const path = unquote(text[token.end .. comma orelse close.start]);
        const value = try lookup(arena, config, path) orelse fallback: {
            if (comma) |at| break :fallback std.mem.trim(u8, text[at + 1 .. close.start], &std.ascii.whitespace);
            try unknown.append(arena, .{ .path = path, .offset = token.start });
            continue;
        };
        try out.appendSlice(arena, text[copied..token.start]);
        try out.appendSlice(arena, value);
        copied = close.end;
    }
    try out.appendSlice(arena, text[copied..]);
}

fn unquote(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, "'\"" ++ std.ascii.whitespace);
}

/// The theme value at `path`: `spacing.4`, `colors.red.500 / 50%`.
pub fn lookup(arena: Allocator, config: *const Config, path: []const u8) Error!?[]const u8 {
    const theme = &config.theme;
    const section, const key = std.mem.cutScalar(u8, path, '.') orelse return null;
    if (std.mem.eql(u8, section, "colors")) {
        const name = try arena.dupe(u8, key);
        const slash = std.mem.findScalar(u8, name, '/');
        std.mem.replaceScalar(u8, name[0 .. slash orelse name.len], '.', '-');
        const base = std.mem.trimEnd(u8, name[0 .. slash orelse name.len], &std.ascii.whitespace);
        const value = try color.fromTheme(arena, config, base) orelse return null;
        const opacity = std.mem.trim(u8, name[(slash orelse return value) + 1 ..], &std.ascii.whitespace);
        return try std.fmt.allocPrint(arena, "color-mix(in srgb, {s} {s}, transparent)", .{ value, opacity });
    }
    if (std.mem.eql(u8, section, "fontSize")) return if (theme.font_size.get(key)) |size| size.size else null;
    if (std.mem.eql(u8, section, "fontFamily")) {
        return if (theme.font_family.get(key)) |families| try std.mem.join(arena, ", ", families) else null;
    }
    inline for (.{
        .{ "spacing", "spacing" },
        .{ "lineHeight", "line_height" },
        .{ "screens", "screens" },
        .{ "containers", "containers" },
        .{ "borderRadius", "border_radius" },
        .{ "boxShadow", "box_shadow" },
        .{ "animation", "animation" },
    }) |entry| {
        if (std.mem.eql(u8, section, entry[0])) return @field(theme, entry[1]).get(key);
    }
    return null;
}

/// Whether `source` has an `@apply` that needs processing.
pub fn containsApply(source: []const u8) bool {
    var lexer: css.tokenizer.Tokenizer = .{ .source = source };
    while (true) {
        const token = lexer.next();
        if (token.kind == .eof) return false;
        if (token.kind == .at_keyword and std.ascii.eqlIgnoreCase(token.slice(source), "@apply")) return true;
    }
}

fn expectProcessed(source: []const u8, expected: []const u8, problems: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const config: Config = .{ .theme = try .init(arena.allocator(), null) };
    var generator: Generator = .init(arena.allocator(), &config);
    const result = try process(arena.allocator(), source, &generator);
    try std.testing.expectEqualStrings(expected, result.body);
    try std.testing.expectEqual(problems.len, result.problems.len);
    for (problems, result.problems) |want, got| {
        try std.testing.expectEqualStrings(want, got.name);
        try std.testing.expect(std.mem.startsWith(u8, source[got.offset..], if (got.kind == .unknown_value) "theme(" else want));
    }
}

test "@apply" {
    try expectProcessed(
        \\.btn {
        \\  @apply px-2 p-4 hover:underline md:p-2 nope;
        \\  color: red;
        \\}
    ,
        \\.btn {
        \\  padding: 1rem;
        \\  padding-left: 0.5rem;
        \\  padding-right: 0.5rem;
        \\
        \\  &:hover {
        \\    text-decoration-line: underline;
        \\  }
        \\
        \\  @media (min-width: 768px) {
        \\    padding: 0.5rem;
        \\  }
        \\  color: red;
        \\}
    , &.{"nope"});
    try expectProcessed("@media print{a{@apply flex !important}}", "@media print{a{display: flex !important;}}", &.{});
    try expectProcessed("a{color:red}\n@apply flex;", "a{color:red}\n@apply flex;", &.{"@apply flex;"});
    try expectProcessed("a::after{content:\"@apply flex;\"}/* @apply flex; */", "a::after{content:\"@apply flex;\"}/* @apply flex; */", &.{});
}

test "theme()" {
    try expectProcessed(
        "a{margin:calc(theme(spacing.2.5) * -1);padding:theme('spacing.nope', 3px)}@media (min-width:theme(screens.md)){b{gap:theme(spacing.nope)}}",
        "a{margin:calc(0.625rem * -1);padding:3px}@media (min-width:768px){b{gap:theme(spacing.nope)}}",
        &.{"spacing.nope"},
    );
    try expectProcessed("a{@apply w-[theme(spacing.4)]}", "a{width: 1rem;}", &.{});
}

test "imports and animations" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const config: Config = .{ .theme = try .init(arena.allocator(), null) };
    var generator: Generator = .init(arena.allocator(), &config);
    const result = try process(arena.allocator(), "@import 'a.css';\na{@apply animate-spin}", &generator);
    try std.testing.expectEqualStrings("@import 'a.css';\n", result.head);
    const sheet = try generator.toCss(arena.allocator(), .{ .preflight = false });
    try std.testing.expect(std.mem.startsWith(u8, sheet, "@keyframes spin {"));
}
