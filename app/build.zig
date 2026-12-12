const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const version = b.option([]const u8, "version", "oi app version") orelse "dev";
    const nanoui = b.dependency("nanoui", .{ .target = target, .optimize = optimize }).module("nanoui");

    const options = b.addOptions();
    options.addOption([]const u8, "version", version);

    // The app is a client of the kernel, not of an `oi serve` process: link
    // the same Zig module the CLI, the C library and the tests use. quickjs-ng
    // and SQLite are compiled in beside it (third_party/ at the repository
    // root).
    const oi_options = b.addOptions();
    oi_options.addOption([]const u8, "version", version);
    oi_options.addOption(bool, "web_ui_gzip", false);

    const cdeps = b.addLibrary(.{
        .name = "oi_app_c",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    addCSources(b, cdeps.root_module, optimize);

    const c = b.addTranslateC(.{
        .root_source_file = b.path("../src/c/oi_c.h"),
        .target = target,
        .optimize = optimize,
    });
    c.addIncludePath(b.path("../third_party/sqlite"));
    c.addIncludePath(b.path("../third_party/quickjs-ng"));

    const oi = b.createModule(.{
        .root_source_file = b.path("../src/oi.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    oi.addImport("c", c.createModule());
    oi.addOptions("build_options", oi_options);
    oi.addAnonymousImport("web_ui", .{ .root_source_file = b.path("../src/web_placeholder.html") });
    oi.linkLibrary(cdeps);

    const imports: []const std.Build.Module.Import = &.{
        .{ .name = "nanoui", .module = nanoui },
        .{ .name = "build_options", .module = options.createModule() },
        .{ .name = "oi", .module = oi },
    };

    const exe = b.addExecutable(.{
        .name = "oi-app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    if (target.result.os.tag == .windows) exe.subsystem = .windows;
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run the oi app").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    }) });
    b.step("test", "Run the oi app tests").dependOn(&b.addRunArtifact(tests).step);
}

fn addCSources(b: *std.Build, m: *std.Build.Module, optimize: std.builtin.OptimizeMode) void {
    const qjs_flags: []const []const u8 = if (optimize == .debug)
        &.{ "-D_GNU_SOURCE", "-w", "-fno-sanitize=undefined" }
    else
        &.{ "-D_GNU_SOURCE", "-DNDEBUG", "-w", "-fno-sanitize=undefined" };
    m.addCSourceFiles(.{
        .root = b.path("../third_party/quickjs-ng"),
        .files = &.{ "quickjs.c", "libregexp.c", "libunicode.c", "dtoa.c" },
        .flags = qjs_flags,
    });
    const sqlite_base = [_][]const u8{
        "-DSQLITE_THREADSAFE=2",
        "-DSQLITE_OMIT_LOAD_EXTENSION",
        "-DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1",
        "-DSQLITE_DQS=0",
        "-DSQLITE_DEFAULT_MEMSTATUS=0",
        "-DSQLITE_TEMP_STORE=2",
        "-DSQLITE_USE_ALLOCA",
        "-DSQLITE_DEFAULT_FOREIGN_KEYS=1",
        "-DSQLITE_LIKE_DOESNT_MATCH_BLOBS",
        "-DSQLITE_DEFAULT_LOOKASIDE=512,64",
        "-DSQLITE_OMIT_DEPRECATED",
        "-DSQLITE_OMIT_SHARED_CACHE",
        "-DSQLITE_OMIT_PROGRESS_CALLBACK",
        "-DSQLITE_OMIT_TRACE",
        "-DSQLITE_OMIT_AUTHORIZATION",
        "-DSQLITE_OMIT_DECLTYPE",
        "-DSQLITE_OMIT_COMPLETE",
        "-DSQLITE_OMIT_TCL_VARIABLE",
        "-DSQLITE_OMIT_UTF16",
        "-w",
        "-fno-sanitize=undefined",
    };
    const sqlite_release = sqlite_base ++ [_][]const u8{"-DNDEBUG"};
    m.addCSourceFiles(.{
        .root = b.path("../third_party/sqlite"),
        .files = &.{"sqlite3.c"},
        .flags = if (optimize == .debug) &sqlite_base else &sqlite_release,
    });
}
