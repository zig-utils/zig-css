const std = @import("std");
const manifest = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Leave out debug information");

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", manifest.version);

    // `@import("zig_css")` for projects that depend on this one.
    const library = addLibrary(b, "zig_css", target, optimize, strip);
    const program: Program = .{ .b = b, .build_options = build_options };

    const exe = program.add(target, optimize, strip);
    b.installArtifact(exe);

    // `zig build run -Drun-arg=build -Drun-arg=--minify`
    const run = b.addRunArtifact(exe);
    run.addArgs(b.option([]const []const u8, "run-arg", "Argument for `run`; repeat it for more") orelse &.{});
    b.step("run", "Run the command line program").dependOn(&run.step);

    const test_step = b.step("test", "Run all tests");
    const filters = b.option([]const []const u8, "test-filter", "Only run tests whose name contains this") orelse &.{};
    const conformance = b.createModule(.{
        .root_source_file = b.path("test/conformance.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{.{ .name = "zig_css", .module = library }},
    });
    for ([_]struct { []const u8, []const u8, *std.Build.Module }{
        .{ "test-lib", "Test the library", library },
        .{ "test-cli", "Test the command line program", exe.root_module },
        .{ "test-conformance", "Compare with the output of ts-css", conformance },
    }) |suite| {
        const name, const description, const module = suite;
        const run_tests = b.addRunArtifact(b.addTest(.{ .name = name, .root_module = module, .filters = filters }));
        b.step(name, description).dependOn(&run_tests.step);
        test_step.dependOn(&run_tests.step);
    }

    const bench = b.addExecutable(.{
        .name = "benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/benchmark.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "zig_css", .module = addLibrary(b, null, target, .ReleaseFast, strip) }},
        }),
    });
    b.step("bench", "Run the benchmark").dependOn(&b.addRunArtifact(bench).step);

    const fmt = b.addFmt(.{ .paths = &.{ b.path("build.zig"), b.path("src"), b.path("test") }, .check = true });
    b.step("fmt", "Check formatting").dependOn(&fmt.step);

    const release = b.addInstallArtifact(program.add(target, .ReleaseFast, true), .{});
    b.step("release", "Build for speed").dependOn(&release.step);
    const small = b.addInstallArtifact(program.add(target, .ReleaseSmall, true), .{});
    b.step("release-small", "Build for size").dependOn(&small.step);

    const all = b.step("build-all", "Build for every platform");
    for ([_]struct { []const u8, std.Target.Query }{
        .{ "linux-x86_64", .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl } },
        .{ "linux-aarch64", .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .musl } },
        .{ "macos-x86_64", .{ .cpu_arch = .x86_64, .os_tag = .macos } },
        .{ "macos-arm64", .{ .cpu_arch = .aarch64, .os_tag = .macos } },
        .{ "windows-x86_64", .{ .cpu_arch = .x86_64, .os_tag = .windows } },
    }) |platform| {
        const name, const query = platform;
        const install = b.addInstallArtifact(program.add(b.resolveTargetQuery(query), .ReleaseFast, true), .{
            .dest_dir = .{ .override = .{ .custom = b.fmt("dist/{s}", .{name}) } },
        });
        b.step(b.fmt("build-{s}", .{name}), b.fmt("Build for {s}", .{name})).dependOn(&install.step);
        all.dependOn(&install.step);
    }
}

const Program = struct {
    b: *std.Build,
    build_options: *std.Build.Step.Options,

    fn add(self: Program, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, strip: ?bool) *std.Build.Step.Compile {
        const b = self.b;
        const exe = b.addExecutable(.{
            .name = "zig-css",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/main.zig"),
                .target = target,
                .optimize = optimize,
                .strip = strip,
                .imports = &.{.{ .name = "zig_css", .module = addLibrary(b, null, target, optimize, strip) }},
            }),
        });
        exe.root_module.addOptions("build_options", self.build_options);
        return exe;
    }
};

/// Public under `name`, if it has one.
fn addLibrary(b: *std.Build, name: ?[]const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, strip: ?bool) *std.Build.Module {
    const config = b.dependency("zig_config", .{ .target = target, .optimize = optimize });
    const options: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/zig_css.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{.{ .name = "zig_config", .module = config.module("zig_config") }},
    };
    return if (name) |public| b.addModule(public, options) else b.createModule(options);
}
