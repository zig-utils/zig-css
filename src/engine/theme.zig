//! The design tokens utilities are resolved against.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Error = Allocator.Error || error{InvalidTheme};

pub const StringMap = std.array_hash_map.String([]const u8);

pub const Color = union(enum) {
    /// `"brand": "#f00"`
    single: []const u8,
    /// `"brand": { "500": "#f00" }`, where `DEFAULT` answers to `brand` alone.
    shades: StringMap,
};

pub const FontSize = struct {
    size: []const u8,
    line_height: ?[]const u8 = null,
};

/// A color whose value depends on the active mode.
pub const ModeToken = struct {
    name: []const u8,
    base: []const u8,
    by_mode: StringMap,
};

pub const default_json = @embedFile("data/default_theme.json");

pub const Theme = struct {
    colors: std.array_hash_map.String(Color) = .empty,
    spacing: StringMap = .empty,
    font_size: std.array_hash_map.String(FontSize) = .empty,
    font_family: std.array_hash_map.String([]const []const u8) = .empty,
    line_height: StringMap = .empty,
    screens: StringMap = .empty,
    containers: StringMap = .empty,
    border_radius: StringMap = .empty,
    box_shadow: StringMap = .empty,
    animation: StringMap = .empty,
    /// Animation name to a complete `@keyframes` rule.
    keyframes: StringMap = .empty,
    /// Mode name to the selector that activates it.
    modes: StringMap = .empty,
    mode_tokens: []const ModeToken = &.{},
    /// Colors that differ from the default palette, for CSS variables.
    custom_colors: std.array_hash_map.String(Color) = .empty,

    /// Build a theme from the defaults with `overrides` merged over them.
    /// Everything is allocated in `arena`, which must outlive the theme.
    pub fn init(arena: Allocator, overrides: ?Value) Error!Theme {
        const defaults = std.json.parseFromSliceLeaky(Value, arena, default_json, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable, // the embedded theme is valid JSON
        };
        var merged = defaults;
        if (overrides) |value| {
            if (value != .object) return error.InvalidTheme;
            var base = value;
            base.object = try value.object.clone(arena);
            const extend = if (base.object.fetchOrderedRemove("extend")) |entry| entry.value else null;
            merged = try mergeJson(arena, merged, base);
            if (extend) |extension| merged = try mergeJson(arena, merged, extension);
        }
        return fromJson(arena, defaults, merged);
    }

    fn fromJson(arena: Allocator, defaults: Value, value: Value) Error!Theme {
        var theme: Theme = .{};
        const object = value.object;

        theme.colors = try decodeColors(arena, object.get("colors"));
        theme.spacing = try decodeStrings(arena, object.get("spacing"));
        theme.line_height = try decodeStrings(arena, object.get("lineHeight"));
        theme.screens = try decodeStrings(arena, object.get("screens"));
        theme.containers = try decodeStrings(arena, object.get("containers"));
        theme.border_radius = try decodeStrings(arena, object.get("borderRadius"));
        theme.box_shadow = try decodeStrings(arena, object.get("boxShadow"));
        theme.animation = try decodeStrings(arena, object.get("animation"));
        theme.modes = try decodeStrings(arena, object.get("modes"));

        if (try section(object.get("fontSize"))) |sizes| {
            var it = sizes.iterator();
            while (it.next()) |entry| try theme.font_size.put(arena, entry.key_ptr.*, try decodeFontSize(arena, entry.value_ptr.*));
        }
        if (try section(object.get("fontFamily"))) |families| {
            var it = families.iterator();
            while (it.next()) |entry| try theme.font_family.put(arena, entry.key_ptr.*, try decodeFamily(arena, entry.value_ptr.*));
        }
        if (try section(object.get("keyframes"))) |animations| {
            var it = animations.iterator();
            while (it.next()) |entry| try theme.keyframes.put(arena, entry.key_ptr.*, try keyframesCss(arena, entry.key_ptr.*, entry.value_ptr.*));
        }

        try theme.collectCustomColors(arena, try decodeColors(arena, defaults.object.get("colors")));
        try theme.extractModes(arena);
        return theme;
    }

    /// `red-500`, `brand` or `brand-dark-muted`: every split between name and
    /// shade is tried, the longest name first.
    pub fn color(self: *const Theme, key: []const u8) ?struct { palette: []const u8, value: []const u8 } {
        if (self.colors.getEntry(key)) |entry| switch (entry.value_ptr.*) {
            .single => |value| return .{ .palette = entry.key_ptr.*, .value = value },
            .shades => |shades| if (shades.get("DEFAULT")) |value| return .{ .palette = entry.key_ptr.*, .value = value },
        };
        var end = key.len;
        while (std.mem.findScalarLast(u8, key[0..end], '-')) |dash| : (end = dash) {
            const entry = self.colors.getEntry(key[0..dash]) orelse continue;
            switch (entry.value_ptr.*) {
                .single => {},
                .shades => |shades| if (shades.get(key[dash + 1 ..])) |value| return .{ .palette = entry.key_ptr.*, .value = value },
            }
        }
        return null;
    }

    fn collectCustomColors(self: *Theme, arena: Allocator, stock: std.array_hash_map.String(Color)) Allocator.Error!void {
        var it = self.colors.iterator();
        while (it.next()) |entry| {
            const name = entry.key_ptr.*;
            const base = stock.get(name);
            switch (entry.value_ptr.*) {
                .single => |value| {
                    if (base) |b| if (b == .single and std.mem.eql(u8, b.single, value)) continue;
                    try self.custom_colors.put(arena, name, .{ .single = value });
                },
                .shades => |shades| {
                    var changed: StringMap = .empty;
                    var shade_it = shades.iterator();
                    while (shade_it.next()) |shade| {
                        if (base) |b| if (b == .shades) if (b.shades.get(shade.key_ptr.*)) |old| {
                            if (std.mem.eql(u8, old, shade.value_ptr.*)) continue;
                        };
                        try changed.put(arena, shade.key_ptr.*, shade.value_ptr.*);
                    }
                    if (changed.count() > 0) try self.custom_colors.put(arena, name, .{ .shades = changed });
                },
            }
        }
    }

    /// A color keyed by mode names (`{ "light": ..., "dark": ... }`) becomes a
    /// single color backed by a CSS variable each mode redefines.
    fn extractModes(self: *Theme, arena: Allocator) Allocator.Error!void {
        if (self.modes.count() == 0) return;
        var tokens: std.ArrayList(ModeToken) = .empty;
        var it = self.colors.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* != .shades) continue;
            const shades = entry.value_ptr.shades;
            if (shades.count() == 0) continue;
            var names_modes = false;
            const only_modes = for (shades.keys()) |key| {
                if (self.modes.contains(key)) {
                    names_modes = true;
                } else if (!std.mem.eql(u8, key, "light")) break false;
            } else true;
            if (!only_modes or !names_modes) continue;

            var by_mode: StringMap = .empty;
            for (self.modes.keys()) |mode| {
                if (shades.get(mode)) |value| try by_mode.put(arena, mode, value);
            }
            const base = shades.get("light") orelse shades.values()[0];
            try tokens.append(arena, .{ .name = entry.key_ptr.*, .base = base, .by_mode = by_mode });
            entry.value_ptr.* = .{ .single = base };
            if (self.custom_colors.getPtr(entry.key_ptr.*)) |custom| custom.* = .{ .single = base };
        }
        self.mode_tokens = tokens.items;
    }
};

/// Objects merge key by key; anything else is replaced by `over`.
pub fn mergeJson(arena: Allocator, base: Value, over: Value) Allocator.Error!Value {
    if (base != .object or over != .object) return over;
    var result = try base.object.clone(arena);
    var it = over.object.iterator();
    while (it.next()) |entry| {
        const merged = if (result.get(entry.key_ptr.*)) |existing|
            try mergeJson(arena, existing, entry.value_ptr.*)
        else
            entry.value_ptr.*;
        try result.put(arena, entry.key_ptr.*, merged);
    }
    return .{ .object = result };
}

fn section(value: ?Value) Error!?std.json.ObjectMap {
    return switch (value orelse return null) {
        .object => |object| object,
        .null => null,
        else => error.InvalidTheme,
    };
}

fn scalar(arena: Allocator, value: Value) Error![]const u8 {
    return switch (value) {
        .string, .number_string => |text| text,
        .integer => |number| std.fmt.allocPrint(arena, "{d}", .{number}),
        .float => |number| std.fmt.allocPrint(arena, "{d}", .{number}),
        else => error.InvalidTheme,
    };
}

fn decodeStrings(arena: Allocator, value: ?Value) Error!StringMap {
    var result: StringMap = .empty;
    const object = try section(value) orelse return result;
    var it = object.iterator();
    while (it.next()) |entry| try result.put(arena, entry.key_ptr.*, try scalar(arena, entry.value_ptr.*));
    return result;
}

fn decodeColors(arena: Allocator, value: ?Value) Error!std.array_hash_map.String(Color) {
    var result: std.array_hash_map.String(Color) = .empty;
    const object = try section(value) orelse return result;
    var it = object.iterator();
    while (it.next()) |entry| {
        try result.put(arena, entry.key_ptr.*, switch (entry.value_ptr.*) {
            .string => |text| .{ .single = text },
            .object => .{ .shades = try decodeStrings(arena, entry.value_ptr.*) },
            else => return error.InvalidTheme,
        });
    }
    return result;
}

/// `"1rem"`, `["1rem", "1.5rem"]` or `["1rem", { "lineHeight": "1.5rem" }]`.
fn decodeFontSize(arena: Allocator, value: Value) Error!FontSize {
    if (value != .array) return .{ .size = try scalar(arena, value) };
    const items = value.array.items;
    if (items.len == 0) return error.InvalidTheme;
    const size = try scalar(arena, items[0]);
    if (items.len == 1) return .{ .size = size };
    if (items[1] != .object) return .{ .size = size, .line_height = try scalar(arena, items[1]) };
    const line_height = items[1].object.get("lineHeight") orelse return .{ .size = size };
    return .{ .size = size, .line_height = try scalar(arena, line_height) };
}

fn decodeFamily(arena: Allocator, value: Value) Error![]const []const u8 {
    if (value != .array) return arena.dupe([]const u8, &.{try scalar(arena, value)});
    const result = try arena.alloc([]const u8, value.array.items.len);
    for (result, value.array.items) |*slot, item| slot.* = try scalar(arena, item);
    return result;
}

fn keyframesCss(arena: Allocator, name: []const u8, steps: Value) Error![]const u8 {
    if (steps != .object) return error.InvalidTheme;
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "@keyframes {s} {{\n", .{name});
    var it = steps.object.iterator();
    while (it.next()) |step| {
        const declarations = try decodeStrings(arena, step.value_ptr.*);
        try out.print(arena, "  {s} {{", .{step.key_ptr.*});
        var decl_it = declarations.iterator();
        while (decl_it.next()) |decl| try out.print(arena, " {s}: {s};", .{ decl.key_ptr.*, decl.value_ptr.* });
        try out.appendSlice(arena, " }\n");
    }
    try out.append(arena, '}');
    return out.items;
}

fn testTheme(arena: Allocator, json: []const u8) !Theme {
    return .init(arena, try std.json.parseFromSliceLeaky(Value, arena, json, .{}));
}

test "overrides merge with the defaults" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const theme = try testTheme(arena.allocator(),
        \\{"colors":{"brand":{"DEFAULT":"#111","dark-muted":"#222"},"red":{"500":"#f00"}},"extend":{"spacing":{"128":"32rem"}}}
    );
    try std.testing.expectEqualStrings("#111", theme.color("brand").?.value);
    try std.testing.expectEqualStrings("#222", theme.color("brand-dark-muted").?.value);
    try std.testing.expectEqualStrings("#f00", theme.color("red-500").?.value);
    try std.testing.expect(theme.color("red-400") != null);
    try std.testing.expectEqualStrings("32rem", theme.spacing.get("128").?);
    try std.testing.expectEqualStrings("1rem", theme.spacing.get("4").?);
    try std.testing.expectEqual(2, theme.custom_colors.count());
}

test "mode colors become tokens" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const theme = try testTheme(arena.allocator(),
        \\{"modes":{"dark":".dark"},"colors":{"surface":{"light":"#fff","dark":"#000"}}}
    );
    try std.testing.expectEqual(1, theme.mode_tokens.len);
    try std.testing.expectEqualStrings("#000", theme.mode_tokens[0].by_mode.get("dark").?);
    try std.testing.expectEqualStrings("#fff", theme.color("surface").?.value);
}

test "a malformed theme is an error" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidTheme, testTheme(arena.allocator(), "{\"colors\":3}"));
}
