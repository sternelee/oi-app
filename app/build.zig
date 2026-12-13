const std = @import("std");
// nanoui's build-time side: the APK and iOS app bundle makers.
const nanoui_build = @import("nanoui");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const version = b.option([]const u8, "version", "oi app version") orelse "dev";
    const nanoui_pkg = b.dependency("nanoui", .{ .target = target, .optimize = optimize });
    const nanoui = nanoui_pkg.module("nanoui");
    const nanoui_root = nanoui_pkg.path(".");

    const android = target.result.abi.isAndroid();
    const ios = target.result.os.tag == .ios;

    const options = b.addOptions();
    options.addOption([]const u8, "version", version);

    // The app is a client of the kernel, not of an `oi serve` process: link
    // the same Zig module the CLI, the C library and the tests use. quickjs-ng
    // and SQLite are compiled in beside it (third_party/ at the repository
    // root).
    const oi_options = b.addOptions();
    oi_options.addOption([]const u8, "version", version);
    oi_options.addOption(bool, "web_ui_gzip", false);

    // An Android app is a shared library, and a device's iOS program is
    // linked by Apple's linker from one object: there the C dependencies
    // need position-independent code. Elsewhere the target's default stands
    // (Apple's silicon needs it anyway).
    const cdeps = b.addLibrary(.{
        .name = "oi_app_c",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .pic = if (android or ios) true else null }),
    });
    addCSources(b, cdeps.root_module, optimize);

    const c = b.addTranslateC(.{
        .root_source_file = b.path("../src/c/oi_c.h"),
        .target = target,
        .optimize = optimize,
    });
    c.addIncludePath(b.path("../third_party/sqlite"));
    c.addIncludePath(b.path("../third_party/quickjs-ng"));

    // Zig ships no libc for Android and none of the iOS SDK's headers: there
    // the C dependencies compile against the NDK's sysroot, or Xcode's SDK.
    if (android) {
        if (nanoui_build.android.Sdk.find(b)) |sdk| {
            _ = nanoui_build.android.linkNdk(b, cdeps, sdk);
            // <sysroot>/usr/lib/<triple>/<api>: the headers sit beside, in
            // `usr/include` and the triple's own folder.
            if (sdk.libDir(b, target.result)) |lib_dir| {
                const triple = std.fs.path.dirname(lib_dir) orelse lib_dir;
                const usr = std.fs.path.dirname(std.fs.path.dirname(triple) orelse triple) orelse triple;
                c.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ usr, "include" }) });
                c.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ usr, "include", std.fs.path.basename(triple) }) });
            }
        }
    } else if (ios) {
        if (std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target.result)) |sdk| {
            const include = b.pathJoin(&.{ sdk, "usr/include" });
            cdeps.root_module.addSystemIncludePath(.{ .cwd_relative = include });
            c.addSystemIncludePath(.{ .cwd_relative = include });
        }
    }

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

    const app_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    });

    // The app's identifier on macOS (`macos/package.sh`), iOS and Android.
    const app_id = "dev.oi.app";

    if (android) {
        // An Android app is a library NativeActivity loads, in a signed APK
        // (nanoui's `tools/android/apk.zig`): `zig-out/android/oi.apk`.
        const lib = nanoui_build.android.library(b, .{ .name = "oiapp", .root_module = app_mod, .nanoui = nanoui });
        const opts: nanoui_build.android.Options = .{ .name = "oi", .id = app_id, .icon = b.path("src/icon.png") };
        const apk = nanoui_build.android.apk(b, lib, opts);
        b.getInstallStep().dependOn(&b.addInstallFileWithDir(apk, .prefix, "android/oi.apk").step);
        const run = nanoui_build.android.runOnDevice(b, apk, opts, nanoui_root);
        run.addPassthruArgs();
        b.step("run", "Install oi on the device adb sees and run it").dependOn(&run.step);
        return;
    }

    const exe = b.addExecutable(.{ .name = "oi-app", .root_module = app_mod });
    if (ios) {
        // The program and its Info.plist in `zig-out/ios/oi.app` (nanoui's
        // `tools/ios/bundle.zig`); a device's is linked by Apple's linker.
        const opts: nanoui_build.ios.Options = .{ .name = "oi", .id = app_id };
        const bundle = nanoui_build.ios.app(b, exe, opts);
        b.getInstallStep().dependOn(&b.addInstallDirectory(.{ .source_dir = bundle, .install_dir = .prefix, .install_subdir = "ios/oi.app" }).step);
        if (target.result.abi == .simulator) {
            const run = nanoui_build.ios.runInSimulator(b, bundle, opts, nanoui_root);
            run.addPassthruArgs();
            b.step("run", "Install oi in the booted Simulator and run it").dependOn(&run.step);
        }
        return;
    }

    if (target.result.os.tag == .windows) exe.subsystem = .windows;
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run the oi app").dependOn(&run.step);

    // The tests run on this machine: on a phone there is nothing to run them.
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
