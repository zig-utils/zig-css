//! A whole build: content files in, one stylesheet out.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const css = @import("../css/css.zig");
const engine = @import("../engine/engine.zig");
const glob = @import("glob.zig");
const scanner = @import("scanner.zig");
const Settings = @import("settings.zig").Settings;
const stylesheet = engine.stylesheet;

pub const Result = struct {
    css: []const u8,
    /// The classes that produced something, in the order they were found.
    classes: []const []const u8,
    /// The files that were read.
    files: []const []const u8,
    /// Generated class name to the utilities it stands for.
    compiled: engine.compile_class.Compiled,
    /// Files changed by compiling classes, by path.
    transformed: std.array_hash_map.String([]const u8),
    /// Things that were probably not intended.
    warnings: []const []const u8,
};

pub const Error = Allocator.Error || Io.Cancelable || error{ InputUnreadable, OutputIsInput };

/// Nothing is written. The result lives in `arena`; `gpa` has to be safe to
/// use from several threads.
pub fn build(gpa: Allocator, arena: Allocator, io: Io, root: Io.Dir, settings: *const Settings) Error!Result {
    const file = &settings.file;
    if (file.input) |path| {
        const paths = [_][]const u8{ try std.fs.path.resolve(arena, &.{path}), try std.fs.path.resolve(arena, &.{file.output}) };
        // Every build would add to what the one before it wrote.
        if (std.mem.eql(u8, paths[0], paths[1])) return error.OutputIsInput;
    }
    var warnings: std.ArrayList([]const u8) = .empty;
    try warnings.appendSlice(arena, settings.warnings);

    const patterns: glob.Set = try .init(arena, file.content);
    const found = try patterns.find(arena, io, root);
    for (found.unmatched) |pattern| try warnings.append(arena, try std.fmt.allocPrint(arena, "Content pattern matched no files: {s}", .{pattern}));
    for (found.unreadable) |path| try warnings.append(arena, try std.fmt.allocPrint(arena, "Could not read directory: {s}", .{path}));

    var scan = try scanner.scan(gpa, arena, io, root, found.files, settings.scanner);
    for (scan.unreadable) |path| try warnings.append(arena, try std.fmt.allocPrint(arena, "Could not read file: {s}", .{path}));
    try engine.safelist.apply(&scan.classes, settings.safelist);

    var icons: engine.icons.Icons = .{ .arena = arena, .io = io, .root = root };
    var generator: engine.generator.Generator = .init(gpa, &settings.engine);
    defer generator.deinit();
    generator.icons = &icons;
    var classes: std.ArrayList([]const u8) = .empty;
    for (scan.classes.names.keys()) |class| if (try generator.add(class)) try classes.append(arena, class);
    for (scan.compiled.keys(), scan.compiled.values()) |name, utilities| try generator.addCompiled(name, utilities);

    if (file.includePreflight) for (settings.engine.preflights) |preflight| if (stylesheet.containsApply(preflight)) {
        try warnings.append(arena, "@apply in a preflight is not expanded and will not reach the browser. Put the CSS in the `input` stylesheet instead.");
        break;
    };

    var authored: ?stylesheet.Result = null;
    if (file.input) |path| {
        const source = css.tokenizer.skipMark(root.readFileAlloc(io, path, arena, .unlimited) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return error.InputUnreadable,
        });
        authored = try stylesheet.process(arena, source, &generator);
        for (authored.?.problems) |problem| {
            const position = css.ast.locate(source, problem.offset);
            const where = .{ path, position.line, position.column, problem.name };
            try warnings.append(arena, switch (problem.kind) {
                .unknown_utility => try std.fmt.allocPrint(arena, "{s}:{d}:{d}: @apply {s}: not a utility this config generates", where),
                .unknown_value => try std.fmt.allocPrint(arena, "{s}:{d}:{d}: theme({s}): no such value in the theme", where),
                .misplaced_apply => try std.fmt.allocPrint(arena, "{s}:{d}:{d}: {s}: only works inside a rule", where),
            });
        }
    }

    const generated = try generator.toCss(arena, .{ .preflight = file.includePreflight });
    const whole = if (authored) |own|
        try std.mem.concat(arena, u8, &.{ own.head, generated, if (generated.len > 0) "\n" else "", own.body })
    else
        generated;
    return .{
        .css = if (file.minify) try css.minify(arena, whole, .important) else whole,
        .classes = classes.items,
        .files = found.files,
        .compiled = scan.compiled,
        .transformed = scan.transformed,
        .warnings = warnings.items,
    };
}

/// Write `text` to `path`, creating its directory. An unchanged file is left
/// alone, so that whatever watches it stays quiet.
pub fn write(arena: Allocator, io: Io, root: Io.Dir, path: []const u8, text: []const u8) !void {
    if (root.readFileAlloc(io, path, arena, .unlimited)) |old| {
        if (std.mem.eql(u8, old, text)) return;
    } else |err| switch (err) {
        error.FileNotFound => if (std.fs.path.dirname(path)) |directory| try root.createDirPath(io, directory),
        else => return err,
    }
    try root.writeFile(io, .{ .sub_path = path, .data = text });
}

/// Where a transformed content file goes: never over the original, whose
/// markers the next build needs.
pub fn transformedPath(arena: Allocator, settings: *const Settings, path: []const u8) Allocator.Error![]const u8 {
    const directory = settings.file.compileClass.outDir orelse std.fs.path.dirname(settings.file.output) orelse ".";
    var relative: []const u8 = std.mem.trimStart(u8, path, "/");
    while (std.mem.cutPrefix(u8, relative, "../")) |rest| relative = rest;
    return std.mem.join(arena, "/", &.{ std.mem.trimEnd(u8, directory, "/"), relative });
}

test build {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/index.html", .data = "<p class=\"flex not-a-utility\"></p><b class=\":tc: p-1\"></b>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app.css", .data = "@import 'x.css';\n.a { @apply p-4 nope; }\n" });
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "css.config.json", .data =
        \\{ "content": ["src/*.html", "gone/*.js"], "input": "app.css", "includePreflight": false, "safelist": ["m-{1,2}"], "compileClass": { "enabled": true } }
    });
    var problem: @import("settings.zig").Problem = .{};
    const settings = try (@import("settings.zig").Loader{ .arena = arena, .io = io, .root = tmp.dir, .problem = &problem }).load(null);
    const result = try build(std.testing.allocator, arena, io, tmp.dir, &settings);

    try std.testing.expectEqual(3, result.classes.len);
    try std.testing.expectEqual(2, result.warnings.len);
    try std.testing.expectEqualStrings("app.css:2:17: @apply nope: not a utility this config generates", result.warnings[1]);
    const compiled = result.compiled.keys()[0];
    const expected = try std.fmt.allocPrint(arena, "@import \"x.css\";.flex{{display:flex}}.m-1{{margin:.25rem}}.m-2{{margin:.5rem}}.{s}{{padding:.25rem}}.a{{padding:1rem}}", .{compiled});
    try std.testing.expectEqualStrings(expected, result.css);
    try std.testing.expectEqualStrings("./dist/src/index.html", try transformedPath(arena, &settings, result.transformed.keys()[0]));

    var same = settings;
    same.file.output = "./x/../app.css";
    try std.testing.expectError(error.OutputIsInput, build(std.testing.allocator, arena, io, tmp.dir, &same));

    try write(arena, io, tmp.dir, "dist/a/b.css", result.css);
    try std.testing.expectEqualStrings(result.css, try tmp.dir.readFileAlloc(io, "dist/a/b.css", arena, .unlimited));
}
