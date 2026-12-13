//! oi's native desktop client: a conversation with the oi kernel running in
//! this same process, drawn with nanoui.
const std = @import("std");
const builtin = @import("builtin");
const nanoui = @import("nanoui");
const app_mod = @import("app.zig");
const view = @import("view.zig");
const client_mod = @import("client.zig");
const theme = @import("theme.zig");
const build_options = @import("build_options");
const App = app_mod.App;

const usage =
    \\oi-app — oi's native client, built with nanoui
    \\
    \\usage:
    \\  oi-app [--cwd DIR] [--config-dir DIR] [--oi PATH] [--light|--dark]
    \\  oi-app --demo                 show a local sample conversation
    \\  oi-app --settings             open settings on launch
    \\  oi-app --version
    \\
    \\The app links oi's kernel and runs the agent in this process. There is
    \\no `oi serve` daemon. `--oi` points at an `oi` binary for the sandbox
    \\helper (also OI_SANDBOX_HELPER); without one the optional OS sandbox is
    \\unavailable.
    \\
    \\Configuration (providers, MCP servers and plugins) lives in the app's
    \\own directory, not ~/.config/oi: --config-dir, else OI_APP_CONFIG_DIR,
    \\else ~/Library/Application Support/oi-app on macOS,
    \\%APPDATA%/oi-app on Windows, or $XDG_CONFIG_HOME/oi-app on Linux.
    \\
;

const Options = struct {
    demo: bool = false,
    settings: bool = false,
    cwd: []const u8 = "",
    config_dir: []const u8 = "",
    oi_bin: []const u8 = "",
    light: bool = false,
    dark: bool = false,
    help: bool = false,
    version: bool = false,
};

fn parseArgs(args: []const []const u8, opts: *Options) void {
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--demo")) {
            opts.demo = true;
        } else if (std.mem.eql(u8, a, "--settings")) {
            opts.settings = true;
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            opts.help = true;
        } else if (std.mem.eql(u8, a, "--version")) {
            opts.version = true;
        } else if (std.mem.eql(u8, a, "--light")) {
            opts.light = true;
        } else if (std.mem.eql(u8, a, "--dark")) {
            opts.dark = true;
        } else if (std.mem.eql(u8, a, "--cwd") and i + 1 < args.len) {
            i += 1;
            opts.cwd = args[i];
        } else if (std.mem.eql(u8, a, "--config-dir") and i + 1 < args.len) {
            i += 1;
            opts.config_dir = args[i];
        } else if (std.mem.eql(u8, a, "--oi") and i + 1 < args.len) {
            i += 1;
            opts.oi_bin = args[i];
        }
    }
}

fn resolveCwd(io: std.Io, env: *const std.process.Environ.Map, a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const home = env.get("HOME") orelse "";
    const p = if (std.mem.eql(u8, raw, "~"))
        home
    else if (std.mem.startsWith(u8, raw, "~/") and home.len > 0)
        try std.fmt.allocPrint(a, "{s}/{s}", .{ home, raw[2..] })
    else if (raw.len == 0) blk: {
        // Finder launches an app with "/" as its working directory.
        const cwd = try std.process.currentPathAlloc(io, a);
        break :blk if (std.mem.eql(u8, cwd, "/") and home.len > 0) home else cwd;
    } else raw;
    if (!std.fs.path.isAbsolute(p)) {
        const cwd = try std.process.currentPathAlloc(io, a);
        return std.fs.path.resolve(a, &.{ cwd, p });
    }
    return p;
}

/// Where the GUI's config home is, before it is created: `--config-dir`,
/// else `OI_APP_CONFIG_DIR`, else the platform's default below.
pub fn configDirPath(io: std.Io, env: *const std.process.Environ.Map, a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var chosen = raw;
    if (chosen.len == 0) chosen = env.get("OI_APP_CONFIG_DIR") orelse "";
    if (chosen.len == 0) {
        if (comptime builtin.os.tag.isDarwin()) {
            chosen = try std.fmt.allocPrint(a, "{s}/Library/Application Support/oi-app", .{env.get("HOME") orelse ""});
        } else if (comptime builtin.os.tag == .windows) {
            const appdata = env.get("APPDATA") orelse try std.fmt.allocPrint(a, "{s}/AppData/Roaming", .{env.get("USERPROFILE") orelse ""});
            chosen = try std.fmt.allocPrint(a, "{s}/oi-app", .{appdata});
        } else {
            const base = if (env.get("XDG_CONFIG_HOME")) |x| (if (x.len > 0) x else try std.fmt.allocPrint(a, "{s}/.config", .{env.get("HOME") orelse ""})) else try std.fmt.allocPrint(a, "{s}/.config", .{env.get("HOME") orelse ""});
            chosen = try std.fmt.allocPrint(a, "{s}/oi-app", .{base});
        }
    }
    return resolveCwd(io, env, a, chosen);
}

/// The GUI's own config home. It is deliberately separate from the CLI's
/// `~/.config/oi`: providers, MCP servers, plugins and GUI permissions all
/// live here, and `OI_CONFIG_DIR` points the kernel at it. The path is shown
/// in Settings and can be overridden with `--config-dir` or
/// `OI_APP_CONFIG_DIR`.
fn resolveConfigDir(io: std.Io, env: *const std.process.Environ.Map, a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const dir = try configDirPath(io, env, a, raw);
    try std.Io.Dir.cwd().createDirPath(io, dir);
    return dir;
}

/// Android starts an app with no `$HOME`. Every path the app and the kernel
/// derive from it (the config home, the kernel's `~/.local/share/oi` session
/// store and `~/.cache/oi`) would hang off the root of the file system,
/// where nothing can be created, and the app would exit at once. The app's
/// own folder stands in as its home. iOS sets `$HOME` to the app's sandbox
/// container, and keeps it.
pub fn ensureHome(env: *std.process.Environ.Map, fallback: []const u8) !void {
    const home = env.get("HOME") orelse "";
    if (home.len > 0 or fallback.len == 0) return;
    try env.put("HOME", fallback);
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

/// Puts `value` in the process's own environment, beside the map the kernel
/// reads its paths from.
pub fn exportEnv(a: std.mem.Allocator, name: [*:0]const u8, value: []const u8) void {
    const z = a.dupeSentinel(u8, value, 0) catch return;
    _ = setenv(name, z, 1);
}

fn onClose(ctx: *anyopaque, _: *nanoui.Window) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    if (app.client) |c| c.attach(null);
    app.window = null;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var opts: Options = .{};
    parseArgs(args, &opts);
    if (opts.help) {
        var buf: [4096]u8 = undefined;
        var w = std.Io.File.stdout().writer(init.io, &buf);
        w.interface.writeAll(usage) catch {};
        w.interface.flush() catch {};
        return 0;
    }
    if (opts.version) {
        var buf: [128]u8 = undefined;
        var w = std.Io.File.stdout().writer(init.io, &buf);
        w.interface.print("oi-app {s}\n", .{build_options.version}) catch {};
        w.interface.flush() catch {};
        return 0;
    }
    if (comptime builtin.abi.isAndroid()) {
        // nanoui copied the activity's folders as the app started.
        const app_home = nanoui.path(arena, .home, "oi-app") catch "";
        if (app_home.len == 0) {
            std.debug.print("oi-app: Android gave the app no folder of its own.\n", .{});
            return 1;
        }
        try ensureHome(init.environ_map, app_home);
        // The kernel's secret store finds its fallback file through the
        // process's own environment (`src/secrets.zig` reads `HOME` with
        // getenv), not through the map above. With no keychain on Android,
        // that 0600 file is where an API key goes, so it is set there too.
        exportEnv(arena, "HOME", app_home);
        // Android has no /tmp: temporary files go to the app's cache.
        const tmpdir = init.environ_map.get("TMPDIR") orelse "";
        if (tmpdir.len == 0) {
            if (nanoui.path(arena, .temp, "oi-app")) |tmp| {
                if (tmp.len > 0) {
                    try init.environ_map.put("TMPDIR", tmp);
                    exportEnv(arena, "TMPDIR", tmp);
                }
            } else |_| {}
        }
    }
    const cwd = try resolveCwd(init.io, init.environ_map, arena, opts.cwd);
    const config_dir = try resolveConfigDir(init.io, init.environ_map, arena, opts.config_dir);
    try init.environ_map.put("OI_CONFIG_DIR", config_dir);

    var client: ?*client_mod.Client = null;
    if (!opts.demo) {
        var helper: []const u8 = opts.oi_bin;
        var helper_owned: ?[]u8 = null;
        if (helper.len == 0) {
            if (client_mod.findOi(init.gpa, init.io, init.environ_map)) |p| {
                helper = p;
                helper_owned = p;
            }
        }
        defer if (helper_owned) |p| init.gpa.free(p);
        var diag: client_mod.Diagnostic = .{};
        client = client_mod.Client.createLocal(init.gpa, init.io, init.environ_map, cwd, helper, &diag) catch |e| {
            std.debug.print("oi-app: could not open the oi kernel: {s}\n", .{@errorName(e)});
            const why = diag.message();
            if (why.len > 0) std.debug.print("  {s}\n", .{why});
            return 1;
        };
    }
    defer if (client) |c| {
        c.stop();
        c.deinit();
    };

    const app = try App.init(init.gpa, init.io, cwd, build_options.version, opts.demo);
    defer app.deinit();
    app.setConfigDir(config_dir);
    app.settings_open = opts.settings;
    if (opts.light) app.look = theme.of(false);
    if (opts.dark) app.look = theme.of(true);
    const nano = try nanoui.App.create(init, .{ .name = "oi" });
    defer nano.destroy();

    app.attach(client, null);
    const window = try nano.newWindow(.{
        .title = "oi",
        .width = 1180,
        .height = 800,
        .min_width = 760,
        .min_height = 540,
        .icon = @embedFile("icon.png"),
        .theme = app.look.theme,
        .content = .{ .view = .init(app, view.view) },
        .on_close = .{ .ctx = app, .func = onClose },
    });
    app.attach(client, window);
    app.setWindowTitle();
    app.composer.focus();
    if (client) |c| {
        try c.start();
        app.start();
    }
    try nano.run();
    return 0;
}
