//! Compares every class in `conformance/ts-css.json` with what ts-css
//! generates for it. Deliberate differences are in `conformance/ours.json`,
//! and what ts-css does not have in `conformance/additions.json`.

const std = @import("std");
const zig_css = @import("zig_css");
const engine = zig_css.engine;

const StringMap = std.json.ArrayHashMap([]const u8);

/// Indentation and blank lines carry no meaning.
fn normalize(arena: std.mem.Allocator, css: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, css, '\n');
    while (lines.next()) |line| {
        const text = std.mem.trim(u8, line, " ");
        if (text.len > 0) try out.print(arena, "{s}\n", .{text});
    }
    return out.items;
}

test "utilities match ts-css" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const reference = try std.json.parseFromSliceLeaky(StringMap, arena, @embedFile("conformance/ts-css.json"), .{});
    const ours = try std.json.parseFromSliceLeaky(StringMap, arena, @embedFile("conformance/ours.json"), .{});

    const config: engine.config.Config = .{ .theme = try .init(arena, null) };
    var generator: engine.generator.Generator = .init(std.testing.allocator, &config);
    defer generator.deinit();

    var mismatches: usize = 0;
    var it = reference.map.iterator();
    while (it.next()) |entry| {
        generator.reset();
        _ = try generator.add(entry.key_ptr.*);
        const css = try generator.toCss(std.testing.allocator, .{ .preflight = false, .properties = false });
        defer std.testing.allocator.free(css);
        const expected = try normalize(arena, ours.map.get(entry.key_ptr.*) orelse entry.value_ptr.*);
        const actual = try normalize(arena, css);
        if (std.mem.eql(u8, expected, actual)) continue;
        mismatches += 1;
        std.debug.print("--- {s}\nexpected:\n{s}actual:\n{s}", .{ entry.key_ptr.*, expected, actual });
    }
    if (mismatches == 0) return;
    std.debug.print("{d} of {d} classes differ\n", .{ mismatches, reference.map.count() });
    return error.ConformanceMismatch;
}

test "utilities ts-css does not have" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const additions = try std.json.parseFromSliceLeaky(StringMap, arena, @embedFile("conformance/additions.json"), .{});

    const config: engine.config.Config = .{ .theme = try .init(arena, null) };
    var generator: engine.generator.Generator = .init(std.testing.allocator, &config);
    defer generator.deinit();

    var mismatches: usize = 0;
    var it = additions.map.iterator();
    while (it.next()) |entry| {
        generator.reset();
        _ = try generator.add(entry.key_ptr.*);
        const css = try zig_css.css.format(arena, try generator.toCss(arena, .{ .preflight = false, .properties = false }));
        if (std.mem.eql(u8, entry.value_ptr.*, css)) continue;
        mismatches += 1;
        std.debug.print("--- {s}\nexpected: {s}\nactual:   {s}\n", .{ entry.key_ptr.*, entry.value_ptr.*, css });
    }
    if (mismatches == 0) return;
    std.debug.print("{d} of {d} classes differ\n", .{ mismatches, additions.map.count() });
    return error.ConformanceMismatch;
}
