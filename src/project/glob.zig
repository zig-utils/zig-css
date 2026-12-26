//! Finds files by pattern: `./src/**/*.{html,js}`, `!**/*.test.js`.
//!
//! `*`, `?` and `[a-z]` stay within a name, `**` spans directories. As usual,
//! wildcards skip names that start with a dot; `**` also skips
//! `node_modules`. Name such a directory in the pattern to look inside.
//! The path of a file is that file, even with brackets in it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const expandBraces = @import("../engine/safelist.zig").expandBraces;

/// One pattern without braces.
const Alternative = struct {
    /// Which of the given patterns it came from.
    index: usize,
    /// The directory in front of the first wildcard.
    base: []const u8,
    /// What is matched below `base`.
    segments: []const []const u8,
};

pub const Set = struct {
    patterns: []const []const u8,
    include: []const Alternative,
    /// Matched against the whole path.
    exclude: []const []const []const u8,

    /// `patterns` that start with `!` leave out what the others find.
    pub fn init(arena: Allocator, patterns: []const []const u8) Allocator.Error!Set {
        var include: std.ArrayList(Alternative) = .empty;
        var exclude: std.ArrayList([]const []const u8) = .empty;
        for (patterns, 0..) |pattern, index| {
            var expanded: std.ArrayList([]const u8) = .empty;
            const negated = std.mem.startsWith(u8, pattern, "!");
            try expandBraces(arena, if (negated) pattern[1..] else pattern, &expanded);
            for (expanded.items) |text| {
                const segments = try split(arena, text);
                if (negated) {
                    try exclude.append(arena, segments);
                    continue;
                }
                if (segments.len == 0) continue;
                var fixed: usize = 0;
                while (fixed + 1 < segments.len and !hasWildcard(segments[fixed])) fixed += 1;
                const base = try std.mem.join(arena, "/", segments[0..fixed]);
                try include.append(arena, .{
                    .index = index,
                    .base = if (std.mem.startsWith(u8, text, "/")) try std.mem.concat(arena, u8, &.{ "/", base }) else if (fixed == 0) "." else base,
                    .segments = segments[fixed..],
                });
            }
        }
        return .{ .patterns = patterns, .include = include.items, .exclude = exclude.items };
    }

    /// The directories that are searched, each once.
    pub fn directories(self: *const Set, arena: Allocator) Allocator.Error![]const []const u8 {
        var bases: std.array_hash_map.String(void) = .empty;
        for (self.include) |alternative| try bases.put(arena, alternative.base, {});
        return bases.keys();
    }

    pub const Found = struct {
        /// Sorted, relative to the directory searched from.
        files: []const []const u8,
        /// Patterns that found nothing.
        unmatched: []const []const u8,
        /// Directories that could not be read.
        unreadable: []const []const u8,
    };

    pub fn find(self: *const Set, arena: Allocator, io: Io, root: Io.Dir) (Allocator.Error || Io.Cancelable)!Found {
        const matched = try arena.alloc(bool, self.patterns.len);
        @memset(matched, false);
        var walker: Walker = .{ .arena = arena, .io = io, .set = self, .matched = matched };
        for (try self.directories(arena)) |base| {
            var active: std.ArrayList(Alternative) = .empty;
            for (self.include) |alternative| if (std.mem.eql(u8, alternative.base, base)) try active.append(arena, alternative);
            walker.active = active.items;
            walker.path.clearRetainingCapacity();
            try walker.walk(root, base, if (std.mem.eql(u8, base, ".")) "" else base);
        }
        // `app/[id]/page.tsx` as it is written.
        for (self.patterns, matched) |pattern, *found| {
            if (found.* or pattern.len == 0 or pattern[0] == '!') continue;
            const stat = root.statFile(io, pattern, .{}) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => continue,
            };
            if (stat.kind != .file) continue;
            found.* = true;
            const path = try std.mem.join(arena, "/", try split(arena, pattern));
            try walker.add(if (pattern[0] == '/') try std.mem.concat(arena, u8, &.{ "/", path }) else path);
        }

        const files = walker.files.keys();
        std.mem.sort([]const u8, files, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        var unmatched: std.ArrayList([]const u8) = .empty;
        for (self.patterns, matched) |pattern, found| {
            if (!found and !std.mem.startsWith(u8, pattern, "!")) try unmatched.append(arena, pattern);
        }
        return .{ .files = files, .unmatched = unmatched.items, .unreadable = walker.unreadable.items };
    }
};

const Walker = struct {
    arena: Allocator,
    io: Io,
    set: *const Set,
    active: []const Alternative = &.{},
    matched: []bool,
    /// Names from the base to the current entry.
    path: std.ArrayList([]const u8) = .empty,
    files: std.array_hash_map.String(void) = .empty,
    unreadable: std.ArrayList([]const u8) = .empty,

    /// `prefix` is the path of the directory `name` in `parent`.
    fn walk(self: *Walker, parent: Io.Dir, name: []const u8, prefix: []const u8) (Allocator.Error || Io.Cancelable)!void {
        var dir = parent.openDir(self.io, name, .{ .iterate = true }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            // The pattern is reported as matching nothing.
            error.FileNotFound, error.NotDir => return,
            else => return self.unreadable.append(self.arena, prefix),
        };
        defer dir.close(self.io);
        var entries = dir.iterate();
        while (entries.next(self.io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return self.unreadable.append(self.arena, prefix),
        }) |entry| {
            var kind = entry.kind;
            // Links to files are followed; links to directories may be cycles.
            if (kind == .sym_link or kind == .unknown) {
                const linked = dir.statFile(self.io, entry.name, .{}) catch continue;
                if (kind == .sym_link and linked.kind == .directory) continue;
                kind = linked.kind;
            }
            if (kind != .file and kind != .directory) continue;
            const child = try self.arena.dupe(u8, entry.name);
            try self.path.append(self.arena, child);
            defer _ = self.path.pop();
            const path = if (prefix.len == 0)
                child
            else if (std.mem.endsWith(u8, prefix, "/"))
                try std.mem.concat(self.arena, u8, &.{ prefix, child })
            else
                try std.mem.join(self.arena, "/", &.{ prefix, child });
            if (kind == .file) {
                try self.file(path);
            } else for (self.active) |alternative| if (reaches(alternative.segments, self.path.items)) {
                try self.walk(dir, child, path);
                break;
            };
        }
    }

    fn file(self: *Walker, path: []const u8) Allocator.Error!void {
        var wanted = false;
        for (self.active) |alternative| if (matches(alternative.segments, self.path.items)) {
            self.matched[alternative.index] = true;
            wanted = true;
        };
        if (wanted) try self.add(path);
    }

    /// Take the file, unless a pattern leaves it out.
    fn add(self: *Walker, path: []const u8) Allocator.Error!void {
        const segments = if (self.set.exclude.len > 0) try split(self.arena, path) else &.{};
        for (self.set.exclude) |pattern| if (matches(pattern, segments)) return;
        try self.files.put(self.arena, path, {});
    }
};

fn split(arena: Allocator, path: []const u8) Allocator.Error![]const []const u8 {
    var segments: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |segment| if (!std.mem.eql(u8, segment, ".")) try segments.append(arena, segment);
    return segments.items;
}

fn hasWildcard(segment: []const u8) bool {
    return std.mem.findAny(u8, segment, "*?[") != null;
}

fn crossable(name: []const u8) bool {
    return name[0] != '.' and !std.mem.eql(u8, name, "node_modules");
}

fn matches(pattern: []const []const u8, path: []const []const u8) bool {
    if (pattern.len == 0) return path.len == 0;
    if (std.mem.eql(u8, pattern[0], "**")) {
        if (matches(pattern[1..], path)) return true;
        return path.len > 0 and crossable(path[0]) and matches(pattern, path[1..]);
    }
    return path.len > 0 and matchesName(pattern[0], path[0]) and matches(pattern[1..], path[1..]);
}

/// Whether something below `directory` could match.
fn reaches(pattern: []const []const u8, directory: []const []const u8) bool {
    if (pattern.len == 0) return false;
    if (directory.len == 0) return true;
    if (std.mem.eql(u8, pattern[0], "**")) {
        return (crossable(directory[0]) and reaches(pattern, directory[1..])) or reaches(pattern[1..], directory);
    }
    return matchesName(pattern[0], directory[0]) and reaches(pattern[1..], directory[1..]);
}

fn matchesName(pattern: []const u8, name: []const u8) bool {
    if (name[0] == '.' and pattern[0] != '.') return false;
    return matchesText(pattern, name);
}

fn matchesText(pattern: []const u8, text: []const u8) bool {
    if (pattern.len == 0) return text.len == 0;
    switch (pattern[0]) {
        '*' => {
            const rest = std.mem.trimStart(u8, pattern, "*");
            for (0..text.len + 1) |skipped| if (matchesText(rest, text[skipped..])) return true;
            return false;
        },
        '?' => {
            if (text.len == 0) return false;
            const length = std.unicode.utf8ByteSequenceLength(text[0]) catch 1;
            return matchesText(pattern[1..], text[@min(length, text.len)..]);
        },
        '[' => if (std.mem.findScalarPos(u8, pattern, 2, ']')) |close| {
            if (text.len == 0) return false;
            const negated = pattern[1] == '!' or pattern[1] == '^';
            return inClass(pattern[if (negated) 2 else 1..close], text[0]) != negated and matchesText(pattern[close + 1 ..], text[1..]);
        },
        else => {},
    }
    return text.len > 0 and pattern[0] == text[0] and matchesText(pattern[1..], text[1..]);
}

fn inClass(class: []const u8, c: u8) bool {
    var i: usize = 0;
    while (i < class.len) : (i += 1) {
        if (i + 2 < class.len and class[i + 1] == '-') {
            if (c >= class[i] and c <= class[i + 2]) return true;
            i += 2;
        } else if (class[i] == c) return true;
    }
    return false;
}

test "names" {
    try std.testing.expect(matchesName("*.html", "index.html"));
    try std.testing.expect(!matchesName("*.html", "index.htm"));
    try std.testing.expect(!matchesName("*", ".env"));
    try std.testing.expect(matchesName(".*", ".env"));
    try std.testing.expect(matchesName("p?ge[0-9].*", "page4.ts"));
    try std.testing.expect(!matchesName("[!a-c]*", "apple"));
    try std.testing.expect(matchesName("caf?", "café"));
    try std.testing.expect(matchesName("[slug", "[slug"));
}

fn expectFound(dir: Io.Dir, patterns: []const []const u8, files: []const []const u8, unmatched: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const set: Set = try .init(arena.allocator(), patterns);
    const found = try set.find(arena.allocator(), std.testing.io, dir);
    try std.testing.expectEqual(files.len, found.files.len);
    for (files, found.files) |want, got| try std.testing.expectEqualStrings(want, got);
    try std.testing.expectEqual(unmatched.len, found.unmatched.len);
    for (unmatched, found.unmatched) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "files" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    for ([_][]const u8{
        "index.html", "src/a.ts", "src/deep/er/b.tsx", "src/deep/b.test.ts", "src/.hidden/c.ts", "src/node_modules/d.ts", "src/e.css", "app/[id]/f.js",
    }) |path| {
        if (std.fs.path.dirname(path)) |dir| try tmp.dir.createDirPath(io, dir);
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "" });
    }
    try expectFound(tmp.dir, &.{"./src/**/*.{ts,tsx}"}, &.{ "src/a.ts", "src/deep/b.test.ts", "src/deep/er/b.tsx" }, &.{});
    try expectFound(tmp.dir, &.{ "**/*.ts", "!**/*.test.*", "*.html", "*.vue", "gone/*.js" }, &.{ "index.html", "src/a.ts" }, &.{ "*.vue", "gone/*.js" });
    try expectFound(tmp.dir, &.{ "src/node_modules/*.ts", "src/.hidden/**", "index.html" }, &.{ "index.html", "src/.hidden/c.ts", "src/node_modules/d.ts" }, &.{});
    try expectFound(tmp.dir, &.{"./app/[id]/f.js"}, &.{"app/[id]/f.js"}, &.{});
    try expectFound(tmp.dir, &.{ "app/[id]/f.js", "!app/**", "app/[id]" }, &.{}, &.{"app/[id]"});
    try expectFound(tmp.dir, &.{ "src/*/*.ts", "src/deep/**" }, &.{ "src/deep/b.test.ts", "src/deep/er/b.tsx", "src/node_modules/d.ts" }, &.{});
}
