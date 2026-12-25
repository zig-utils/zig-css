//! What the command line can do.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const zig_css = @import("zig_css");
const args = @import("args.zig");
const css = zig_css.css;
const project = zig_css.project;
const Settings = project.Settings;

pub const program = "zig-css";
pub const version = @import("build_options").version;

const config_option: args.Option = .{ .name = "config", .short = 'c', .value = "path", .help = "Path to config file" };
const output_option: args.Option = .{ .name = "output", .short = 'o', .value = "path", .help = "Output CSS file path" };
const print_option: args.Option = .{ .name = "output", .short = 'o', .value = "path", .help = "Write to a file instead of printing" };
const verbose_option: args.Option = .{ .name = "verbose", .help = "Show detailed output" };
const watch_options = [_]args.Option{
    output_option,
    .{ .name = "input", .short = 'i', .value = "path", .help = "Stylesheet to process and append" },
    .{ .name = "content", .value = "pattern", .help = "Content file pattern (overrides config)" },
    config_option,
    .{ .name = "minify", .short = 'm', .help = "Minify CSS output (--no-minify to keep it readable)" },
    .{ .name = "no-preflight", .help = "Skip preflight CSS" },
    verbose_option,
};

const Entry = struct { args.Command, *const fn (*Context) anyerror!void };

pub const commands = [_]Entry{
    .{ .{
        .name = "build",
        .help = "Build CSS from content files",
        .options = &(watch_options ++ [_]args.Option{.{ .name = "watch", .short = 'w', .help = "Watch for file changes" }}),
        .examples = &.{ "build", "build --output ./dist/styles.css", "build --minify --watch", "build --config ./custom.config.json" },
    }, build },
    .{ .{
        .name = "watch",
        .help = "Build and watch for changes",
        .options = &watch_options,
        .examples = &.{ "watch", "watch --output ./dist/styles.css" },
    }, watch },
    .{ .{
        .name = "init",
        .help = "Create a css.config.json file",
        .options = &.{.{ .name = "force", .short = 'f', .help = "Overwrite existing config file" }},
        .examples = &.{ "init", "init --force" },
    }, init },
    .{ .{
        .name = "check",
        .help = "Validate the config without building",
        .options = &.{config_option},
    }, check },
    .{ .{
        .name = "analyze",
        .help = "Analyze utility class usage",
        .options = &.{
            config_option,
            .{ .name = "json", .help = "Output as JSON" },
            .{ .name = "top", .value = "n", .help = "Show top N most used classes (default 10)" },
            verbose_option,
        },
        .examples = &.{ "analyze", "analyze --top 20", "analyze --json" },
    }, analyze },
    .{ .{
        .name = "clean",
        .help = "Remove the output CSS file",
        .options = &.{ config_option, output_option },
    }, clean },
    .{ .{
        .name = "preflight",
        .help = "Generate preflight CSS only",
        .options = &.{.{ .name = "output", .short = 'o', .value = "path", .help = "Output CSS file path (default ./preflight.css)" }},
    }, preflight },
    .{ .{
        .name = "minify",
        .operand = "file",
        .help = "Minify a CSS file and print the result",
        .options = &.{
            print_option,
            .{ .name = "no-comments", .help = "Also remove /*! ... */ comments" },
            .{ .name = "block", .help = "The file holds declarations, as in a style attribute" },
        },
        .examples = &.{ "minify styles.css -o styles.min.css", "minify -" },
    }, minify },
    .{ .{
        .name = "parse",
        .operand = "file",
        .help = "Print the syntax tree of a CSS file as JSON",
        .options = &.{ print_option, .{ .name = "positions", .help = "Include source positions" } },
    }, parse },
    .{ .{ .name = "format", .operand = "file", .help = "Print a CSS file with uniform spacing, on one line", .options = &.{print_option} }, format },
    .{ .{ .name = "version", .help = "Show the version" }, showVersion },
};

/// The user was told what went wrong.
pub const Reported = error{Reported};

pub const Context = struct {
    gpa: Allocator,
    /// Lives as long as the command.
    arena: Allocator,
    io: Io,
    cwd: Io.Dir,
    environ: ?*const std.process.Environ.Map,
    out: *Io.Writer,
    err: *Io.Writer,
    args: args.Parsed = .{},

    fn fail(self: *Context, comptime message: []const u8, values: anytype) error{ Reported, WriteFailed } {
        try self.err.print("❌ " ++ message ++ "\n", values);
        return error.Reported;
    }

    /// The config with the options of the command line on top.
    fn settings(self: *Context, arena: Allocator) !Settings {
        var problem: project.settings.Problem = .{};
        const loader: project.settings.Loader = .{
            .arena = arena,
            .io = self.io,
            .root = self.cwd,
            .environ = self.environ,
            .problem = &problem,
        };
        var result = loader.load(self.args.get("config")) catch |err| switch (err) {
            error.InvalidConfig => return self.fail("Invalid config: {s}", .{problem.message}),
            else => return err,
        };
        const file = &result.file;
        if (self.args.get("output")) |path| file.output = path;
        if (self.args.get("input")) |path| file.input = path;
        if (self.args.get("content")) |pattern| file.content = try arena.dupe([]const u8, &.{pattern});
        if (self.args.toggle("minify")) |on| file.minify = on;
        if (self.args.toggle("preflight")) |on| file.includePreflight = on;
        if (self.args.toggle("verbose")) |on| file.verbose = on;
        return result;
    }

    fn operand(self: *Context) ![]const u8 {
        const path = self.args.operand.?;
        if (std.mem.eql(u8, path, "-")) {
            var reader = Io.File.stdin().readerStreaming(self.io, &.{});
            return reader.interface.allocRemaining(self.arena, .unlimited);
        }
        return self.cwd.readFileAlloc(self.io, path, self.arena, .unlimited) catch |err| switch (err) {
            error.FileNotFound => self.fail("File not found: {s}", .{path}),
            error.OutOfMemory => err,
            else => self.fail("Could not read {s}: {t}", .{ path, err }),
        };
    }

    /// Print `text`, or write it where `--output` says.
    fn emit(self: *Context, text: []const u8) !void {
        const path = self.args.get("output") orelse return self.out.writeAll(text);
        project.builder.write(self.arena, self.io, self.cwd, path, text) catch |err|
            return self.fail("Could not write {s}: {t}", .{ path, err });
    }

    fn printSize(self: *Context, bytes: usize) !void {
        try self.out.print("📦 File size: {d:.2} KB\n", .{@as(f64, @floatFromInt(bytes)) / 1024});
    }
};

fn milliseconds(io: Io, started: Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(started.untilNow(io, .awake).nanoseconds)) / std.time.ns_per_ms;
}

fn runBuild(ctx: *Context, arena: Allocator, settings: *const Settings) !void {
    const file = &settings.file;
    const out = ctx.out;
    try out.writeAll(if (file.verbose) "🚀 Building CSS (verbose mode)...\n" else "🚀 Building CSS...\n");
    if (file.verbose) {
        try out.print("⚙️  Config: {s}\n", .{settings.path orelse "defaults"});
        try out.print("📂 Content patterns: {s}\n", .{try std.mem.join(arena, ", ", file.content)});
        try out.print("🗜️  Minify: {s}\n", .{if (file.minify) "Yes" else "No"});
    }

    const started: Io.Timestamp = .now(ctx.io, .awake);
    const result = project.build(ctx.gpa, arena, ctx.io, ctx.cwd, settings) catch |err| switch (err) {
        error.InputUnreadable => return ctx.fail("Could not read input file: {s}", .{file.input.?}),
        error.OutputIsInput => return ctx.fail("The output would replace the input file: {s}", .{file.output}),
        else => return err,
    };
    project.builder.write(arena, ctx.io, ctx.cwd, file.output, result.css) catch |err|
        return ctx.fail("Could not write {s}: {t}", .{ file.output, err });
    for (result.transformed.keys(), result.transformed.values()) |path, text| {
        const target = try project.builder.transformedPath(arena, settings, path);
        project.builder.write(arena, ctx.io, ctx.cwd, target, text) catch |err|
            return ctx.fail("Could not write {s}: {t}", .{ target, err });
    }
    const duration = milliseconds(ctx.io, started);

    for (result.warnings) |warning| try ctx.err.print("⚠️  {s}\n", .{warning});
    try out.print("✅ Built {d} classes in {d:.2}ms\n📝 Output: {s}\n", .{ result.classes.len, duration, file.output });
    if (result.compiled.count() > 0) {
        try out.print("🔨 Compiled {d} class groups\n📝 Transformed {d} files\n", .{ result.compiled.count(), result.transformed.count() });
        if (file.verbose) for (result.compiled.keys(), result.compiled.values()) |name, utilities| {
            try out.print("  {s} ← {s}\n", .{ name, try std.mem.join(arena, " ", utilities) });
        };
    }
    if (file.verbose) {
        const sorted = try sortedClasses(arena, result.classes);
        try out.print("\n📋 Classes found ({d} in {d} files):\n", .{ sorted.len, result.files.len });
        for (sorted) |class| try out.print("  - {s}\n", .{class});
    }
    try ctx.printSize(result.css.len);
}

fn sortedClasses(arena: Allocator, classes: []const []const u8) ![]const []const u8 {
    const sorted = try arena.dupe([]const u8, classes);
    std.mem.sort([]const u8, sorted, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return sorted;
}

fn build(ctx: *Context) !void {
    const settings = try ctx.settings(ctx.arena);
    if (ctx.args.toggle("watch") orelse settings.file.watch) return watch(ctx);
    try runBuild(ctx, ctx.arena, &settings);
}

/// Every round has its own memory, and reads the config again.
fn watch(ctx: *Context) !void {
    var last_good: ?[]const []const u8 = null;
    var round: usize = 0;
    while (true) : (round += 1) {
        var state: std.heap.ArenaAllocator = .init(ctx.gpa);
        defer state.deinit();
        const arena = state.allocator();

        // A config broken halfway through an edit should not end the watch.
        const settings: ?Settings = ctx.settings(arena) catch |err| switch (err) {
            error.Reported => if (round == 0) return err else null,
            else => return err,
        };
        if (settings) |*current| {
            const content = try ctx.arena.alloc([]const u8, current.file.content.len);
            for (content, current.file.content) |*copy, pattern| copy.* = try ctx.arena.dupe(u8, pattern);
            last_good = content;
        }

        var extra: std.ArrayList([]const u8) = .empty;
        if (ctx.args.get("config")) |path| {
            try extra.append(arena, path);
        } else for (project.settings.file_names) |name| try extra.append(arena, name);
        if (settings) |*current| {
            if (current.file.input) |path| try extra.append(arena, path);
            for (current.file.preflights) |value| if (value == .string and std.mem.endsWith(u8, value.string, ".css"))
                try extra.append(arena, value.string);
        }
        const watcher: project.watcher.Watcher = .{
            .io = ctx.io,
            .root = ctx.cwd,
            .patterns = try .init(arena, last_good.?),
            .extra = extra.items,
        };
        // Taken first, so that nothing saved during the build is missed.
        var before = try watcher.snapshot(arena);
        if (settings) |*current| {
            runBuild(ctx, arena, current) catch |err| switch (err) {
                error.Reported => {},
                else => return err,
            };
            // The build may write files its own patterns match.
            const output = std.mem.cutPrefix(u8, current.file.output, "./") orelse current.file.output;
            if (before.contains(output)) before = try watcher.snapshot(arena);
        }
        try ctx.out.print("\n👀 Watching: {s}\n", .{try std.mem.join(arena, ", ", try watcher.patterns.directories(arena))});
        try ctx.out.flush();
        try ctx.err.flush();

        const changed = try watcher.wait(ctx.gpa, &before);
        defer ctx.gpa.free(changed);
        try ctx.out.print("\n📝 {s} changed, rebuilding...\n", .{changed});
    }
}

const default_config =
    \\{
    \\  "content": ["./src/**/*.{html,js,ts,jsx,tsx,stx}"],
    \\  "output": "./dist/styles.css",
    \\  "minify": false
    \\}
    \\
;

fn init(ctx: *Context) !void {
    const path = "css.config.json";
    if (project.settings.find(ctx.io, ctx.cwd)) |existing| {
        // It would be used instead of the new one.
        if (!std.mem.eql(u8, existing, path)) return ctx.fail("Config file already exists: {s}", .{existing});
        if (!ctx.args.has("force")) return ctx.fail("Config file already exists: {s}. Use --force to overwrite.", .{existing});
    }
    ctx.cwd.writeFile(ctx.io, .{ .sub_path = path, .data = default_config }) catch |err|
        return ctx.fail("Failed to create config file: {t}", .{err});
    try ctx.out.print(
        \\✅ Created {s}
        \\
        \\Next steps:
        \\  1. Update the content paths in {s}
        \\  2. Run: {s} build
        \\
    , .{ path, path, program });
}

fn check(ctx: *Context) !void {
    const settings = try ctx.settings(ctx.arena);
    const patterns: project.glob.Set = try .init(ctx.arena, settings.file.content);
    const found = try patterns.find(ctx.arena, ctx.io, ctx.cwd);
    for (settings.warnings) |warning| try ctx.err.print("⚠️  {s}\n", .{warning});
    for (found.unmatched) |pattern| try ctx.err.print("⚠️  Content pattern matched no files: {s}\n", .{pattern});
    try ctx.out.print("✅ {s} is valid\n📂 Content files: {d}\n", .{ settings.path orelse "The default config", found.files.len });
}

const Usage = struct { class: []const u8, count: usize };

fn analyze(ctx: *Context) !void {
    const arena = ctx.arena;
    const out = ctx.out;
    const top = if (ctx.args.get("top")) |text|
        std.fmt.parseInt(usize, text, 10) catch return ctx.fail("'--top' needs a number, not '{s}'", .{text})
    else
        10;
    const json = ctx.args.has("json");
    const settings = try ctx.settings(arena);
    if (!json) try out.writeAll("🔍 Analyzing utility classes...\n\n");

    const started: Io.Timestamp = .now(ctx.io, .awake);
    const result = project.build(ctx.gpa, arena, ctx.io, ctx.cwd, &settings) catch |err| switch (err) {
        error.InputUnreadable => return ctx.fail("Could not read input file: {s}", .{settings.file.input.?}),
        error.OutputIsInput => return ctx.fail("The output would replace the input file: {s}", .{settings.file.output}),
        else => return err,
    };
    const duration = milliseconds(ctx.io, started);
    for (result.warnings) |warning| try ctx.err.print("⚠️  {s}\n", .{warning});

    var usage: std.array_hash_map.String(usize) = .empty;
    var groups: std.array_hash_map.String(usize) = .empty;
    for (result.classes) |class| {
        try usage.put(arena, class, 0);
        const group = try groups.getOrPutValue(arena, utilityRoot(class), 0);
        group.value_ptr.* += 1;
    }
    for (result.files) |path| {
        const text = ctx.cwd.readFileAlloc(ctx.io, path, ctx.gpa, .unlimited) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => continue, // already warned about
        };
        defer ctx.gpa.free(text);
        var words = std.mem.tokenizeAny(u8, text, "\"'`" ++ std.ascii.whitespace);
        while (words.next()) |word| if (usage.getPtr(word)) |count| {
            count.* += 1;
        };
    }
    const by_group = try sortedUsage(arena, &groups);
    const by_class = try sortedUsage(arena, &usage);
    const shown = by_class[0..@min(top, by_class.len)];

    if (json) {
        var stringify: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
        try stringify.beginObject();
        try stringify.objectField("totalClasses");
        try stringify.write(result.classes.len);
        try stringify.objectField("buildTime");
        try stringify.print("{d:.3}", .{duration});
        try stringify.objectField("outputSize");
        try stringify.write(result.css.len);
        try stringify.objectField("utilityGroups");
        try stringify.beginObject();
        for (by_group) |group| {
            try stringify.objectField(group.class);
            try stringify.write(group.count);
        }
        try stringify.endObject();
        try stringify.objectField("topClasses");
        try stringify.write(shown);
        try stringify.endObject();
        return out.writeByte('\n');
    }
    try out.print("📊 Total classes: {d}\n⏱️  Build time: {d:.2}ms\n📦 Output size: {d:.2} KB\n", .{
        result.classes.len, duration, @as(f64, @floatFromInt(result.css.len)) / 1024,
    });
    try out.print("\n🏷️  Utility groups (top {d}):\n", .{top});
    for (by_group[0..@min(top, by_group.len)]) |group| try out.print("  {s: <20} {d} classes\n", .{ group.class, group.count });
    try out.print("\n🔝 Most used classes (top {d}):\n", .{top});
    for (shown) |class| try out.print("  {s: <20} {d}\n", .{ class.class, class.count });
    if (settings.file.verbose) {
        try out.writeAll("\n📋 All classes:\n");
        for (try sortedClasses(arena, result.classes)) |class| try out.print("  - {s}\n", .{class});
    }
}

/// Most used first, in the order they were found otherwise.
fn sortedUsage(arena: Allocator, counts: *const std.array_hash_map.String(usize)) ![]const Usage {
    const list = try arena.alloc(Usage, counts.count());
    for (list, counts.keys(), counts.values()) |*entry, class, count| entry.* = .{ .class = class, .count = count };
    std.mem.sort(Usage, list, {}, struct {
        fn lessThan(_: void, a: Usage, b: Usage) bool {
            return a.count > b.count;
        }
    }.lessThan);
    return list;
}

/// `md:-mt-4!` is an `mt`.
fn utilityRoot(class: []const u8) []const u8 {
    var base = class;
    var depth: usize = 0;
    for (class, 0..) |c, i| switch (c) {
        '[', '(' => depth += 1,
        ']', ')' => depth -|= 1,
        ':' => if (depth == 0) {
            base = class[i + 1 ..];
        },
        else => {},
    };
    base = std.mem.trim(u8, base, "!");
    base = std.mem.cutPrefix(u8, base, "-") orelse base;
    if (std.mem.startsWith(u8, base, "[")) return "arbitrary";
    return base[0 .. std.mem.findScalar(u8, base, '-') orelse base.len];
}

fn clean(ctx: *Context) !void {
    const settings = try ctx.settings(ctx.arena);
    const path = settings.file.output;
    ctx.cwd.deleteFile(ctx.io, path) catch |err| switch (err) {
        error.FileNotFound => return ctx.out.writeAll("ℹ️  Output file does not exist\n"),
        else => return ctx.fail("Failed to remove output file: {t}", .{err}),
    };
    try ctx.out.print("✅ Removed {s}\n", .{path});
}

fn preflight(ctx: *Context) !void {
    const path = ctx.args.get("output") orelse "./preflight.css";
    const text = zig_css.engine.config.base_styles.get("tailwind").?;
    project.builder.write(ctx.arena, ctx.io, ctx.cwd, path, text) catch |err|
        return ctx.fail("Failed to generate preflight CSS: {t}", .{err});
    try ctx.out.print("✅ Generated preflight CSS\n📝 Output: {s}\n", .{path});
    try ctx.printSize(text.len);
}

fn minify(ctx: *Context) !void {
    const source = try ctx.operand();
    const comments: css.printer.Comments = if (ctx.args.toggle("comments") orelse true) .important else .none;
    const result = if (ctx.args.has("block"))
        try css.minifyDeclarations(ctx.arena, source, comments)
    else
        try css.minify(ctx.arena, source, comments);
    try ctx.emit(try std.mem.concat(ctx.arena, u8, &.{ result, "\n" }));
}

fn parse(ctx: *Context) !void {
    const source = try ctx.operand();
    const root = try css.parse(ctx.arena, source);
    var text: Io.Writer.Allocating = .init(ctx.arena);
    var json: std.json.Stringify = .{ .writer = &text.writer, .options = .{ .whitespace = .indent_2 } };
    try css.ast.writeJson(root, &json, .{ .positions = ctx.args.has("positions"), .source = source, .filename = ctx.args.operand.? });
    try text.writer.writeByte('\n');
    try ctx.emit(text.written());
}

fn format(ctx: *Context) !void {
    const result = std.mem.trimEnd(u8, try css.format(ctx.arena, try ctx.operand()), "\n");
    try ctx.emit(try std.mem.concat(ctx.arena, u8, &.{ result, "\n" }));
}

fn showVersion(ctx: *Context) !void {
    try ctx.out.print("{s}\n", .{version});
}

pub fn writeHelp(out: *Io.Writer) !void {
    try out.print("{s} {s}\n\nUtility classes to CSS.\n\nUsage: {s} <command> [options]\n\nCommands:\n", .{ program, version, program });
    for (commands) |entry| {
        const command = entry[0];
        var buffer: [32]u8 = undefined;
        const name = if (command.operand) |operand| std.fmt.bufPrint(&buffer, "{s} <{s}>", .{ command.name, operand }) catch unreachable else command.name;
        try out.print("  {s: <18}{s}\n", .{ name, command.help });
    }
    try out.print("\nRun '{s} <command> --help' for the options of a command.\n", .{program});
}

/// Run what `words`, the arguments after the program name, ask for. Returns
/// the exit code.
pub fn run(ctx: *Context, words: []const []const u8) !u8 {
    if (words.len == 0) {
        try writeHelp(ctx.out);
        return 0;
    }
    var name = words[0];
    var rest = words[1..];
    if (oneOf(name, &.{ "--version", "-v" })) name = "version";
    if (oneOf(name, &.{ "help", "--help", "-h" })) {
        if (rest.len == 0) {
            try writeHelp(ctx.out);
            return 0;
        }
        name = rest[0];
        rest = &.{"--help"};
    }
    for (&commands) |*entry| {
        const command = &entry[0];
        if (!std.mem.eql(u8, command.name, name)) continue;
        var message: []const u8 = "";
        ctx.args = args.parse(ctx.arena, command, rest, &message) catch |err| switch (err) {
            error.InvalidUsage => {
                try ctx.err.print("❌ {s}\n\nRun '{s} {s} --help' for its options.\n", .{ message, program, name });
                return 2;
            },
            else => return err,
        };
        if (ctx.args.help) {
            try args.writeHelp(ctx.out, program, command);
            return 0;
        }
        entry[1](ctx) catch |err| switch (err) {
            error.Reported => return 1,
            else => return err,
        };
        return 0;
    }
    var names: [commands.len][]const u8 = undefined;
    for (&names, commands) |*known, entry| known.* = entry[0].name;
    try ctx.err.print("❌ unknown command '{s}'", .{name});
    if (args.closest(name, &names)) |meant| try ctx.err.print(". Did you mean '{s}'?", .{meant});
    try ctx.err.print("\n\nRun '{s} --help' for a list.\n", .{program});
    return 2;
}

fn oneOf(text: []const u8, options: []const []const u8) bool {
    for (options) |option| if (std.mem.eql(u8, text, option)) return true;
    return false;
}

test utilityRoot {
    try std.testing.expectEqualStrings("mt", utilityRoot("md:hover:-mt-4!"));
    try std.testing.expectEqualStrings("arbitrary", utilityRoot("[&:hover]:[mask:none]"));
    try std.testing.expectEqualStrings("flex", utilityRoot("flex"));
    try std.testing.expectEqualStrings("w", utilityRoot("w-[calc(1px:2)]"));
}

const Run = struct { code: u8, out: []const u8, err: []const u8 };

fn runIn(arena: Allocator, dir: Io.Dir, words: []const []const u8) !Run {
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    var ctx: Context = .{
        .gpa = std.testing.allocator,
        .arena = arena,
        .io = std.testing.io,
        .cwd = dir,
        .environ = null,
        .out = &out.writer,
        .err = &err.writer,
    };
    const code = try run(&ctx, words);
    return .{ .code = code, .out = out.written(), .err = err.written() };
}

fn expectContains(text: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, text, part) != null) return;
    std.debug.print("\"{s}\" is not in:\n{s}\n", .{ part, text });
    return error.TestExpectedEqual;
}

test "from init to clean" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    const dir = tmp.dir;

    try std.testing.expectEqual(0, (try runIn(arena, dir, &.{"init"})).code);
    const again = try runIn(arena, dir, &.{"init"});
    try std.testing.expectEqual(1, again.code);
    try expectContains(again.err, "--force");
    try std.testing.expectEqual(0, (try runIn(arena, dir, &.{ "init", "--force" })).code);

    try expectContains((try runIn(arena, dir, &.{"check"})).err, "matched no files");
    try dir.createDirPath(io, "src");
    try dir.writeFile(io, .{ .sub_path = "src/a.html", .data = "<a class=\"flex gap-4 hover:flex\"></a><a class=\"flex\"></a>" });
    try expectContains((try runIn(arena, dir, &.{"check"})).out, "Content files: 1");

    const built = try runIn(arena, dir, &.{ "build", "--no-preflight", "-m", "-o", "out/x.css" });
    try std.testing.expectEqualStrings("", built.err);
    try expectContains(built.out, "Built 3 classes");
    try std.testing.expectEqualStrings(
        ".flex{display:flex}.gap-4{gap:1rem}.hover\\:flex:hover{display:flex}",
        try dir.readFileAlloc(io, "out/x.css", arena, .unlimited),
    );

    const analyzed = try runIn(arena, dir, &.{ "analyze", "--json", "--top", "1" });
    const stats = try std.json.parseFromSliceLeaky(struct {
        totalClasses: usize,
        topClasses: []const Usage,
        utilityGroups: struct { flex: usize, gap: usize },
    }, arena, analyzed.out, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqual(3, stats.totalClasses);
    try std.testing.expectEqual(2, stats.utilityGroups.flex);
    try std.testing.expectEqual(1, stats.topClasses.len);
    try std.testing.expectEqualStrings("flex", stats.topClasses[0].class);
    try std.testing.expectEqual(2, stats.topClasses[0].count);

    try expectContains((try runIn(arena, dir, &.{ "clean", "-o", "out/x.css" })).out, "Removed out/x.css");
    try expectContains((try runIn(arena, dir, &.{ "clean", "-o", "out/x.css" })).out, "does not exist");
}

test "CSS tools" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.css", .data = "/*! x */ a { color: #ff0000; }" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.css", .data = "color: #ffffff; margin: 0px" });
    try std.testing.expectEqualStrings("/*! x */a{color:red}\n", (try runIn(arena, tmp.dir, &.{ "minify", "a.css" })).out);
    try std.testing.expectEqualStrings("a{color:red}\n", (try runIn(arena, tmp.dir, &.{ "minify", "a.css", "--no-comments" })).out);
    try std.testing.expectEqualStrings("color:#fff;margin:0\n", (try runIn(arena, tmp.dir, &.{ "minify", "--block", "b.css" })).out);
    try expectContains((try runIn(arena, tmp.dir, &.{ "format", "a.css" })).out, "/*! x */a{color:#ff0000}\n");
    try expectContains((try runIn(arena, tmp.dir, &.{ "parse", "a.css" })).out, "\"type\": \"StyleSheet\"");
    const written = try runIn(arena, tmp.dir, &.{ "minify", "a.css", "-o", "out/a.css" });
    try std.testing.expectEqualStrings("", written.out);
    try std.testing.expectEqualStrings("/*! x */a{color:red}\n", try tmp.dir.readFileAlloc(std.testing.io, "out/a.css", arena, .unlimited));
    const missing = try runIn(arena, tmp.dir, &.{ "minify", "gone.css" });
    try std.testing.expectEqual(1, missing.code);
    try expectContains(missing.err, "File not found: gone.css");
}

test "usage" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const cwd: Io.Dir = .cwd();
    try expectContains((try runIn(arena, cwd, &.{})).out, "analyze");
    try expectContains((try runIn(arena, cwd, &.{ "help", "build" })).out, "--no-preflight");
    try std.testing.expectEqualStrings(version ++ "\n", (try runIn(arena, cwd, &.{"--version"})).out);
    try std.testing.expectEqual(2, (try runIn(arena, cwd, &.{"nope"})).code);
    try std.testing.expectEqual(2, (try runIn(arena, cwd, &.{ "build", "--nope" })).code);
}
