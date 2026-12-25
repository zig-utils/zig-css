//! Iconify collections, read from `node_modules/@iconify-json` on first use.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const Icon = struct {
    body: []const u8 = "",
    width: ?f64 = null,
    height: ?f64 = null,
    left: ?f64 = null,
    top: ?f64 = null,
};

const Collection = struct {
    icons: std.json.ArrayHashMap(Icon),
    aliases: std.json.ArrayHashMap(struct { parent: []const u8 }) = .{},
    width: f64 = 24,
    height: f64 = 24,

    fn find(self: *const Collection, name: []const u8) ?Icon {
        if (self.icons.map.get(name)) |icon| return icon;
        const alias = self.aliases.map.get(name) orelse return null;
        return self.icons.map.get(alias.parent);
    }
};

pub const Icons = struct {
    arena: Allocator,
    io: Io,
    /// The directory holding `node_modules`.
    root: Io.Dir,
    collections: std.StringHashMapUnmanaged(?Collection) = .empty,

    /// The icon as a CSS `url()`. `name` is `collection-icon`; both parts may
    /// contain dashes, so every split is tried.
    pub fn dataUrl(self: *Icons, name: []const u8) Allocator.Error!?[]const u8 {
        var from: usize = 0;
        while (std.mem.findScalarPos(u8, name, from, '-')) |dash| : (from = dash + 1) {
            const collection = try self.load(name[0..dash]) orelse continue;
            const icon = collection.find(name[dash + 1 ..]) orelse continue;
            return try encode(self.arena, collection, icon);
        }
        return null;
    }

    fn load(self: *Icons, name: []const u8) Allocator.Error!?*const Collection {
        if (!isCollectionName(name)) return null;
        const key = try self.arena.dupe(u8, name);
        const entry = try self.collections.getOrPut(self.arena, key);
        if (!entry.found_existing) entry.value_ptr.* = null;
        if (!entry.found_existing) {
            entry.value_ptr.* = self.read(name) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.FileNotFound, error.NotDir => null,
                else => failed: {
                    std.log.warn("icon collection '{s}' could not be read: {t}", .{ name, err });
                    break :failed null;
                },
            };
        }
        return if (entry.value_ptr.*) |*collection| collection else null;
    }

    fn read(self: *Icons, name: []const u8) !Collection {
        const direct = try std.fmt.allocPrint(self.arena, "node_modules/@iconify-json/{s}/icons.json", .{name});
        return self.readFile(direct) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => self.readFile(try self.findInBunStore(name)),
            else => err,
        };
    }

    /// Bun's isolated installs keep packages in `node_modules/.bun`.
    fn findInBunStore(self: *Icons, name: []const u8) ![]const u8 {
        const prefix = try std.fmt.allocPrint(self.arena, "@iconify-json+{s}@", .{name});
        var store = try self.root.openDir(self.io, "node_modules/.bun", .{ .iterate = true });
        defer store.close(self.io);
        var it = store.iterate();
        while (try it.next(self.io)) |entry| {
            if (std.mem.startsWith(u8, entry.name, prefix))
                return std.fmt.allocPrint(self.arena, "node_modules/.bun/{s}/node_modules/@iconify-json/{s}/icons.json", .{ entry.name, name });
        }
        return error.FileNotFound;
    }

    fn readFile(self: *Icons, path: []const u8) !Collection {
        const text = try self.root.readFileAlloc(self.io, path, self.arena, .limited(64 * 1024 * 1024));
        return std.json.parseFromSliceLeaky(Collection, self.arena, text, .{ .ignore_unknown_fields = true });
    }
};

fn isCollectionName(name: []const u8) bool {
    if (name.len == 0 or !std.ascii.isLower(name[0])) return false;
    for (name) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-') return false;
    return true;
}

fn encode(arena: Allocator, collection: *const Collection, icon: Icon) Allocator.Error![]const u8 {
    const width = icon.width orelse collection.width;
    const height = icon.height orelse collection.height;
    const svg = try std.fmt.allocPrint(
        arena,
        "<svg xmlns='http://www.w3.org/2000/svg' viewBox='{d} {d} {d} {d}' width='{d}' height='{d}'>{s}</svg>",
        .{ icon.left orelse 0, icon.top orelse 0, width, height, width, height, icon.body },
    );
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "url(\"data:image/svg+xml;utf8,");
    var in_space = false;
    for (svg) |c| {
        const space = std.ascii.isWhitespace(c);
        defer in_space = space;
        if (space) {
            if (!in_space) try out.append(arena, ' ');
        } else switch (c) {
            '"' => try out.append(arena, '\''),
            '%', '#', '<', '>', '?' => try out.print(arena, "%{X:0>2}", .{c}),
            else => try out.append(arena, c),
        }
    }
    try out.appendSlice(arena, "\")");
    return out.items;
}

test "an icon from node_modules" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "node_modules/@iconify-json/my-set");
    try tmp.dir.writeFile(io, .{
        .sub_path = "node_modules/@iconify-json/my-set/icons.json",
        .data =
        \\{"prefix":"my-set","width":16,"height":16,"icons":{"arrow-up":{"body":"<path d=\"M0 0\"/>"}},"aliases":{"up":{"parent":"arrow-up"}}}
        ,
    });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var icons: Icons = .{ .arena = arena.allocator(), .io = io, .root = tmp.dir };
    const url = (try icons.dataUrl("my-set-arrow-up")).?;
    try std.testing.expectEqualStrings(
        "url(\"data:image/svg+xml;utf8,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 16 16' width='16' height='16'%3E%3Cpath d='M0 0'/%3E%3C/svg%3E\")",
        url,
    );
    try std.testing.expectEqualStrings(url, (try icons.dataUrl("my-set-up")).?);
    try std.testing.expectEqual(null, try icons.dataUrl("my-set-missing"));
}
