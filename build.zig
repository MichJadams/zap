const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const sdl_dep = b.dependency("sdl", .{
        .target = target,
        .optimize = optimize,
    });
    const sdl_lib = sdl_dep.artifact("SDL3");

    const sdl_c = b.addTranslateC(.{
        .root_source_file = b.addWriteFiles().add("sdl_c.h",
            \\#define SDL_MAIN_HANDLED
            \\#include <SDL3/SDL.h>
        ),
        .target = target,
        .optimize = optimize,
    });
    sdl_c.addIncludePath(sdl_dep.path("include"));

    // stb_truetype gives glyph rasterisation; SDL3 has no TTF support of its own.
    // translate-c supplies the declarations and struct layouts, while the
    // implementation is compiled as a normal C unit so the symbols really exist.
    const stb_c = b.addTranslateC(.{
        .root_source_file = b.addWriteFiles().add("stb_c.h",
            \\#include <stddef.h>
            \\#include "stb_truetype.h"
        ),
        .target = target,
        .optimize = optimize,
    });
    stb_c.addIncludePath(b.path("deps"));

    const exe = b.addExecutable(.{
        .name = "zap",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    exe.root_module.addImport("sdl", sdl_c.createModule());
    exe.root_module.addImport("stb", stb_c.createModule());
    exe.root_module.addIncludePath(b.path("deps"));
    exe.root_module.addCSourceFile(.{
        .file = b.path("deps/stb_impl.c"),
        .flags = &.{},
    });
    exe.root_module.linkLibrary(sdl_lib);

    // The font ships inside the binary so a built Zap needs no external files.
    const assets = b.createModule(.{
        .root_source_file = b.path("src/assets.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe.root_module.addImport("assets", assets);

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run Zap");
    run_step.dependOn(&run_cmd.step);

    const exe_tests = b.addTest(.{ .root_module = exe.root_module });
    const run_tests = b.addRunArtifact(exe_tests);
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_tests.step);
}
