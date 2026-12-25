//! Turns `class=":tc: p-4 flex"` into a single generated class.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Error = Allocator.Error;

pub const Options = struct {
    /// What an attribute has to start with.
    trigger: []const u8 = ":tc:",
    /// Put in front of the generated name.
    prefix: []const u8 = "tc-",
};

/// Generated class name to the utilities it stands for, sorted.
pub const Compiled = std.array_hash_map.String([]const []const u8);

/// Replace the marked attributes of `content`, adding their classes to
/// `compiled`. Null when there are none. Everything is allocated in `arena`.
pub fn transform(arena: Allocator, content: []const u8, options: Options, compiled: *Compiled) Error!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var from: usize = 0;
    while (std.mem.findPos(u8, content, from, "class")) |at| {
        from = at + "class".len;
        if (at > 0 and (std.ascii.isAlphanumeric(content[at - 1]) or std.mem.findScalar(u8, "-_$.:@", content[at - 1]) != null)) continue;
        var rest = content[from..];
        rest = std.mem.cutPrefix(u8, rest, "Name") orelse rest;
        rest = std.mem.trimStart(u8, rest, &std.ascii.whitespace);
        rest = std.mem.trimStart(u8, std.mem.cutPrefix(u8, rest, "=") orelse continue, &std.ascii.whitespace);
        if (rest.len == 0 or (rest[0] != '"' and rest[0] != '\'')) continue;
        const start = content.len - rest.len + 1;
        const end = std.mem.findScalarPos(u8, content, start, rest[0]) orelse continue;
        from = end + 1;

        const text = std.mem.trimStart(u8, content[start..end], &std.ascii.whitespace);
        const utilities = try sortedWords(arena, std.mem.cutPrefix(u8, text, options.trigger) orelse continue);
        if (utilities.len == 0) continue;
        const name = try std.fmt.allocPrint(arena, "{s}{s}", .{ options.prefix, try hash(arena, utilities) });
        const entry = try compiled.getOrPut(arena, name);
        if (!entry.found_existing) entry.value_ptr.* = utilities;

        try out.appendSlice(arena, content[copied..start]);
        try out.appendSlice(arena, name);
        copied = end;
    }
    if (copied == 0) return null;
    try out.appendSlice(arena, content[copied..]);
    return out.items;
}

/// The words of `text` without repeats, so that order makes no difference.
fn sortedWords(arena: Allocator, text: []const u8) Error![]const []const u8 {
    var words: std.array_hash_map.String(void) = .empty;
    var it = std.mem.tokenizeAny(u8, text, &std.ascii.whitespace);
    while (it.next()) |word| if (!words.contains(word)) try words.put(arena, try arena.dupe(u8, word), {});
    std.mem.sort([]const u8, words.keys(), {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return words.keys();
}

/// Has to stay the same between versions: the name ends up in built pages.
fn hash(arena: Allocator, utilities: []const []const u8) Error![]const u8 {
    var state: std.hash.Fnv1a_64 = .init();
    for (utilities) |utility| {
        state.update(utility);
        state.update(" ");
    }
    var buffer: [16]u8 = undefined;
    const length = std.fmt.printInt(&buffer, state.final(), 36, .lower, .{});
    return arena.dupe(u8, buffer[0..length]);
}

test transform {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var compiled: Compiled = .empty;
    const html =
        \\<a class=":tc: p-4 flex"></a><b className=' :tc: flex p-4 flex '></b><i class="p-4"></i><u class=":tc:"></u>
    ;
    const result = (try transform(arena.allocator(), html, .{}, &compiled)).?;
    try std.testing.expectEqual(1, compiled.count());
    const name = compiled.keys()[0];
    try std.testing.expect(std.mem.startsWith(u8, name, "tc-"));
    try std.testing.expectEqual(2, compiled.values()[0].len);
    try std.testing.expectEqualStrings("flex", compiled.values()[0][0]);
    const expected = try std.fmt.allocPrint(arena.allocator(),
        \\<a class="{s}"></a><b className='{s}'></b><i class="p-4"></i><u class=":tc:"></u>
    , .{ name, name });
    try std.testing.expectEqualStrings(expected, result);
    try std.testing.expectEqual(null, try transform(arena.allocator(), "<i class=\"p-4\">:tc:</i>", .{}, &compiled));
}
