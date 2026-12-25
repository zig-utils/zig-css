const std = @import("std");
const commands = @import("cli/commands.zig");

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const words = try init.minimal.args.toSlice(arena);

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buffer);
    var err = std.Io.File.stderr().writerStreaming(init.io, &err_buffer);

    var ctx: commands.Context = .{
        .gpa = init.gpa,
        .arena = arena,
        .io = init.io,
        .cwd = .cwd(),
        .environ = init.environ_map,
        .out = &out.interface,
        .err = &err.interface,
    };
    const code = commands.run(&ctx, words[@min(1, words.len)..]) catch |failure| code: {
        try ctx.err.print("❌ {t}\n", .{failure});
        break :code 1;
    };
    try ctx.out.flush();
    try ctx.err.flush();
    return code;
}

test {
    _ = commands;
    _ = @import("cli/args.zig");
}
