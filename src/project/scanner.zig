//! Reads the content files and collects the classes in them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const compile_class = @import("../engine/compile_class.zig");
const extract = @import("../engine/extract.zig");

pub const Options = struct {
    extract: extract.Options = .{},
    compile_class: ?compile_class.Options = null,
};

pub const Scan = struct {
    classes: extract.Classes,
    compiled: compile_class.Compiled = .empty,
    /// Files changed by compiling classes, by path.
    transformed: std.array_hash_map.String([]const u8) = .empty,
    unreadable: []const []const u8 = &.{},
};

const max_workers = 8;

/// The result is the same whichever file is read first. It lives in `arena`;
/// `gpa` has to be safe to use from several threads.
pub fn scan(gpa: Allocator, arena: Allocator, io: Io, root: Io.Dir, files: []const []const u8, options: Options) (Allocator.Error || Io.Cancelable)!Scan {
    const results = try arena.alloc(FileResult, files.len);
    @memset(results, .{});
    var queue: Queue = .{ .io = io, .root = root, .files = files, .results = results, .options = &options };

    const count = @min(files.len, max_workers, std.Thread.getCpuCount() catch 1);
    var arenas: [max_workers]std.heap.ArenaAllocator = undefined;
    for (arenas[0..count]) |*worker| worker.* = .init(gpa);
    defer for (arenas[0..count]) |*worker| worker.deinit();
    {
        var group: Io.Group = .init;
        defer group.cancel(io);
        for (arenas[0..count]) |*worker| group.async(io, Queue.work, .{ &queue, worker.allocator() });
        try group.await(io);
    }

    var result: Scan = .{ .classes = .{ .arena = arena } };
    var unreadable: std.ArrayList([]const u8) = .empty;
    for (files, results) |file, *found| {
        switch (found.state) {
            .done => {},
            .out_of_memory => return error.OutOfMemory,
            .unreadable => {
                try unreadable.append(arena, file);
                continue;
            },
        }
        for (found.classes) |class| try result.classes.add(class);
        for (found.compiled.keys(), found.compiled.values()) |name, utilities| {
            if (result.compiled.contains(name)) continue;
            const copies = try arena.alloc([]const u8, utilities.len);
            for (copies, utilities) |*copy, utility| copy.* = try arena.dupe(u8, utility);
            try result.compiled.put(arena, try arena.dupe(u8, name), copies);
        }
        if (found.transformed) |text| try result.transformed.put(arena, file, try arena.dupe(u8, text));
    }
    result.unreadable = unreadable.items;
    return result;
}

const FileResult = struct {
    state: enum { done, unreadable, out_of_memory } = .done,
    classes: []const []const u8 = &.{},
    compiled: compile_class.Compiled = .empty,
    transformed: ?[]const u8 = null,
};

const Queue = struct {
    io: Io,
    root: Io.Dir,
    files: []const []const u8,
    results: []FileResult,
    options: *const Options,
    next: std.atomic.Value(usize) = .init(0),

    fn work(self: *Queue, arena: Allocator) Io.Cancelable!void {
        while (true) {
            const index = self.next.fetchAdd(1, .monotonic);
            if (index >= self.files.len) return;
            self.results[index] = self.read(arena, self.files[index]) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.OutOfMemory => .{ .state = .out_of_memory },
                else => .{ .state = .unreadable },
            };
        }
    }

    fn read(self: *Queue, arena: Allocator, path: []const u8) !FileResult {
        var content: []const u8 = try self.root.readFileAlloc(self.io, path, arena, .unlimited);
        var result: FileResult = .{};
        if (self.options.compile_class) |options| {
            result.transformed = try compile_class.transform(arena, content, options, &result.compiled);
            content = result.transformed orelse content;
        }
        var classes: extract.Classes = .{ .arena = arena };
        try extract.extract(&classes, content, self.options.extract);
        result.classes = classes.names.keys();
        return result;
    }
};

test scan {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "a.html", .data = "<a class=\"p-4 flex\"></a>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.html", .data = "<b class=\"flex m-2\"></b><i class=\":tc: p-1\"></i>" });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const result = try scan(std.testing.allocator, arena.allocator(), io, tmp.dir, &.{ "a.html", "b.html", "gone.html" }, .{ .compile_class = .{} });
    const classes = result.classes.names.keys();
    try std.testing.expectEqualStrings("p-4", classes[0]);
    try std.testing.expectEqualStrings("flex", classes[1]);
    try std.testing.expectEqualStrings("m-2", classes[2]);
    try std.testing.expectEqual(1, result.compiled.count());
    try std.testing.expectEqualStrings("b.html", result.transformed.keys()[0]);
    try std.testing.expectEqualStrings("gone.html", result.unreadable[0]);
}
