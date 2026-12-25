//! The config file: finding it, reading it, and turning it into what the
//! engine takes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const zig_config = @import("zig_config");
const skipMark = @import("../css/tokenizer.zig").skipMark;
const engine = @import("../engine/engine.zig");
const Scanner = @import("scanner.zig");
const Config = engine.config.Config;
const Entry = engine.safelist.Entry;

/// The file as it is written.
pub const File = struct {
    /// Files to look for classes in.
    content: []const []const u8 = &.{"./src/**/*.{html,js,ts,jsx,tsx,stx}"},
    output: []const u8 = "./dist/styles.css",
    minify: bool = true,
    watch: bool = false,
    verbose: bool = false,
    /// A stylesheet to process and append.
    input: ?[]const u8 = null,
    includePreflight: bool = true,
    /// Names of built-in base styles, paths of CSS files, or `{ "css": "..." }`.
    preflights: []const Value = &.{.{ .string = "tailwind" }},
    darkMode: engine.config.DarkMode = .class,
    darkClass: []const u8 = "dark",
    theme: ?Value = null,
    fonts: engine.config.Fonts = .{},
    /// Name to utilities, as a string or a list.
    shortcuts: ?Value = null,
    /// Variants to switch off: `{ "print": false }`.
    variants: ?Value = null,
    /// Classes, or `{ "pattern": "bg-*", "variants": ["hover"] }`.
    safelist: []const Value = &.{},
    blocklist: []const []const u8 = &.{},
    layers: []const []const u8 = &.{},
    cssVariables: bool = false,
    colorVariables: []const []const u8 = &.{},
    /// Bundles of `theme`, `shortcuts`, `variants` and `preflights`; what the
    /// file itself says wins.
    presets: []const Preset = &.{},
    compileClass: struct {
        enabled: bool = false,
        trigger: []const u8 = ":tc:",
        classPrefix: []const u8 = "tc-",
        /// Where the changed files go; next to `output` by default.
        outDir: ?[]const u8 = null,
    } = .{},
    attributify: struct {
        enabled: bool = false,
        prefix: []const u8 = "tc-",
        ignoreAttributes: []const []const u8 = &.{},
    } = .{},
    bracketSyntax: struct {
        enabled: bool = false,
        colonSyntax: bool = false,
        aliases: ?Value = null,
    } = .{},
    codeStrings: struct { enabled: bool = true } = .{},

    pub const Preset = struct {
        name: []const u8 = "",
        theme: ?Value = null,
        shortcuts: ?Value = null,
        variants: ?Value = null,
        preflights: []const Value = &.{},
    };
};

pub const Settings = struct {
    /// The config file, if there is one.
    path: ?[]const u8 = null,
    /// Things in it that have no effect.
    warnings: []const []const u8 = &.{},
    file: File,
    engine: Config,
    scanner: Scanner.Options,
    safelist: []const Entry,
};

pub const Error = Allocator.Error || Io.Cancelable || error{InvalidConfig};

/// Says what is wrong when loading returns `error.InvalidConfig`.
pub const Problem = struct { message: []const u8 = "" };

/// The names a config can have; the first that exists is used.
pub const file_names = [_][]const u8{ "css.config.ts", "css.config.js", "css.config.mjs", "css.config.json", "css.config.jsonc" };

/// The config in `root`.
pub fn find(io: Io, root: Io.Dir) ?[]const u8 {
    for (file_names) |name| {
        root.access(io, name, .{}) catch continue;
        return name;
    }
    return null;
}

pub const Loader = struct {
    /// Everything loaded lives here.
    arena: Allocator,
    io: Io,
    /// What relative paths start from.
    root: Io.Dir,
    /// `ZIG_CSS_OUTPUT` and the like override the file.
    environ: ?*const std.process.Environ.Map = null,
    problem: *Problem,

    /// Load `path`, or the config in the directory, or the defaults.
    pub fn load(self: Loader, path: ?[]const u8) Error!Settings {
        const found = path orelse find(self.io, self.root);
        const json = if (found) |file| try self.read(file) else "{}";
        var ignored: std.ArrayList([]const u8) = .empty;
        const file = try self.decode(json, found orelse "", &ignored);
        var settings = try self.resolve(file);
        settings.path = found;
        for (ignored.items) |*key| key.* = try std.fmt.allocPrint(self.arena, "{s}: unknown setting `{s}`", .{ found orelse "environment", key.* });
        settings.warnings = ignored.items;
        return settings;
    }

    fn fail(self: Loader, comptime format: []const u8, args: anytype) Error {
        self.problem.message = try std.fmt.allocPrint(self.arena, format, args);
        return error.InvalidConfig;
    }

    fn read(self: Loader, path: []const u8) Error![]const u8 {
        const extension = std.fs.path.extension(path);
        for ([_][]const u8{ ".ts", ".mts", ".js", ".mjs", ".cjs" }) |script| {
            if (std.mem.eql(u8, extension, script)) return self.evaluate(path);
        }
        const text = skipMark(self.root.readFileAlloc(self.io, path, self.arena, .unlimited) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            error.FileNotFound => return self.fail("{s}: file not found", .{path}),
            else => return self.fail("{s}: {t}", .{ path, err }),
        });
        blankComments(text);
        return text;
    }

    /// Have a JavaScript runtime turn the config into JSON.
    fn evaluate(self: Loader, path: []const u8) Error![]const u8 {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const length = self.root.realPathFile(self.io, path, &buffer) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.FileNotFound => return self.fail("{s}: file not found", .{path}),
            else => return self.fail("{s}: {t}", .{ path, err }),
        };
        const script = @embedFile("evaluate.js");
        const absolute = buffer[0..length];
        const runtimes = [_][]const []const u8{
            &.{ "bun", "-e", script, absolute },
            &.{ "node", "--input-type=module", "-e", script, absolute },
        };
        for (runtimes) |argv| {
            const result = std.process.run(self.arena, self.io, .{ .argv = argv, .cwd = .{ .dir = self.root } }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                error.FileNotFound => continue,
                else => return self.fail("{s}: could not run {s}: {t}", .{ path, argv[0], err }),
            };
            if (result.term == .exited and result.term.exited == 0) return result.stdout;
            return self.fail("{s}: {s}", .{ path, std.mem.trim(u8, result.stderr, &std.ascii.whitespace) });
        }
        return self.fail("{s}: needs bun or node on the PATH; css.config.json works without", .{path});
    }

    fn decode(self: Loader, json: []const u8, path: []const u8, ignored: *std.ArrayList([]const u8)) Error!File {
        var diagnostic: zig_config.Diagnostic = .{};
        return zig_config.decodeJson(File, self.arena, json, .{
            .path = path,
            .env_prefix = "ZIG_CSS",
            .environ = self.environ,
            .diagnostic = &diagnostic,
            .ignored_keys = ignored,
        }) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.ConfigSchemaViolation, error.ConfigValidationFailed => self.fail("{s}", .{diagnostic.message()}),
            else => self.invalidJson(json, path, err),
        };
    }

    fn invalidJson(self: Loader, json: []const u8, path: []const u8, err: anyerror) Error {
        var scanner: std.json.Scanner = .initCompleteInput(self.arena, json);
        var position: std.json.Diagnostics = .{};
        scanner.enableDiagnostics(&position);
        while (true) {
            const token = scanner.next() catch return self.fail("{s}:{d}:{d}: not valid JSON", .{ path, position.getLine(), position.getColumn() });
            if (token == .end_of_document) break;
        }
        return self.fail("{s}: {t}", .{ path, err });
    }

    fn resolve(self: Loader, file: File) Error!Settings {
        const arena = self.arena;
        var theme: ?Value = null;
        var shortcuts: std.array_hash_map.String([]const []const u8) = .empty;
        var variants: std.array_hash_map.String(bool) = .empty;
        var preflights: std.ArrayList([]const u8) = .empty;
        for (file.presets) |preset| {
            theme = try self.mergeTheme(theme, preset.theme);
            try self.addShortcuts(&shortcuts, preset.shortcuts);
            try self.addVariants(&variants, preset.variants);
            try self.addPreflights(&preflights, preset.preflights);
        }
        theme = try self.mergeTheme(theme, file.theme);
        try self.addShortcuts(&shortcuts, file.shortcuts);
        try self.addVariants(&variants, file.variants);
        try self.addPreflights(&preflights, file.preflights);

        var disabled: std.ArrayList([]const u8) = .empty;
        for (variants.keys(), variants.values()) |name, enabled| if (!enabled) try disabled.append(arena, name);

        var aliases: std.array_hash_map.String([]const u8) = .empty;
        if (try self.object("bracketSyntax.aliases", file.bracketSyntax.aliases)) |entries| {
            for (entries.keys(), entries.values()) |name, value| {
                if (value != .string) return self.fail("bracketSyntax.aliases.{s}: expected a string", .{name});
                try aliases.put(arena, name, value.string);
            }
        }

        const safelist = try arena.alloc(Entry, file.safelist.len);
        for (safelist, file.safelist, 0..) |*entry, value, i| entry.* = switch (value) {
            .string => |name| .{ .name = name },
            .object => blk: {
                const Pattern = @FieldType(Entry, "pattern");
                const pattern = std.json.parseFromValueLeaky(Pattern, arena, value, .{}) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return self.fail("safelist[{d}]: expected {{ \"pattern\": \"bg-*\", \"variants\": [\"hover\"] }}", .{i}),
                };
                break :blk .{ .pattern = pattern };
            },
            else => return self.fail("safelist[{d}]: expected a class or a pattern", .{i}),
        };

        return .{
            .file = file,
            .engine = .{
                .theme = engine.theme.Theme.init(arena, theme) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidTheme => return self.fail("theme: a section has the wrong shape; see the theme documentation", .{}),
                },
                .dark_mode = file.darkMode,
                .dark_class = file.darkClass,
                .shortcuts = shortcuts,
                .blocklist = file.blocklist,
                .disabled_variants = disabled.items,
                .color_variables = file.colorVariables,
                .css_variables = file.cssVariables,
                .layers = file.layers,
                .fonts = file.fonts,
                .preflights = preflights.items,
            },
            .scanner = .{
                .extract = .{
                    .code_strings = file.codeStrings.enabled,
                    .groups = if (file.bracketSyntax.enabled) .{ .colon = file.bracketSyntax.colonSyntax, .aliases = aliases } else null,
                    .attributes = if (file.attributify.enabled) .{
                        .prefix = file.attributify.prefix,
                        .ignore = file.attributify.ignoreAttributes,
                    } else null,
                },
                .compile_class = if (file.compileClass.enabled) .{
                    .trigger = file.compileClass.trigger,
                    .prefix = file.compileClass.classPrefix,
                } else null,
            },
            .safelist = safelist,
        };
    }

    fn object(self: Loader, name: []const u8, value: ?Value) Error!?std.json.ObjectMap {
        return switch (value orelse return null) {
            .object => |entries| entries,
            .null => null,
            else => self.fail("{s}: expected an object", .{name}),
        };
    }

    /// `over` on top of `base`, with what it extends worked in.
    fn mergeTheme(self: Loader, base: ?Value, over: ?Value) Error!?Value {
        var entries = try (try self.object("theme", over) orelse return base).clone(self.arena);
        const extension = if (entries.fetchOrderedRemove("extend")) |entry| entry.value else null;
        var merged: Value = .{ .object = entries };
        if (try self.object("theme.extend", extension)) |extend| merged = try engine.theme.mergeJson(self.arena, merged, .{ .object = extend });
        return if (base) |below| try engine.theme.mergeJson(self.arena, below, merged) else merged;
    }

    fn addShortcuts(self: Loader, shortcuts: *std.array_hash_map.String([]const []const u8), value: ?Value) Error!void {
        const entries = try self.object("shortcuts", value) orelse return;
        for (entries.keys(), entries.values()) |name, utilities| {
            var list: std.ArrayList([]const u8) = .empty;
            for (if (utilities == .array) utilities.array.items else &.{utilities}) |item| {
                if (item != .string) return self.fail("shortcuts.{s}: expected a string or a list of strings", .{name});
                var words = std.mem.tokenizeAny(u8, item.string, &std.ascii.whitespace);
                while (words.next()) |word| try list.append(self.arena, word);
            }
            try shortcuts.put(self.arena, name, list.items);
        }
    }

    fn addVariants(self: Loader, variants: *std.array_hash_map.String(bool), value: ?Value) Error!void {
        const entries = try self.object("variants", value) orelse return;
        for (entries.keys(), entries.values()) |name, enabled| {
            if (enabled != .bool) return self.fail("variants.{s}: expected true or false", .{name});
            try variants.put(self.arena, name, enabled.bool);
        }
    }

    fn addPreflights(self: Loader, preflights: *std.ArrayList([]const u8), values: []const Value) Error!void {
        for (values, 0..) |value, i| try preflights.append(self.arena, switch (value) {
            .string => |name| engine.config.base_styles.get(name) orelse blk: {
                if (!std.mem.endsWith(u8, name, ".css"))
                    return self.fail("preflights: there is no \"{s}\"; expected {s} or the path of a CSS file", .{ name, engine.config.base_style_names });
                break :blk skipMark(self.root.readFileAlloc(self.io, name, self.arena, .unlimited) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Canceled => return error.Canceled,
                    else => return self.fail("preflights: {s}: {t}", .{ name, err }),
                });
            },
            .object => |entries| blk: {
                const css = entries.get("css") orelse Value.null;
                if (css != .string) return self.fail("preflights[{d}]: expected {{ \"css\": \"...\" }}", .{i});
                break :blk css.string;
            },
            else => return self.fail("preflights[{d}]: expected a name, a path or {{ \"css\": \"...\" }}", .{i}),
        });
    }
};

/// Replace comments by spaces, so that positions stay the same.
fn blankComments(text: []u8) void {
    var i: usize = 0;
    while (i < text.len) switch (text[i]) {
        '"' => {
            i += 1;
            while (i < text.len and text[i] != '"') i += if (text[i] == '\\') 2 else 1;
            i += 1;
        },
        '/' => {
            const end = if (std.mem.startsWith(u8, text[i..], "//"))
                std.mem.findScalarPos(u8, text, i, '\n') orelse text.len
            else if (std.mem.startsWith(u8, text[i..], "/*"))
                if (std.mem.findPos(u8, text, i + 2, "*/")) |close| close + 2 else text.len
            else
                i + 1;
            if (end > i + 1) for (text[i..end]) |*c| {
                if (c.* != '\n') c.* = ' ';
            };
            i = end;
        },
        else => i += 1,
    };
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    problem: Problem = .{},

    fn init() Fixture {
        return .{ .tmp = std.testing.tmpDir(.{}), .arena = .init(std.testing.allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn load(self: *Fixture, name: []const u8, text: []const u8) !Settings {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = text });
        const loader: Loader = .{ .arena = self.arena.allocator(), .io = std.testing.io, .root = self.tmp.dir, .problem = &self.problem };
        return loader.load(null);
    }

    fn expectProblem(self: *Fixture, text: []const u8, expected: []const u8) !void {
        try std.testing.expectError(error.InvalidConfig, self.load("css.config.json", text));
        if (std.mem.find(u8, self.problem.message, expected) == null) {
            std.debug.print("\"{s}\" is not in \"{s}\"\n", .{ expected, self.problem.message });
            return error.TestExpectedEqual;
        }
    }
};

test "a config file" {
    var fixture: Fixture = .init();
    defer fixture.deinit();
    const settings = try fixture.load("css.config.json",
        \\{
        \\  // Comments are fine.
        \\  "content": ["a//b/*.html"], "minify": false, "darkMode": "media", "typo": 1,
        \\  "presets": [{ "theme": { "colors": { "brand": "#111", "ink": "#222" } }, "shortcuts": { "a": "p-1", "b": "p-2" } }],
        \\  "theme": { "extend": { "colors": { "brand": "#333" } } },
        \\  "shortcuts": { "b": ["p-3 m-3", "flex"] },
        \\  "variants": { "print": false, "hover": true },
        \\  "safelist": ["p-9", { "pattern": "bg-*", "variants": ["hover"] }],
        \\  "preflights": ["forms", { "css": "a{}" }],
        \\  "attributify": { "enabled": true }
        \\}
    );
    try std.testing.expectEqualStrings("a//b/*.html", settings.file.content[0]);
    try std.testing.expectEqualStrings("css.config.json", settings.path.?);
    try std.testing.expectEqualStrings("css.config.json: unknown setting `typo`", settings.warnings[0]);
    try std.testing.expectEqual(.media, settings.engine.dark_mode);
    try std.testing.expectEqualStrings("#333", settings.engine.theme.color("brand").?.value);
    try std.testing.expectEqualStrings("#222", settings.engine.theme.color("ink").?.value);
    try std.testing.expectEqual(3, settings.engine.shortcuts.get("b").?.len);
    try std.testing.expectEqual(1, settings.engine.shortcuts.get("a").?.len);
    try std.testing.expect(!settings.engine.variantEnabled("print"));
    try std.testing.expectEqualStrings("bg-*", settings.safelist[1].pattern.pattern);
    try std.testing.expectEqual(2, settings.engine.preflights.len);
    try std.testing.expect(settings.scanner.extract.attributes != null);
}

test "problems are explained" {
    var fixture: Fixture = .init();
    defer fixture.deinit();
    try fixture.expectProblem("{ \"minify\": \"yes\" }", "minify");
    try fixture.expectProblem("{\n  \"minify\": true,,\n}", "css.config.json:2:");
    try fixture.expectProblem("{ \"shortcuts\": { \"a\": 1 } }", "shortcuts.a");
    try fixture.expectProblem("{ \"preflights\": [\"nope\"] }", "tailwind");
    try fixture.expectProblem("{ \"preflights\": [\"nope.css\"] }", "nope.css: FileNotFound");
    try fixture.expectProblem("{ \"safelist\": [{ \"pattern\": 1 }] }", "safelist[0]");
    try fixture.expectProblem("{ \"theme\": { \"colors\": 3 } }", "theme");
}

test "the environment overrides the file" {
    var fixture: Fixture = .init();
    defer fixture.deinit();
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("ZIG_CSS_OUTPUT", "out.css");
    const loader: Loader = .{
        .arena = fixture.arena.allocator(),
        .io = std.testing.io,
        .root = fixture.tmp.dir,
        .environ = &environ,
        .problem = &fixture.problem,
    };
    try std.testing.expectEqualStrings("out.css", (try loader.load(null)).file.output);
}
