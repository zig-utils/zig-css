//! Splitting a class name into variants, utility and value.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Error = Allocator.Error;
const color = @import("color.zig");
const numbers = @import("numbers.zig");
const tables = @import("data/tables.zig");
const tokenizer = @import("../css/tokenizer.zig");
const ParsedClass = @import("types.zig").ParsedClass;

/// Utilities that are a single word even though they contain a dash.
const whole_names = [_][]const u8{
    "inline-block",     "inline-flex", "inline-grid",       "flex-row",    "flex-row-reverse", "flex-col",
    "flex-col-reverse", "flex-wrap",   "flex-wrap-reverse", "flex-nowrap", "flex-1",           "flex-auto",
    "flex-initial",     "flex-none",   "flex-grow",         "flex-shrink", "divide-x",         "divide-y",
};

/// Utilities whose own name contains a dash.
const dashed_names = [_][]const u8{
    "scrollbar-thumb",     "scrollbar-track",
    "animate-delay",       "animate-duration",
    "animate-iteration",   "auto-cols",
    "auto-rows",           "backdrop-blur",
    "backdrop-brightness", "backdrop-contrast",
    "backdrop-grayscale",  "backdrop-hue-rotate",
    "backdrop-invert",     "backdrop-opacity",
    "backdrop-saturate",   "backdrop-sepia",
    "bg-blend",            "border-b",
    "border-be",           "border-bs",
    "border-e",            "border-l",
    "border-opacity",      "border-r",
    "border-s",            "border-spacing",
    "border-spacing-x",    "border-spacing-y",
    "border-t",            "border-x",
    "border-y",            "col-end",
    "col-span",            "col-start",
    "column-gap",          "column-rule",
    "divide-x",            "divide-y",
    "drop-shadow",         "flex-grow",
    "flex-shrink",         "font-stretch",
    "gap-x",               "gap-y",
    "grid-cols",           "grid-flow",
    "grid-rows",           "hue-rotate",
    "inset-be",            "inset-bs",
    "inset-e",             "inset-s",
    "inset-x",             "inset-y",
    "justify-self",        "line-clamp",
    "list-image",          "mask-clip",
    "mask-composite",      "mask-image",
    "mask-mode",           "mask-origin",
    "mask-position",       "mask-repeat",
    "mask-size",           "mask-type",
    "max-block",           "max-h",
    "max-inline",          "max-w",
    "min-block",           "min-h",
    "min-inline",          "min-w",
    "mix-blend",           "outline-offset",
    "overflow-x",          "overflow-y",
    "perspective-origin",  "ring-offset",
    "ring-opacity",        "rotate-x",
    "rotate-y",            "rotate-z",
    "rounded-b",           "rounded-bl",
    "rounded-br",          "rounded-e",
    "rounded-ee",          "rounded-es",
    "rounded-l",           "rounded-r",
    "rounded-s",           "rounded-se",
    "rounded-ss",          "rounded-t",
    "rounded-tl",          "rounded-tr",
    "row-end",             "row-span",
    "row-start",           "scale-x",
    "scale-y",             "scale-z",
    "scroll-m",            "scroll-mb",
    "scroll-mbe",          "scroll-mbs",
    "scroll-me",           "scroll-ml",
    "scroll-mr",           "scroll-ms",
    "scroll-mt",           "scroll-mx",
    "scroll-my",           "scroll-p",
    "scroll-pb",           "scroll-pbe",
    "scroll-pbs",          "scroll-pe",
    "scroll-pl",           "scroll-pr",
    "scroll-ps",           "scroll-pt",
    "scroll-px",           "scroll-py",
    "skew-x",              "skew-y",
    "space-x",             "space-y",
    "stroke-dasharray",    "stroke-dashoffset",
    "text-emphasis",       "text-emphasis-color",
    "text-shadow",         "translate-x",
    "translate-y",         "translate-z",
    "underline-offset",    "word-spacing",
};

const type_hints = [_][]const u8{
    "color",         "length",        "size",  "bg-size", "url",  "number", "percentage", "position",    "line-width",
    "absolute-size", "relative-size", "image", "angle",   "time", "flex",   "string",     "family-name",
};

/// Everything the result does not borrow from `raw` is allocated in `arena`.
pub fn parse(arena: Allocator, raw: []const u8) Error!ParsedClass {
    var important = false;
    const segments = try splitTopLevel(arena, raw, ':');
    var token = segments[segments.len - 1];
    var variants = segments[0 .. segments.len - 1];
    // `!p-4` and `hover:!p-4`, or Tailwind v4's `p-4!`; `!hover:p-4` as well.
    if (variants.len > 0 and variants[0].len > 1 and variants[0][0] == '!') {
        important = true;
        const copy = try arena.dupe([]const u8, variants);
        copy[0] = copy[0][1..];
        variants = copy;
    }
    if (token.len > 1 and token[0] == '!') {
        important = true;
        token = token[1..];
    }
    if (token.len > 1 and token[token.len - 1] == '!') {
        important = true;
        token = token[0 .. token.len - 1];
    }

    var parsed: ParsedClass = .{
        .raw = raw,
        .base = token,
        .variants = variants,
        .utility = token,
        .important = important,
    };
    if (try parseArbitraryProperty(arena, &parsed, token)) return parsed;
    if (try parseArbitraryValue(arena, &parsed, token)) return parsed;
    if (contains(&whole_names, token)) return parsed;

    const negative = std.mem.startsWith(u8, token, "-");
    const positive = if (negative) token[1..] else token;
    const name, const value = splitName(positive) orelse {
        parsed.utility = positive;
        return parsed;
    };
    parsed.utility = name;
    parsed.value = if (negative) try std.fmt.allocPrint(arena, "-{s}", .{value}) else value;
    return parsed;
}

/// `[mask-type:luminance]`, `[--Any_name:1px]`
fn parseArbitraryProperty(arena: Allocator, parsed: *ParsedClass, token: []const u8) Error!bool {
    const inner = bracketed(token) orelse return false;
    const property, const value = std.mem.cutScalar(u8, inner, ':') orelse return false;
    if (!isName(property) and !isVariable(property)) return false;
    if (value.len == 0) return false;
    parsed.utility = property;
    parsed.value = try decodeArbitrary(arena, value);
    parsed.arbitrary = true;
    return true;
}

/// `w-[10px]`, `-top-[3px]`, `text-[color:red]`, `bg-[#fff]/50`, `bg-[#fff]/[0.5]`,
/// and the same with a variable: `w-(--x)`, `text-(color:--x)`, `bg-(--x)/(--y)`
fn parseArbitraryValue(arena: Allocator, parsed: *ParsedClass, token: []const u8) Error!bool {
    const negative = std.mem.startsWith(u8, token, "-");
    const open = for (token[0..token.len -| 1], 0..) |c, i| {
        if (c == '-' and i >= @intFromBool(negative) and (token[i + 1] == '[' or token[i + 1] == '(')) break i;
    } else return false;
    const name = token[@intFromBool(negative)..open];
    if (!isName(name)) return false;
    const rest = token[open + 1 ..];

    var close = rest.len;
    var modifier: ?[]const u8 = null;
    if (contains(&tables.opacity_utilities, name)) {
        const pieces = try splitTopLevel(arena, rest, '/');
        if (pieces.len == 2 and pieces[1].len > 0) {
            close = pieces[0].len;
            modifier = pieces[1];
        }
    }
    var value = try unwrap(arena, rest[0..close]) orelse return false;
    if (std.mem.cutScalar(u8, value, ':')) |hinted| {
        for (type_hints) |hint| {
            if (std.ascii.eqlIgnoreCase(hint, hinted[0])) {
                parsed.type_hint = hint;
                value = hinted[1];
                break;
            }
        }
    }
    // `w-[--x]`, from before there was `w-(--x)`. Only a few properties take the name itself.
    if (isVariable(value) and !contains(&.{ "transition", "will-change", "animate" }, name))
        value = try std.fmt.allocPrint(arena, "var({s})", .{value});
    if (!isPossibleValue(value)) return false;
    if (negative) {
        if (!hasOpposite(value)) return false;
        value = try numbers.negate(arena, value);
    }
    if (modifier) |text| {
        const fraction = try unwrap(arena, text);
        parsed.modified = true;
        parsed.modifier_arbitrary = fraction != null;
        value = try std.fmt.allocPrint(arena, "{s}/{s}", .{ value, fraction orelse text });
    }
    parsed.utility = name;
    parsed.value = value;
    parsed.arbitrary = true;
    return true;
}

fn splitName(token: []const u8) ?struct { []const u8, []const u8 } {
    var longest: usize = 0;
    for (dashed_names) |name| {
        if (name.len > longest and token.len > name.len + 1 and token[name.len] == '-' and std.mem.startsWith(u8, token, name))
            longest = name.len;
    }
    if (longest > 0) return .{ token[0..longest], token[longest + 1 ..] };
    const dash = std.mem.findScalar(u8, token, '-') orelse return null;
    if (dash == 0 or dash + 1 == token.len) return null;
    for (token[0..dash]) |c| if (!std.ascii.isLower(c)) return null;
    return .{ token[0..dash], token[dash + 1 ..] };
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

fn isName(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| if (!std.ascii.isLower(c) and c != '-') return false;
    return true;
}

/// `--x`
fn isVariable(text: []const u8) bool {
    const name = std.mem.cutPrefix(u8, text, "--") orelse return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c < 0x80) return false;
    return name.len > 0;
}

/// Whether a utility can have `value` in its brackets. Only a custom property
/// can hold a block: a template's `w-[{{ size }}px]` stands for a class that is
/// not known here, as dots do in prose. Only colors start with a `#`.
fn isPossibleValue(value: []const u8) bool {
    if (std.mem.findNone(u8, value, ".") == null) return false;
    if (value[0] == '#') {
        const end = for (value[1..], 1..) |c, i| {
            if (!std.ascii.isAlphanumeric(c) and c != '-') break i;
        } else value.len;
        if (!color.isHex(value[0..end])) return false;
    }
    var quote: u8 = 0;
    for (value) |c| switch (c) {
        '"', '\'' => if (quote == 0) {
            quote = c;
        } else if (quote == c) {
            quote = 0;
        },
        '{', '}' => if (quote == 0) return false,
        else => {},
    };
    return true;
}

/// Only a number or a function can be negative.
fn hasOpposite(value: []const u8) bool {
    const digits = if (value[0] == '-' or value[0] == '+') value[1..] else value;
    if (digits.len > 0 and (std.ascii.isDigit(digits[0]) or digits[0] == '.')) return true;
    const open = std.mem.findScalar(u8, value, '(') orelse return false;
    for (value[0..open]) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return open > 0;
}

/// The inside of `[...]`, unless it is empty, the brackets are not a pair or
/// it would end the rule it is put in.
pub fn bracketed(text: []const u8) ?[]const u8 {
    const inner = enclosed(text, '[', ']') orelse return null;
    return if (tokenizer.isSelfContained(inner)) inner else null;
}

fn enclosed(text: []const u8, open: u8, close: u8) ?[]const u8 {
    if (text.len < 3 or text[0] != open or text[text.len - 1] != close) return null;
    var depth: usize = 0;
    for (text, 0..) |c, i| {
        if (c == open) depth += 1;
        if (c != close) continue;
        depth -= 1;
        if (depth == 0 and i + 1 < text.len) return null;
    }
    return text[1 .. text.len - 1];
}

/// The CSS in `[...]`, or for the variable in `(--x)` or `(length:--x)`.
pub fn unwrap(arena: Allocator, text: []const u8) Error!?[]const u8 {
    if (bracketed(text)) |inner| return try decodeArbitrary(arena, inner);
    const inner = enclosed(text, '(', ')') orelse return null;
    const start = variableStart(inner) orelse return null;
    return try decodeArbitrary(arena, try std.fmt.allocPrint(arena, "{s}var({s})", .{ inner[0..start], inner[start..] }));
}

/// Where the variable starts in `--x` and `length:--x`.
pub fn variableStart(inner: []const u8) ?usize {
    const start = if (std.mem.startsWith(u8, inner, "--")) 0 else (std.mem.find(u8, inner, ":--") orelse return null) + 1;
    if (start > 0 and !isName(inner[0 .. start - 1])) return null;
    return if (inner.len > start + 2) start else null;
}

/// Split at every `separator` outside brackets. Always returns at least one
/// piece.
pub fn splitTopLevel(arena: Allocator, text: []const u8, separator: u8) Error![]const []const u8 {
    var pieces: std.ArrayList([]const u8) = .empty;
    var depth: usize = 0;
    // Only counted outside square brackets, where text may hold just one.
    var parentheses: usize = 0;
    var start: usize = 0;
    for (text, 0..) |c, i| {
        if (c == '[') {
            depth += 1;
        } else if (c == ']') {
            depth -|= 1;
        } else if (depth > 0) {
            continue;
        } else if (c == '(') {
            parentheses += 1;
        } else if (c == ')') {
            parentheses -|= 1;
        } else if (c == separator and parentheses == 0) {
            try pieces.append(arena, text[start..i]);
            start = i + 1;
        }
    }
    try pieces.append(arena, text[start..]);
    return pieces.items;
}

/// Turn the inside of brackets into CSS: `_` is a space (`\_` an underscore)
/// except inside `url()` and in the names of variables, and math operators get
/// the spaces CSS requires.
pub fn decodeArbitrary(arena: Allocator, text: []const u8) Error![]const u8 {
    if (std.mem.findScalar(u8, text, '_') == null) return spaceMathOperators(arena, text);
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, text.len);
    var i: usize = 0;
    while (i < text.len) {
        const rest = text[i..];
        if (std.mem.startsWith(u8, rest, "\\_")) {
            out.appendAssumeCapacity('_');
            i += 2;
        } else if (std.mem.startsWith(u8, rest, "url(")) {
            var end: usize = 4;
            var depth: usize = 1;
            while (end < rest.len and depth > 0) : (end += 1) {
                if (rest[end] == '(') depth += 1 else if (rest[end] == ')') depth -= 1;
            }
            out.appendSliceAssumeCapacity(rest[0..end]);
            i += end;
        } else if (std.mem.startsWith(u8, rest, "var(--")) {
            const end = std.mem.findAny(u8, rest, ",)") orelse rest.len;
            out.appendSliceAssumeCapacity(rest[0..end]);
            i += end;
        } else {
            out.appendAssumeCapacity(if (text[i] == '_') ' ' else text[i]);
            i += 1;
        }
    }
    return spaceMathOperators(arena, out.items);
}

fn isOperator(c: u8) bool {
    return c == '+' or c == '-' or c == '*' or c == '/';
}

/// `calc(100%-1rem)` is invalid CSS; `calc(100% - 1rem)` is what was meant.
fn spaceMathOperators(arena: Allocator, text: []const u8) Error![]const u8 {
    const has_math = for (tables.math_functions) |name| {
        var from: usize = 0;
        while (std.mem.findPos(u8, text, from, name)) |at| : (from = at + 1) {
            if (at + name.len < text.len and text[at + name.len] == '(') break;
        } else continue;
        break true;
    } else false;
    if (!has_math) return text;

    var out: std.ArrayList(u8) = .empty;
    // Whether each open parenthesis belongs to a math function.
    var in_math: std.ArrayList(bool) = .empty;
    // End of the number, with its unit, being read; and of the one before.
    var number_end: ?usize = null;
    var last_number_end: ?usize = null;
    for (text, 0..) |c, i| {
        if (std.ascii.isDigit(c) or (number_end != null and (c == '%' or std.ascii.isAlphabetic(c)))) {
            number_end = i;
        } else {
            last_number_end = number_end;
            number_end = null;
        }
        const formatting = in_math.items.len > 0 and in_math.items[in_math.items.len - 1];
        switch (c) {
            '(' => {
                try out.append(arena, c);
                var start = i;
                while (start > 0 and (std.ascii.isDigit(text[start - 1]) or std.ascii.isLower(text[start - 1]))) start -= 1;
                const name = text[start..i];
                try in_math.append(arena, contains(&tables.math_functions, name) or (formatting and name.len == 0));
            },
            ')' => {
                try out.append(arena, c);
                _ = in_math.pop();
            },
            ',' => try out.appendSlice(arena, if (formatting) ", " else ","),
            ' ' => if (!formatting or !std.mem.endsWith(u8, out.items, " ")) try out.append(arena, c),
            '+', '-', '*', '/' => {
                if (!formatting) {
                    try out.append(arena, c);
                    continue;
                }
                const written = std.mem.trimEnd(u8, out.items, " ");
                const previous = if (written.len > 0) written[written.len - 1] else 0;
                const next = if (i + 1 < text.len) text[i + 1] else 0;
                const exponent = (previous == 'e' or previous == 'E') and written.len > 1 and std.ascii.isDigit(written[written.len - 2]);
                if (exponent or isOperator(previous) or previous == '(' or previous == ',') {
                    // A sign, not an operator.
                    try out.append(arena, c);
                } else if (i > 0 and text[i - 1] == ' ') {
                    try out.appendSlice(arena, &.{ c, ' ' });
                } else if (std.ascii.isDigit(previous) or std.ascii.isDigit(next) or previous == ')' or next == '(' or
                    isOperator(next) or (last_number_end != null and last_number_end.? + 1 == i))
                {
                    try out.appendSlice(arena, &.{ ' ', c, ' ' });
                } else {
                    // Part of a name, as in `var(--a-b)`.
                    try out.append(arena, c);
                }
            },
            else => try out.append(arena, c),
        }
    }
    return out.items;
}

test "parse" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const Case = struct { []const u8, []const u8, ?[]const u8 };
    for ([_]Case{
        .{ "flex", "flex", null },
        .{ "flex-col", "flex-col", null },
        .{ "p-4", "p", "4" },
        .{ "-mt-4", "mt", "-4" },
        .{ "bg-red-500/50", "bg", "red-500/50" },
        .{ "border-spacing-x-4", "border-spacing-x", "4" },
        .{ "w-1/2", "w", "1/2" },
        .{ "w-[calc(100%-1rem)]", "w", "calc(100% - 1rem)" },
        .{ "-top-[var(--x)]", "top", "calc(var(--x) * -1)" },
        .{ "bg-[rgb(1_2_3)]/50", "bg", "rgb(1 2 3)/50" },
        .{ "[mask-type:luminance]", "mask-type", "luminance" },
        .{ "bg-[url(/a_b.png)]", "bg", "url(/a_b.png)" },
        .{ "w-[var(--a_b,1px_)]", "w", "var(--a_b,1px )" },
        .{ "bg-(--a_b)", "bg", "var(--a_b)" },
        .{ "w-[--x]", "w", "var(--x)" },
        .{ "text-[length:--x]", "text", "var(--x)" },
        .{ "transition-[--x]", "transition", "--x" },
        .{ "[--My_Var2:1px]", "--My_Var2", "1px" },
        .{ "[--x:{a:b}]", "--x", "{a:b}" },
        .{ "content-['{a}']", "content", "'{a}'" },
        .{ "-mt-[-3px]", "mt", "3px" },
        .{ "bg-[#FFF8]", "bg", "#FFF8" },
        .{ "-mt-(--x)", "mt", "calc(var(--x) * -1)" },
        .{ "border-t-(length:--x)", "border-t", "var(--x)" },
        .{ "bg-(--x)/(--y)", "bg", "var(--x)/var(--y)" },
        .{ "bg-red-500/(--y)", "bg", "red-500/(--y)" },
        .{ "bg-(x)", "bg", "(x)" },
        .{ "bg-", "bg-", null },
        .{ "", "", null },
    }) |case| {
        const parsed = try parse(arena.allocator(), case[0]);
        try std.testing.expectEqualStrings(case[1], parsed.utility);
        if (case[2]) |value| try std.testing.expectEqualStrings(value, parsed.value.?) else try std.testing.expectEqual(null, parsed.value);
    }
}

test "variants and importance" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "!md:[&:hover]:p-4", "md:[&:hover]:!p-4", "md:[&:hover]:p-4!" }) |class| {
        const parsed = try parse(arena.allocator(), class);
        try std.testing.expect(parsed.important);
        try std.testing.expectEqualStrings("p-4", parsed.base);
        try std.testing.expectEqual(2, parsed.variants.len);
        try std.testing.expectEqualStrings("[&:hover]", parsed.variants[1]);
    }
}

test "values that mean nothing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "w-[...]", "w-[{{x}}px]", "bg-[${x}]", "bg-[#12]", "text-[color:#ggg]", "shadow-[#12345_1px]", "-mt-[auto]" }) |class|
        try std.testing.expect(!(try parse(arena.allocator(), class)).arbitrary);
}

test "type hints and modifiers" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const hinted = try parse(arena.allocator(), "text-[color:var(--x)]");
    try std.testing.expectEqualStrings("color", hinted.type_hint.?);
    try std.testing.expectEqualStrings("var(--x)", hinted.value.?);
    try std.testing.expect((try parse(arena.allocator(), "bg-[#fff]/[0.5]")).modifier_arbitrary);
    const variable = try parse(arena.allocator(), "md:text-(length:--x)");
    try std.testing.expectEqualStrings("length", variable.type_hint.?);
    try std.testing.expectEqual(1, variable.variants.len);
}

test bracketed {
    try std.testing.expectEqualStrings("a[b]", bracketed("[a[b]]").?);
    try std.testing.expectEqual(null, bracketed("[a]/[b]"));
    try std.testing.expectEqual(null, bracketed("[]"));
    try std.testing.expectEqual(null, bracketed("[&amp;>p]"));
    try std.testing.expectEqual(null, bracketed("['a]"));
}

test "odd class names" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "", "-", "!", "!!", "-[", "-[]", "[", "]", ":", "::", "a:", ":a", "[:]", "w-[", "w-(", "w-(--)", "w-(:--x)", "w-(--x", "(--x)", ")(", "w-]", "--", "-[a]/[b]", "a-[b:]", "/", "a/" }) |name| {
        _ = try parse(arena.allocator(), name);
    }
}
