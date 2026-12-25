//! Command line options, declared once and used for both parsing and help.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Option = struct {
    name: []const u8,
    short: ?u8 = null,
    /// What stands for the value in the help; a flag when null.
    value: ?[]const u8 = null,
    help: []const u8,
};

pub const Command = struct {
    name: []const u8,
    /// An operand it needs, such as `file`.
    operand: ?[]const u8 = null,
    help: []const u8,
    options: []const Option = &.{},
    examples: []const []const u8 = &.{},

    fn find(self: *const Command, name: []const u8) ?*const Option {
        for (self.options) |*option| if (std.mem.eql(u8, option.name, name)) return option;
        return null;
    }

    fn findShort(self: *const Command, letter: u8) ?*const Option {
        for (self.options) |*option| if (option.short == letter) return option;
        return null;
    }
};

pub const Parsed = struct {
    operand: ?[]const u8 = null,
    help: bool = false,
    values: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub fn get(self: *const Parsed, name: []const u8) ?[]const u8 {
        return self.values.get(name);
    }

    pub fn has(self: *const Parsed, name: []const u8) bool {
        return self.values.contains(name);
    }

    /// A flag and its `no-` form; whichever was given last counts.
    pub fn toggle(self: *const Parsed, name: []const u8) ?bool {
        return std.mem.eql(u8, self.values.get(name) orelse return null, "true");
    }
};

pub const Error = Allocator.Error || error{InvalidUsage};

/// `message` says what is wrong with `args` on `error.InvalidUsage`.
pub fn parse(arena: Allocator, command: *const Command, args: []const []const u8, message: *[]const u8) Error!Parsed {
    var parsed: Parsed = .{};
    var i: usize = 0;
    var only_operands = false;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (only_operands or arg.len < 2 or arg[0] != '-') {
            if (command.operand == null or parsed.operand != null) return invalid(arena, message, "unexpected argument '{s}'", .{arg});
            parsed.operand = arg;
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            only_operands = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            parsed.help = true;
            continue;
        }
        var given: ?[]const u8 = null;
        var on = true;
        const option = option: {
            if (arg[1] != '-') {
                if (arg.len > 2) given = std.mem.cutPrefix(u8, arg[2..], "=") orelse arg[2..];
                break :option command.findShort(arg[1]);
            }
            const name, given = if (std.mem.cutScalar(u8, arg[2..], '=')) |parts| .{ parts[0], parts[1] } else .{ arg[2..], null };
            if (command.find(name)) |found| break :option found;
            on = false;
            const positive = command.find(std.mem.cutPrefix(u8, name, "no-") orelse break :option null);
            break :option if (positive != null and positive.?.value == null) positive else null;
        } orelse {
            var names: std.ArrayList([]const u8) = .empty;
            for (command.options) |option| try names.append(arena, option.name);
            const name = std.mem.trimStart(u8, arg[0 .. std.mem.findScalar(u8, arg, '=') orelse arg.len], "-");
            if (closest(name, names.items)) |meant| return invalid(arena, message, "unknown option '{s}'. Did you mean '--{s}'?", .{ arg, meant });
            return invalid(arena, message, "unknown option '{s}'", .{arg});
        };

        if (option.value) |what| {
            const value = given orelse blk: {
                i += 1;
                break :blk if (i < args.len) args[i] else return invalid(arena, message, "'{s}' needs a {s}", .{ arg, what });
            };
            try parsed.values.put(arena, option.name, value);
            continue;
        }
        if (given != null) return invalid(arena, message, "'--{s}' does not take a value", .{option.name});
        // `--no-comments` is itself an option of some commands.
        const name = std.mem.cutPrefix(u8, option.name, "no-") orelse option.name;
        const value = if (name.len != option.name.len) !on else on;
        try parsed.values.put(arena, name, if (value) "true" else "false");
    }
    if (command.operand) |what| if (parsed.operand == null and !parsed.help) return invalid(arena, message, "missing {s}", .{what});
    return parsed;
}

/// The one of `names` that `name` is most likely a typo of.
pub fn closest(name: []const u8, names: []const []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    // One letter in four may be wrong: enough for `buid`, too few for `run`.
    var least = name.len / 4 + 1;
    for (names) |candidate| {
        const count = typos(name, candidate) orelse continue;
        if (count >= least) continue;
        least = count;
        best = candidate;
    }
    return best;
}

/// How many letters have to be added, left out, replaced or swapped with the
/// next one to turn `a` into `b`. Null for names that are too long to compare.
fn typos(a: []const u8, b: []const u8) ?usize {
    const longest = 32;
    if (a.len > longest or b.len > longest) return null;
    var rows: [longest + 1][longest + 1]usize = undefined;
    for (0..a.len + 1) |i| rows[i][0] = i;
    for (0..b.len + 1) |j| rows[0][j] = j;
    for (a, 1..) |x, i| for (b, 1..) |y, j| {
        rows[i][j] = @min(rows[i - 1][j] + 1, rows[i][j - 1] + 1, rows[i - 1][j - 1] + @intFromBool(x != y));
        const swapped = i > 1 and j > 1 and x == b[j - 2] and y == a[i - 2];
        if (swapped) rows[i][j] = @min(rows[i][j], rows[i - 2][j - 2] + 1);
    };
    return rows[a.len][b.len];
}

fn invalid(arena: Allocator, message: *[]const u8, comptime format: []const u8, args: anytype) Error {
    message.* = try std.fmt.allocPrint(arena, format, args);
    return error.InvalidUsage;
}

pub fn writeHelp(out: *std.Io.Writer, program: []const u8, command: *const Command) std.Io.Writer.Error!void {
    try out.print("{s}\n\nUsage: {s} {s}", .{ command.help, program, command.name });
    if (command.operand) |operand| try out.print(" <{s}>", .{operand});
    if (command.options.len > 0) try out.writeAll(" [options]\n\nOptions:\n") else try out.writeByte('\n');
    for (command.options) |option| {
        var buffer: [64]u8 = undefined;
        const long = std.fmt.bufPrint(&buffer, "--{s}{s}{s}{s}", .{
            option.name, if (option.value != null) " <" else "", option.value orelse "", if (option.value != null) ">" else "",
        }) catch unreachable; // options are declared in this program
        if (option.short) |letter| try out.print("  -{c}, ", .{letter}) else try out.writeAll("      ");
        try out.print("{s: <22}{s}\n", .{ long, option.help });
    }
    if (command.examples.len > 0) try out.writeAll("\nExamples:\n");
    for (command.examples) |example| try out.print("  {s} {s}\n", .{ program, example });
}

const test_command: Command = .{
    .name = "test",
    .operand = "file",
    .help = "",
    .options = &.{
        .{ .name = "output", .short = 'o', .value = "path", .help = "" },
        .{ .name = "minify", .short = 'm', .help = "" },
        .{ .name = "no-comments", .help = "" },
    },
};

test parse {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var message: []const u8 = "";
    const parsed = try parse(arena.allocator(), &test_command, &.{ "a.css", "--output=x", "-m", "--no-minify", "--no-comments" }, &message);
    try std.testing.expectEqualStrings("a.css", parsed.operand.?);
    try std.testing.expectEqualStrings("x", parsed.get("output").?);
    try std.testing.expectEqual(false, parsed.toggle("minify").?);
    try std.testing.expectEqual(false, parsed.toggle("comments").?);
    try std.testing.expectEqualStrings("y", (try parse(arena.allocator(), &test_command, &.{ "a", "-o", "y" }, &message)).get("output").?);
    try std.testing.expectEqualStrings("-a", (try parse(arena.allocator(), &test_command, &.{ "--", "-a" }, &message)).operand.?);

    for ([_]struct { []const []const u8, []const u8 }{
        .{ &.{"--nope"}, "unknown option '--nope'" },
        .{ &.{"--minfy"}, "unknown option '--minfy'. Did you mean '--minify'?" },
        .{ &.{"--no-output"}, "unknown option '--no-output'" },
        .{ &.{ "a", "-o" }, "'-o' needs a path" },
        .{ &.{ "a", "--minify=1" }, "'--minify' does not take a value" },
        .{ &.{ "a", "b" }, "unexpected argument 'b'" },
        .{ &.{}, "missing file" },
    }) |case| {
        try std.testing.expectError(error.InvalidUsage, parse(arena.allocator(), &test_command, case[0], &message));
        try std.testing.expectEqualStrings(case[1], message);
    }
}

test closest {
    const names = [_][]const u8{ "build", "watch", "init", "check", "clean" };
    for ([_][2][]const u8{ .{ "buid", "build" }, .{ "biuld", "build" }, .{ "wach", "watch" }, .{ "chekc", "check" } }) |case|
        try std.testing.expectEqualStrings(case[1], closest(case[0], &names).?);
    for ([_][]const u8{ "", "x", "run", "deploy" }) |name| try std.testing.expectEqual(null, closest(name, &names));
}
