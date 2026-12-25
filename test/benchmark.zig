//! How long generating and minifying take, for the classes ts-css and zig-css
//! are compared on.

const std = @import("std");
const zig_css = @import("zig_css");

const rounds = 50;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const reference = try std.json.parseFromSliceLeaky(std.json.ArrayHashMap([]const u8), arena, @embedFile("conformance/ts-css.json"), .{});
    const classes = reference.map.keys();
    const config: zig_css.Config = .{ .theme = try .init(arena, null) };
    var generator: zig_css.Generator = .init(init.gpa, &config);
    defer generator.deinit();

    var generating: [rounds]i96 = undefined;
    var minifying: [rounds]i96 = undefined;
    var full: usize = 0;
    var short: usize = 0;
    for (&generating, &minifying) |*generated, *minified| {
        const start: std.Io.Timestamp = .now(init.io, .awake);
        generator.reset();
        for (classes) |class| _ = try generator.add(class);
        const sheet = try generator.toCss(init.gpa, .{});
        defer init.gpa.free(sheet);
        const middle: std.Io.Timestamp = .now(init.io, .awake);
        const small = try zig_css.css.minify(init.gpa, sheet, .important);
        defer init.gpa.free(small);
        const end: std.Io.Timestamp = .now(init.io, .awake);
        generated.* = start.durationTo(middle).nanoseconds;
        minified.* = middle.durationTo(end).nanoseconds;
        full = sheet.len;
        short = small.len;
    }

    var buffer: [512]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try out.interface.print("generate {d} classes: {d:.2}ms ({d} KB)\nminify: {d:.2}ms ({d} KB)\n(median of {d})\n", .{
        classes.len, median(&generating), full / 1024, median(&minifying), short / 1024, rounds,
    });
    try out.interface.flush();
}

fn median(durations: []i96) f64 {
    std.mem.sort(i96, durations, {}, std.sort.asc(i96));
    return @as(f64, @floatFromInt(durations[durations.len / 2])) / std.time.ns_per_ms;
}
