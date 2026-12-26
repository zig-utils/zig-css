//! Recognising and printing the numbers that appear in class names.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// `12`
pub fn isInteger(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// `12`, but not `0`: how many of something there are, or which one it is.
pub fn isCount(text: []const u8) bool {
    return isInteger(text) and std.mem.findNone(u8, text, "0") != null;
}

/// `12` or `-12`
pub fn isSignedInteger(text: []const u8) bool {
    return isInteger(if (std.mem.startsWith(u8, text, "-")) text[1..] else text);
}

/// `12` or `12.5`
pub fn isDecimal(text: []const u8) bool {
    const whole, const fraction = std.mem.cutScalar(u8, text, '.') orelse return isInteger(text);
    return isInteger(whole) and isInteger(fraction);
}

/// `12.5` or `-12.5`
pub fn isSignedDecimal(text: []const u8) bool {
    return isDecimal(if (std.mem.startsWith(u8, text, "-")) text[1..] else text);
}

/// `12.5%`
pub fn isPercentage(text: []const u8) bool {
    return isDecimal(std.mem.cutSuffix(u8, text, "%") orelse return false);
}

/// A decimal followed by one of `units`.
pub fn hasUnit(text: []const u8, units: []const []const u8) bool {
    for (units) |unit| {
        if (std.mem.cutSuffix(u8, text, unit)) |number| {
            if (isDecimal(number)) return true;
        }
    }
    return false;
}

/// The number at the start of `text`, ignoring whatever follows it.
pub fn leadingFloat(text: []const u8) ?f64 {
    var end: usize = 0;
    if (end < text.len and (text[end] == '-' or text[end] == '+')) end += 1;
    var digits: usize = 0;
    while (end < text.len and std.ascii.isDigit(text[end])) : (end += 1) digits += 1;
    if (end < text.len and text[end] == '.') {
        var after = end + 1;
        while (after < text.len and std.ascii.isDigit(text[after])) : (after += 1) digits += 1;
        if (after > end + 1) end = after;
    }
    if (digits == 0) return null;
    return std.fmt.parseFloat(f64, text[0..end]) catch null;
}

/// The whole of `text` as a number.
pub fn parseWhole(text: []const u8) ?f64 {
    if (!isSignedDecimal(text)) return null;
    return std.fmt.parseFloat(f64, text) catch null;
}

/// The shortest decimal that reads back as `value`.
pub fn print(allocator: Allocator, value: f64) Allocator.Error![]const u8 {
    if (value == 0) return "0";
    return std.fmt.allocPrint(allocator, "{d}", .{value});
}

/// At most six decimals, without trailing zeros.
pub fn printRounded(allocator: Allocator, value: f64) Allocator.Error![]const u8 {
    if (@trunc(value) == value) return print(allocator, value);
    const fixed = try std.fmt.allocPrint(allocator, "{d:.6}", .{value});
    return std.mem.trimEnd(u8, std.mem.trimEnd(u8, fixed, "0"), ".");
}

/// `1/3` as `33.333333%`; null unless both sides are numbers and the
/// denominator is not zero.
pub fn fractionToPercent(allocator: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    const slash = std.mem.findScalar(u8, text, '/') orelse return null;
    const numerator = parseWhole(text[0..slash]) orelse return null;
    const denominator = parseWhole(text[slash + 1 ..]) orelse return null;
    if (denominator == 0) return null;
    return try std.fmt.allocPrint(allocator, "{s}%", .{try printRounded(allocator, numerator / denominator * 100)});
}

/// A value off the spacing scale: `13` is 13 quarter-rems.
pub fn spacingRem(allocator: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    if (!isDecimal(text)) return null;
    const number = std.fmt.parseFloat(f64, text) catch return null;
    return try std.fmt.allocPrint(allocator, "{s}rem", .{try print(allocator, number * 0.25)});
}

/// `-4px` for `4px`, and the other way around. A function cannot take a sign,
/// so it goes through `calc`.
pub fn negate(allocator: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, text, "0")) return text;
    if (std.mem.cutPrefix(u8, text, "-")) |positive| return positive;
    if (std.mem.cutPrefix(u8, text, "+")) |positive| return negate(allocator, positive);
    if (std.mem.findScalar(u8, text, '(') != null) return std.fmt.allocPrint(allocator, "calc({s} * -1)", .{text});
    return std.fmt.allocPrint(allocator, "-{s}", .{text});
}

test "recognises numbers" {
    try std.testing.expect(isDecimal("12.5"));
    try std.testing.expect(!isDecimal("12."));
    try std.testing.expect(!isDecimal(".5"));
    try std.testing.expect(isSignedDecimal("-3"));
    try std.testing.expect(isCount("10"));
    try std.testing.expect(!isCount("0"));
    try std.testing.expect(isPercentage("50%"));
    try std.testing.expect(!isPercentage("%"));
    try std.testing.expect(hasUnit("90deg", &.{ "deg", "rad" }));
}

test negate {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_][2][]const u8{ .{ "4px", "-4px" }, .{ "-4px", "4px" }, .{ "+4px", "-4px" }, .{ "0", "0" }, .{ "var(--x)", "calc(var(--x) * -1)" } };
    for (cases) |case| try std.testing.expectEqualStrings(case[1], try negate(arena.allocator(), case[0]));
}

test "prints numbers" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("33.333333%", (try fractionToPercent(a, "1/3")).?);
    try std.testing.expectEqualStrings("50%", (try fractionToPercent(a, "1/2")).?);
    try std.testing.expectEqual(null, try fractionToPercent(a, "1/0"));
    try std.testing.expectEqualStrings("3.25rem", (try spacingRem(a, "13")).?);
    try std.testing.expectEqualStrings("0.5", try print(a, leadingFloat(".5x").?));
}
