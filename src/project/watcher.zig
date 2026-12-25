//! Notices when the files of a project change.
//!
//! Modification times are compared rather than asking the system for events:
//! it behaves the same everywhere, network drives and containers included, and
//! new files that match a pattern are noticed as well. How often depends on
//! how long looking takes, so that a large project does not keep a core busy.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const glob = @import("glob.zig");

const Stamp = struct { modified: i96, size: u64 };

pub const Snapshot = std.array_hash_map.String(Stamp);

const interval_ms = 100;
/// How long files have to be quiet: saving one can take several steps.
const settle_ms = 50;

pub const Watcher = struct {
    io: Io,
    root: Io.Dir,
    patterns: glob.Set,
    /// Files outside the patterns, such as the config; they may not exist.
    extra: []const []const u8 = &.{},

    pub fn snapshot(self: *const Watcher, arena: Allocator) (Allocator.Error || Io.Cancelable)!Snapshot {
        var result: Snapshot = .empty;
        const found = try self.patterns.find(arena, self.io, self.root);
        for ([_][]const []const u8{ found.files, self.extra }) |paths| for (paths) |path| {
            const stat = self.root.statFile(self.io, path, .{}) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => continue,
            };
            try result.put(arena, path, .{ .modified = stat.mtime.nanoseconds, .size = stat.size });
        };
        return result;
    }

    /// Return once something differs from `before`, with the path of one file
    /// that does, owned by `gpa`.
    pub fn wait(self: *const Watcher, gpa: Allocator, before: *const Snapshot) (Allocator.Error || Io.Cancelable)![]const u8 {
        var arenas: [2]std.heap.ArenaAllocator = .{ .init(gpa), .init(gpa) };
        defer for (&arenas) |*arena| arena.deinit();
        var pause: i64 = interval_ms;
        while (true) {
            try self.io.sleep(.fromMilliseconds(pause), .awake);
            const started: Io.Timestamp = .now(self.io, .awake);
            _ = arenas[0].reset(.retain_capacity);
            var now = try self.snapshot(arenas[0].allocator());
            const elapsed = @divFloor(started.untilNow(self.io, .awake).nanoseconds, std.time.ns_per_ms);
            pause = @intCast(std.math.clamp(elapsed * 10, interval_ms, 2000));

            const changed = try gpa.dupe(u8, difference(before, &now) orelse continue);
            errdefer gpa.free(changed);
            var current: usize = 0;
            while (true) {
                try self.io.sleep(.fromMilliseconds(settle_ms), .awake);
                current = 1 - current;
                _ = arenas[current].reset(.retain_capacity);
                const later = try self.snapshot(arenas[current].allocator());
                if (difference(&now, &later) == null) return changed;
                now = later;
            }
        }
    }
};

/// A file that was changed, added or removed.
fn difference(before: *const Snapshot, after: *const Snapshot) ?[]const u8 {
    for (after.keys(), after.values()) |path, stamp| {
        const old = before.get(path) orelse return path;
        if (old.modified != stamp.modified or old.size != stamp.size) return path;
    }
    for (before.keys()) |path| if (!after.contains(path)) return path;
    return null;
}

test Watcher {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.html", .data = "a" });
    const watcher: Watcher = .{
        .io = io,
        .root = tmp.dir,
        .patterns = try .init(arena.allocator(), &.{"*.html"}),
        .extra = &.{"css.config.json"},
    };
    const before = try watcher.snapshot(arena.allocator());
    try std.testing.expectEqual(1, before.count());
    try std.testing.expectEqual(null, difference(&before, &before));

    try tmp.dir.writeFile(io, .{ .sub_path = "css.config.json", .data = "{}" });
    const changed = try watcher.wait(std.testing.allocator, &before);
    defer std.testing.allocator.free(changed);
    try std.testing.expectEqualStrings("css.config.json", changed);

    const added = try watcher.snapshot(arena.allocator());
    try tmp.dir.deleteFile(io, "a.html");
    const removed = try watcher.snapshot(arena.allocator());
    try std.testing.expectEqualStrings("a.html", difference(&added, &removed).?);
}
