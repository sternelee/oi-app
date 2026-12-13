//! Settings: providers, MCP servers and plugins, kept in the app's own
//! config directory. Saving validates the JSON shape, writes the file and
//! restarts the in-process kernel so the change takes effect without a
//! daemon.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const oi = @import("oi");
const json = oi.json;
const util = oi.util;
const app_mod = @import("app.zig");
const App = app_mod.App;
const State = @import("settings_state.zig").State;
const Tab = @import("settings_state.zig").Tab;
const ProviderRow = @import("settings_state.zig").ProviderRow;
const ServerRow = @import("settings_state.zig").ServerRow;
const PluginRow = @import("settings_state.zig").PluginRow;
const client_mod = @import("client.zig");
const theme = @import("theme.zig");

/// What this build runs on: a phone leaves out what it cannot use.
const on_phone = app_mod.mobile;

const max_file = 4 << 20;

/// Whether Settings shows `page`. A phone has no plugins page: plugins are
/// files kept in the config directory, which a phone offers no way to add.
pub fn pageShown(phone: bool, page: Tab) bool {
    return !(phone and page == .plugins);
}

/// Whether the MCP form offers stdio. A phone starts no server processes,
/// so a server added there is reached over HTTP; one that is already stdio
/// keeps its own fields when edited.
pub fn stdioOffered(phone: bool) bool {
    return !phone;
}

/// Whether the provider form puts two fields on one line: `API type` beside
/// `Base URL`, and an env var name beside the API key. A phone has the width
/// for one field a line, and no environment variable to name.
pub fn sideBySide(phone: bool) bool {
    return !phone;
}

const api_types = [_][]const u8{
    "openai-completions",
    "openai-responses",
    "anthropic-messages",
    "google-generative-ai",
};

pub fn open(a: *App) void {
    a.settings_open = true;
    a.show_models = false;
    a.show_project_menu = false;
    a.session_menu = false;
    a.message_menu = null;
    a.settings.loaded = false;
    a.settings.api_open = false;
    a.drain();
    ensureLoaded(a);
}

pub fn close(a: *App) void {
    a.settings_open = false;
    a.settings.api_open = false;
    a.settings.setStatus("", false);
    a.composer.focus();
}

pub fn toggle(a: *App) void {
    if (a.settings_open) close(a) else open(a);
}

fn ensureLoaded(a: *App) void {
    if (!a.settings.loaded) load(a);
}

fn load(a: *App) void {
    const s = &a.settings;
    s.reset();
    if (s.dir.len == 0) {
        s.loaded = true;
        return;
    }
    const ar = s.a();
    const config_path = util.join(ar, &.{ s.dir, "config.json" }) catch {
        s.loaded = true;
        return;
    };
    const root = readObject(a, config_path) orelse json.emptyObject();
    const cfg_arena = s.arena.allocator();

    s.default_model = json.str(root, "model");
    s.p_default_model.set(s.default_model);

    {
        const providers = json.get(root, "providers") orelse json.emptyObject();
        var rows: std.ArrayList(ProviderRow) = .empty;
        if (providers == .object) {
            var it = providers.object.iterator();
            while (it.next()) |e| {
                const v = e.value_ptr.*;
                const models_text = modelsText(cfg_arena, v) catch "";
                const key = json.get(v, "api_key");
                const env_ref = if (key) |k| json.str(k, "env") else "";
                const keychain_ref = if (key) |k| json.str(k, "keychain") else "";
                const key_ref = if (env_ref.len > 0)
                    std.fmt.allocPrint(cfg_arena, "env {s}", .{env_ref}) catch ""
                else if (keychain_ref.len > 0)
                    std.fmt.allocPrint(cfg_arena, "keychain {s}", .{keychain_ref}) catch ""
                else "";
                rows.append(cfg_arena, .{
                    .id = e.key_ptr.*,
                    .name = json.str(v, "name"),
                    .api = json.str(v, "api"),
                    .base_url = json.str(v, "base_url"),
                    .models_text = models_text,
                    .key_ref = key_ref,
                    .env_ref = env_ref,
                }) catch break;
            }
        }
        s.providers = rows.items;
        if (s.selected_provider >= s.providers.len) s.selected_provider = 0;
    }

    {
        const mcp_path = util.join(ar, &.{ s.dir, "mcp.json" }) catch "";
        const mcp = if (mcp_path.len > 0) (readObject(a, mcp_path) orelse json.emptyObject()) else json.emptyObject();
        const servers = json.get(mcp, "servers") orelse json.get(mcp, "mcpServers") orelse json.emptyObject();
        var rows: std.ArrayList(ServerRow) = .empty;
        if (servers == .object) {
            var it = servers.object.iterator();
            while (it.next()) |e| {
                const v = e.value_ptr.*;
                if (v != .object) continue;
                const command = json.str(v, "command");
                const url = json.str(v, "url");
                const args_text = listText(cfg_arena, json.arr(v, "args")) catch "";
                const env_text = valueText(cfg_arena, json.get(v, "env")) catch "";
                const headers_text = valueText(cfg_arena, json.get(v, "headers")) catch "";
                const detail = if (url.len > 0) url else command;
                rows.append(cfg_arena, .{
                    .name = e.key_ptr.*,
                    .http = url.len > 0,
                    .detail = detail,
                    .command = command,
                    .args_text = args_text,
                    .env_text = env_text,
                    .url = url,
                    .headers_text = headers_text,
                }) catch break;
            }
        }
        s.servers = rows.items;
        if (s.selected_server >= s.servers.len) s.selected_server = 0;
    }

    {
        var rows: std.ArrayList(PluginRow) = .empty;
        const plugin_dir = util.join(ar, &.{ s.dir, "plugins" }) catch "";
        if (plugin_dir.len > 0) {
            var d = std.Io.Dir.cwd().openDir(a.io, plugin_dir, .{ .iterate = true }) catch null;
            if (d) |*dir| {
                defer dir.close(a.io);
                var it = dir.iterate();
                while (it.next(a.io) catch null) |e| {
                    if (e.kind == .directory or !std.mem.endsWith(u8, e.name, ".js")) continue;
                    const name = e.name[0 .. e.name.len - 3];
                    const owned_name = cfg_arena.dupe(u8, name) catch break;
                    const settings = pluginSettings(root, name);
                    rows.append(cfg_arena, .{
                        .name = owned_name,
                        .path = util.join(cfg_arena, &.{ plugin_dir, e.name }) catch "",
                        .has_file = true,
                        .enabled = if (settings) |ps| json.boolOr(ps, "enabled", true) else true,
                        .options_text = if (settings) |ps| (valueText(cfg_arena, json.get(ps, "options")) catch "") else "",
                        .net_text = if (settings) |ps| (listText(cfg_arena, json.arr(ps, "net")) catch "") else "",
                    }) catch break;
                }
            }
        }
        const plugins = json.get(root, "plugins") orelse json.emptyObject();
        if (plugins == .object) {
            var it = plugins.object.iterator();
            while (it.next()) |e| {
                const name = e.key_ptr.*;
                var found = false;
                for (rows.items) |row| if (std.mem.eql(u8, row.name, name)) {
                    found = true;
                };
                if (found) continue;
                const ps = e.value_ptr.*;
                rows.append(cfg_arena, .{
                    .name = name,
                    .path = "",
                    .has_file = false,
                    .enabled = json.boolOr(ps, "enabled", true),
                    .options_text = valueText(cfg_arena, json.get(ps, "options")) catch "",
                    .net_text = listText(cfg_arena, json.arr(ps, "net")) catch "",
                }) catch break;
            }
        }
        s.plugins = rows.items;
        if (s.selected_plugin >= s.plugins.len) s.selected_plugin = 0;
    }

    s.loaded = true;
}

fn pluginSettings(root: json.Value, name: []const u8) ?json.Value {
    const plugins = json.get(root, "plugins") orelse return null;
    if (plugins != .object) return null;
    return plugins.object.get(name);
}

fn modelsText(a: std.mem.Allocator, provider: json.Value) ![]const u8 {
    const models = json.get(provider, "models") orelse return "";
    if (models != .object) return "";
    var out: std.ArrayList(u8) = .empty;
    var it = models.object.iterator();
    while (it.next()) |e| {
        if (out.items.len > 0) try out.append(a, '\n');
        try out.appendSlice(a, e.key_ptr.*);
    }
    return out.items;
}

fn listText(a: std.mem.Allocator, values: []json.Value) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (values) |v| {
        if (json.asStr(v)) |s| {
            if (out.items.len > 0) try out.append(a, '\n');
            try out.appendSlice(a, s);
        }
    }
    return out.items;
}

fn valueText(a: std.mem.Allocator, v: ?json.Value) ![]const u8 {
    const value = v orelse return "";
    if (value == .null) return "";
    return json.stringifyOpts(a, value, .{ .pretty = true });
}

fn readObject(a: *App, path: []const u8) ?json.Value {
    const data = util.readFile(a.settings.a(), a.io, path, max_file) orelse return null;
    return json.parseOrNull(a.settings.a(), data);
}

/// A missing file is an empty object; an unparsable one is null.
fn readForWrite(a: *App, path: []const u8) ?json.Value {
    const data = util.readFile(a.settings.a(), a.io, path, max_file) orelse return json.emptyObject();
    return json.parseOrNull(a.settings.a(), data);
}

fn joinPath(a: *App, parts: []const []const u8) ?[]const u8 {
    return util.join(a.settings.a(), parts) catch null;
}

fn setStatus(a: *App, text: []const u8, is_error: bool) void {
    a.settings.setStatus(text, is_error);
}

/// Writes `root` to `path`, then restarts the kernel. If the restart fails,
/// the previous file is put back and the kernel is reopened with it.
fn commit(a: *App, path: []const u8, root: json.Value, ok: []const u8) bool {
    const s = &a.settings;
    if (a.client) |c| if (!c.canReload()) {
        setStatus(a, "Finish or cancel the running turn before saving settings.", true);
        return false;
    };
    const ar = s.a();
    const text = json.stringifyOpts(ar, root, .{ .pretty = true }) catch {
        setStatus(a, "Could not encode the configuration.", true);
        return false;
    };
    const file_text = std.mem.concat(ar, u8, &.{ text, "\n" }) catch {
        setStatus(a, "Out of memory.", true);
        return false;
    };
    const old = util.readFile(ar, a.io, path, max_file);
    util.writeFile(a.io, path, file_text) catch {
        setStatus(a, "Could not write the configuration file.", true);
        return false;
    };
    if (a.client) |c| {
        var diag: client_mod.Diagnostic = .{};
        if (c.reload(&diag)) |_| {} else |e| {
            if (old) |o| util.writeFile(a.io, path, o) catch {} else std.Io.Dir.cwd().deleteFile(a.io, path) catch {};
            var retry: client_mod.Diagnostic = .{};
            c.reload(&retry) catch {};
            const why = diag.message();
            setStatus(a, if (why.len > 0) why else @errorName(e), true);
            return false;
        }
    }
    setStatus(a, ok, false);
    // The JSON arena still backs the rows of this frame. Reload at the top
    // of the next frame, before anything is drawn from it.
    s.loaded = false;
    return true;
}

// ── provider settings ──────────────────────────────────────────────────

fn fillProvider(a: *App, index: usize) void {
    const s = &a.settings;
    if (index >= s.providers.len) return;
    const p = s.providers[index];
    s.provider_editing = true;
    s.selected_provider = index;
    s.api_open = false;
    s.p_id.set(p.id);
    s.p_name.set(p.name);
    s.p_api.set(p.api);
    s.p_base.set(p.base_url);
    s.p_models.set(p.models_text);
    s.p_key_env.set(p.env_ref);
    s.p_key.clear();
}

fn newProvider(a: *App) void {
    const s = &a.settings;
    s.provider_editing = false;
    s.api_open = false;
    s.p_id.clear();
    s.p_name.clear();
    s.p_api.set("openai-completions");
    s.p_base.clear();
    s.p_models.clear();
    s.p_key.clear();
    s.p_key_env.clear();
}

fn knownProvider(a: *App, id: []const u8) bool {
    // Any non-path id may be a models.dev provider the catalog already knows.
    if (std.mem.indexOfScalar(u8, id, '/') == null and id.len > 0) return true;
    for (a.providers(a.settings.a())) |p| if (std.mem.eql(u8, p.id, id)) return true;
    return false;
}

/// Starts from the existing object (if any) so fields the form does not
/// edit (`headers`, `cache_control`, …) survive a save.
fn cloneEntry(a: *App, old: ?json.Value) ?json.Value {
    const v = old orelse return json.emptyObject();
    if (v != .object) return null;
    return json.clone(a.settings.a(), v) catch null;
}

/// Clones the previous model entry for `mid` (or starts `{}`), so model
/// capabilities, pricing and effort settings survive a save.
fn cloneModel(a: *App, old_models: ?json.Value, mid: []const u8) ?json.Value {
    if (old_models) |models| if (models == .object) {
        if (models.object.get(mid)) |old| {
            if (old == .object) return json.clone(a.settings.a(), old) catch null;
        }
    };
    return json.emptyObject();
}

fn saveProvider(a: *App) void {
    const s = &a.settings;
    const id = std.mem.trim(u8, s.p_id.text(), " \t\r\n");
    if (id.len == 0) return setStatus(a, "A provider id is required.", true);
    if (std.mem.findAny(u8, id, " /\\\t\r\n") != null) return setStatus(a, "The provider id cannot contain spaces or slashes.", true);
    const base = std.mem.trim(u8, s.p_base.text(), " \t\r\n");
    const models_text = std.mem.trim(u8, s.p_models.text(), " \t\r\n");
    if (base.len == 0 and !knownProvider(a, id)) {
        return setStatus(a, "A custom provider needs a base URL.", true);
    }
    if (models_text.len == 0 and !knownProvider(a, id)) {
        return setStatus(a, "Add at least one model id for a custom provider.", true);
    }
    const path = joinPath(a, &.{ s.dir, "config.json" }) orelse return setStatus(a, "The config path is invalid.", true);
    var root = readForWrite(a, path) orelse return setStatus(a, "config.json is not valid JSON.", true);
    if (root != .object) return setStatus(a, "config.json must hold an object.", true);

    const ar = s.a();
    var providers = json.get(root, "providers") orelse json.emptyObject();
    if (providers != .object) return setStatus(a, "The providers setting must be an object.", true);

    const old_id = if (s.provider_editing and s.selected_provider < s.providers.len) s.providers[s.selected_provider].id else "";
    const existing = providers.object.get(id) orelse if (old_id.len > 0) providers.object.get(old_id) else null;
    var entry = cloneEntry(a, existing) orelse return setStatus(a, "The provider entry must be an object.", true);
    const name = std.mem.trim(u8, s.p_name.text(), " \t\r\n");
    if (name.len > 0) json.put(ar, &entry, "name", .{ .string = ar.dupe(u8, name) catch return setStatus(a, "Out of memory.", true) }) catch return setStatus(a, "Out of memory.", true);
    const api = std.mem.trim(u8, s.p_api.text(), " \t\r\n");
    if (api.len > 0) json.put(ar, &entry, "api", .{ .string = ar.dupe(u8, api) catch return setStatus(a, "Out of memory.", true) }) catch return setStatus(a, "Out of memory.", true);
    if (base.len > 0) json.put(ar, &entry, "base_url", .{ .string = ar.dupe(u8, base) catch return setStatus(a, "Out of memory.", true) }) catch return setStatus(a, "Out of memory.", true);

    // Build the model list from scratch (so deleted ids disappear), while
    // preserving each kept model's object.
    const old_models = json.get(entry, "models");
    var models = json.emptyObject();
    var lines = std.mem.splitScalar(u8, models_text, '\n');
    while (lines.next()) |line| {
        const mid = std.mem.trim(u8, line, " \t\r");
        if (mid.len == 0) continue;
        const mv = cloneModel(a, old_models, mid) orelse return setStatus(a, "A model entry must be an object.", true);
        models.object.put(ar, ar.dupe(u8, mid) catch return setStatus(a, "Out of memory.", true), mv) catch return setStatus(a, "Out of memory.", true);
    }
    if (json.get(entry, "models") != null or models.object.count() > 0) {
        json.put(ar, &entry, "models", models) catch return setStatus(a, "Out of memory.", true);
    }

    const env_name = std.mem.trim(u8, s.p_key_env.text(), " \t\r\n");
    const typed_key = s.p_key.text();
    if (typed_key.len > 0) {
        if (a.client) |c| {
            const keychain_name = std.fmt.allocPrint(ar, "provider:{s}", .{id}) catch return setStatus(a, "Out of memory.", true);
            if (!c.setSecret(keychain_name, typed_key)) return setStatus(a, "The OS keychain would not store the API key.", true);
            var ref = json.emptyObject();
            json.put(ar, &ref, "keychain", .{ .string = keychain_name }) catch return setStatus(a, "Out of memory.", true);
            json.put(ar, &entry, "api_key", ref) catch return setStatus(a, "Out of memory.", true);
        } else {
            return setStatus(a, "Start the kernel before storing an API key.", true);
        }
    } else if (env_name.len > 0) {
        var ref = json.emptyObject();
        json.put(ar, &ref, "env", .{ .string = ar.dupe(u8, env_name) catch return setStatus(a, "Out of memory.", true) }) catch return setStatus(a, "Out of memory.", true);
        json.put(ar, &entry, "api_key", ref) catch return setStatus(a, "Out of memory.", true);
    }

    // Renaming a provider must not delete a keychain item: another provider
    // or a rollback may still reference it.
    if (old_id.len > 0 and !std.mem.eql(u8, old_id, id)) _ = providers.object.orderedRemove(old_id);
    providers.object.put(ar, ar.dupe(u8, id) catch return setStatus(a, "Out of memory.", true), entry) catch return setStatus(a, "Out of memory.", true);
    json.put(ar, &root, "providers", providers) catch return setStatus(a, "Out of memory.", true);

    const default_model = std.mem.trim(u8, s.p_default_model.text(), " \t\r\n");
    if (default_model.len > 0) {
        json.put(ar, &root, "model", .{ .string = ar.dupe(u8, default_model) catch return setStatus(a, "Out of memory.", true) }) catch return setStatus(a, "Out of memory.", true);
    } else {
        _ = root.object.orderedRemove("model");
    }

    if (!commit(a, path, root, "Provider saved. The kernel restarted with the new configuration.")) return;
    s.p_key.clear();
    newProvider(a);
}

fn removeProvider(a: *App, index: usize) void {
    const s = &a.settings;
    if (index >= s.providers.len) return;
    const id = s.providers[index].id;
    const path = joinPath(a, &.{ s.dir, "config.json" }) orelse return setStatus(a, "The config path is invalid.", true);
    var root = readForWrite(a, path) orelse return setStatus(a, "config.json is not valid JSON.", true);
    if (root != .object) return;
    var providers = json.get(root, "providers") orelse return;
    if (providers != .object) return;
    _ = providers.object.orderedRemove(id);
    json.put(s.a(), &root, "providers", providers) catch return;
    if (!commit(a, path, root, "Provider removed.")) return;
    s.provider_editing = false;
    newProvider(a);
}

fn saveDefaultModel(a: *App) void {
    const s = &a.settings;
    const path = joinPath(a, &.{ s.dir, "config.json" }) orelse return setStatus(a, "The config path is invalid.", true);
    var root = readForWrite(a, path) orelse return setStatus(a, "config.json is not valid JSON.", true);
    if (root != .object) return setStatus(a, "config.json must hold an object.", true);
    const value = std.mem.trim(u8, s.p_default_model.text(), " \t\r\n");
    if (value.len > 0) {
        json.put(s.a(), &root, "model", .{ .string = s.a().dupe(u8, value) catch return }) catch return setStatus(a, "Out of memory.", true);
    } else {
        _ = root.object.orderedRemove("model");
    }
    _ = commit(a, path, root, "Default model saved.");
}

// ── MCP settings ───────────────────────────────────────────────────────

fn fillServer(a: *App, index: usize) void {
    const s = &a.settings;
    if (index >= s.servers.len) return;
    const v = s.servers[index];
    s.server_editing = true;
    s.selected_server = index;
    s.mcp_http = v.http;
    s.m_name.set(v.name);
    s.m_command.set(v.command);
    s.m_args.set(v.args_text);
    s.m_env.set(v.env_text);
    s.m_url.set(v.url);
    s.m_headers.set(v.headers_text);
}

fn newServer(a: *App) void {
    const s = &a.settings;
    s.server_editing = false;
    s.mcp_http = !stdioOffered(on_phone);
    s.m_name.clear();
    s.m_command.clear();
    s.m_args.clear();
    s.m_env.clear();
    s.m_url.clear();
    s.m_headers.clear();
}

fn parseObjectField(a: *App, buffer: *ui.TextBuffer, what: []const u8) ?json.Value {
    const text = std.mem.trim(u8, buffer.text(), " \t\r\n");
    if (text.len == 0) return json.emptyObject();
    const v = json.parseOrNull(a.settings.a(), text) orelse {
        setStatus(a, std.fmt.allocPrint(a.settings.a(), "{s} must be a JSON object.", .{what}) catch "Invalid JSON.", true);
        return null;
    };
    if (v != .object) {
        setStatus(a, std.fmt.allocPrint(a.settings.a(), "{s} must be a JSON object.", .{what}) catch "Invalid JSON.", true);
        return null;
    }
    return v;
}

fn saveServer(a: *App) void {
    const s = &a.settings;
    const name = std.mem.trim(u8, s.m_name.text(), " \t\r\n");
    if (name.len == 0) return setStatus(a, "An MCP server needs a name.", true);
    const path = joinPath(a, &.{ s.dir, "mcp.json" }) orelse return setStatus(a, "The MCP path is invalid.", true);
    var root = readForWrite(a, path) orelse return setStatus(a, "mcp.json is not valid JSON.", true);
    if (root != .object) return setStatus(a, "mcp.json must hold an object.", true);
    var servers = json.get(root, "servers") orelse json.get(root, "mcpServers") orelse json.emptyObject();
    if (servers != .object) servers = json.emptyObject();

    const old_name = if (s.server_editing and s.selected_server < s.servers.len) s.servers[s.selected_server].name else "";
    const existing = servers.object.get(name) orelse if (old_name.len > 0) servers.object.get(old_name) else null;
    const ar = s.a();
    var entry = cloneEntry(a, existing) orelse return setStatus(a, "The MCP server entry must be an object.", true);

    if (s.mcp_http) {
        const url = std.mem.trim(u8, s.m_url.text(), " \t\r\n");
        if (url.len == 0) return setStatus(a, "An HTTP MCP server needs a URL.", true);
        json.put(ar, &entry, "url", .{ .string = ar.dupe(u8, url) catch return setStatus(a, "Out of memory.", true) }) catch return setStatus(a, "Out of memory.", true);
        const headers = parseObjectField(a, &s.m_headers, "Headers") orelse return;
        if (headers.object.count() > 0) {
            json.put(ar, &entry, "headers", headers) catch return setStatus(a, "Out of memory.", true);
        } else _ = entry.object.orderedRemove("headers");
        _ = entry.object.orderedRemove("command");
        _ = entry.object.orderedRemove("args");
        _ = entry.object.orderedRemove("env");
        // `oauth` and `description` are preserved from `existing`.
    } else {
        const command = std.mem.trim(u8, s.m_command.text(), " \t\r\n");
        if (command.len == 0) return setStatus(a, "A stdio MCP server needs a command.", true);
        json.put(ar, &entry, "command", .{ .string = ar.dupe(u8, command) catch return setStatus(a, "Out of memory.", true) }) catch return setStatus(a, "Out of memory.", true);
        var args = json.emptyArray(ar);
        var lines = std.mem.splitScalar(u8, s.m_args.text(), '\n');
        while (lines.next()) |line| {
            const arg = std.mem.trim(u8, line, " \t\r");
            if (arg.len == 0) continue;
            json.push(&args, .{ .string = ar.dupe(u8, arg) catch return setStatus(a, "Out of memory.", true) }) catch return setStatus(a, "Out of memory.", true);
        }
        if (json.items(args).len > 0) {
            json.put(ar, &entry, "args", args) catch return setStatus(a, "Out of memory.", true);
        } else _ = entry.object.orderedRemove("args");
        const env = parseObjectField(a, &s.m_env, "Environment") orelse return;
        if (env.object.count() > 0) {
            json.put(ar, &entry, "env", env) catch return setStatus(a, "Out of memory.", true);
        } else _ = entry.object.orderedRemove("env");
        _ = entry.object.orderedRemove("url");
        _ = entry.object.orderedRemove("headers");
        _ = entry.object.orderedRemove("oauth");
    }

    if (old_name.len > 0 and !std.mem.eql(u8, old_name, name)) _ = servers.object.orderedRemove(old_name);
    servers.object.put(ar, ar.dupe(u8, name) catch return setStatus(a, "Out of memory.", true), entry) catch return setStatus(a, "Out of memory.", true);
    json.put(ar, &root, "servers", servers) catch return setStatus(a, "Out of memory.", true);
    _ = root.object.orderedRemove("mcpServers");
    if (!commit(a, path, root, "MCP server saved. The kernel restarted with the new configuration.")) return;
    newServer(a);
}

fn removeServer(a: *App, index: usize) void {
    const s = &a.settings;
    if (index >= s.servers.len) return;
    const name = s.servers[index].name;
    const path = joinPath(a, &.{ s.dir, "mcp.json" }) orelse return setStatus(a, "The MCP path is invalid.", true);
    var root = readForWrite(a, path) orelse return setStatus(a, "mcp.json is not valid JSON.", true);
    if (root != .object) return;
    var servers = json.get(root, "servers") orelse json.get(root, "mcpServers") orelse return;
    if (servers != .object) return;
    _ = servers.object.orderedRemove(name);
    json.put(s.a(), &root, "servers", servers) catch return;
    _ = root.object.orderedRemove("mcpServers");
    _ = commit(a, path, root, "MCP server removed.");
    s.server_editing = false;
    newServer(a);
}

// ── plugin settings ────────────────────────────────────────────────────

fn fillPlugin(a: *App, index: usize) void {
    const s = &a.settings;
    if (index >= s.plugins.len) return;
    const p = s.plugins[index];
    s.plugin_editing = true;
    s.selected_plugin = index;
    s.pl_options.set(p.options_text);
    s.pl_net.set(p.net_text);
}

fn newPlugin(a: *App) void {
    const s = &a.settings;
    s.plugin_editing = false;
    s.pl_options.clear();
    s.pl_net.clear();
}

fn savePlugin(a: *App) void {
    const s = &a.settings;
    if (!s.plugin_editing or s.selected_plugin >= s.plugins.len) return setStatus(a, "Select a plugin to edit.", true);
    const name = s.plugins[s.selected_plugin].name;
    const options_text = std.mem.trim(u8, s.pl_options.text(), " \t\r\n");
    var options: json.Value = .null;
    if (options_text.len > 0) {
        options = json.parseOrNull(s.a(), options_text) orelse return setStatus(a, "Plugin options must be valid JSON.", true);
    }
    const path = joinPath(a, &.{ s.dir, "config.json" }) orelse return setStatus(a, "The config path is invalid.", true);
    var root = readForWrite(a, path) orelse return setStatus(a, "config.json is not valid JSON.", true);
    if (root != .object) return setStatus(a, "config.json must hold an object.", true);
    var plugins = json.get(root, "plugins") orelse json.emptyObject();
    if (plugins != .object) return setStatus(a, "The plugins setting must be an object.", true);
    var entry = json.emptyObject();
    if (plugins.object.get(name)) |old| {
        if (json.get(old, "secrets")) |secrets| json.put(s.a(), &entry, "secrets", secrets) catch {};
    }
    json.put(s.a(), &entry, "enabled", .{ .bool = s.plugins[s.selected_plugin].enabled }) catch return;
    if (options != .null) json.put(s.a(), &entry, "options", options) catch return;
    const net = parseNet(a, &s.pl_net) orelse return;
    if (json.items(net).len > 0) json.put(s.a(), &entry, "net", net) catch return;
    plugins.object.put(s.a(), s.a().dupe(u8, name) catch return setStatus(a, "Out of memory.", true), entry) catch return setStatus(a, "Out of memory.", true);
    json.put(s.a(), &root, "plugins", plugins) catch return;
    _ = commit(a, path, root, "Plugin settings saved.");
}

fn setPluginEnabled(a: *App, index: usize, enabled: bool) void {
    const s = &a.settings;
    if (index >= s.plugins.len) return;
    const name = s.plugins[index].name;
    const path = joinPath(a, &.{ s.dir, "config.json" }) orelse return setStatus(a, "The config path is invalid.", true);
    var root = readForWrite(a, path) orelse return setStatus(a, "config.json is not valid JSON.", true);
    if (root != .object) return;
    var plugins = json.get(root, "plugins") orelse json.emptyObject();
    if (plugins != .object) return;
    var entry = plugins.object.get(name) orelse json.emptyObject();
    if (entry != .object) entry = json.emptyObject();
    json.put(s.a(), &entry, "enabled", .{ .bool = enabled }) catch return;
    plugins.object.put(s.a(), s.a().dupe(u8, name) catch return, entry) catch return;
    json.put(s.a(), &root, "plugins", plugins) catch return;
    _ = commit(a, path, root, if (enabled) "Plugin enabled." else "Plugin disabled.");
}

fn parseNet(a: *App, buffer: *ui.TextBuffer) ?json.Value {
    var out = json.emptyArray(a.settings.a());
    var lines = std.mem.splitScalar(u8, buffer.text(), '\n');
    while (lines.next()) |line| {
        var parts = std.mem.splitScalar(u8, line, ',');
        while (parts.next()) |part| {
            const host = std.mem.trim(u8, part, " \t\r");
            if (host.len == 0) continue;
            json.push(&out, .{ .string = a.settings.a().dupe(u8, host) catch return null }) catch return null;
        }
    }
    return out;
}

fn removePlugin(a: *App, index: usize) void {
    const s = &a.settings;
    if (index >= s.plugins.len) return;
    const p = s.plugins[index];
    const path = joinPath(a, &.{ s.dir, "config.json" }) orelse return setStatus(a, "The config path is invalid.", true);
    var root = readForWrite(a, path) orelse return setStatus(a, "config.json is not valid JSON.", true);
    if (root == .object) {
        var plugins = json.get(root, "plugins") orelse json.emptyObject();
        if (plugins == .object) {
            _ = plugins.object.orderedRemove(p.name);
            json.put(s.a(), &root, "plugins", plugins) catch {};
            if (!commit(a, path, root, "Plugin removed.")) return;
        }
    }
    if (p.path.len > 0) std.Io.Dir.cwd().deleteFile(a.io, p.path) catch {};
    s.plugin_editing = false;
    newPlugin(a);
}

fn addPluginFile(a: *App) void {
    const picked = nanoui.dialog.open(a.gpa, .{
        .title = "Add plugin",
        .button = "Add",
        .files = true,
        .directories = false,
        .multiple = false,
    }) catch return;
    const paths = picked orelse return;
    defer nanoui.dialog.freePaths(a.gpa, paths);
    if (paths.len == 0) return;
    const src = paths[0];
    if (!std.mem.endsWith(u8, src, ".js")) return setStatus(a, "A plugin must be a .js file.", true);
    const base = std.fs.path.basename(src);
    const dir = joinPath(a, &.{ a.settings.dir, "plugins" }) orelse return setStatus(a, "The plugin directory is invalid.", true);
    const dest = joinPath(a, &.{ dir, base }) orelse return;
    std.Io.Dir.cwd().createDirPath(a.io, dir) catch return setStatus(a, "Could not create the plugin directory.", true);
    std.Io.Dir.copyFile(std.Io.Dir.cwd(), src, std.Io.Dir.cwd(), dest, a.io, .{ .make_path = true, .replace = false }) catch |e| {
        setStatus(a, if (e == error.PathAlreadyExists) "A plugin with that file name already exists." else "Could not copy the plugin.", true);
        return;
    };
    if (a.client) |c| {
        var diag: client_mod.Diagnostic = .{};
        c.reload(&diag) catch {
            std.Io.Dir.cwd().deleteFile(a.io, dest) catch {};
            var retry: client_mod.Diagnostic = .{};
            c.reload(&retry) catch {};
            setStatus(a, "The plugin was copied but the kernel could not load it.", true);
            return;
        };
    }
    setStatus(a, "Plugin added.", false);
    a.settings.loaded = false;
}

// ── drawing ────────────────────────────────────────────────────────────

pub fn view(a: *App, c: *ui.Context) void {
    ensureLoaded(a);
    const look = a.look;
    const root = ui.div(c).column().sizeFull().bg(look.paper).clip();
    defer root.end();
    header(a, c);
    tabBar(a, c);
    _ = ui.div(c).h(1).wFull().bg(look.line).end();
    body(a, c);
    if (a.settings.api_open and a.settings.tab == .providers) apiMenu(a, c);
}

/// What this screen is, and the way out of it.
fn header(a: *App, c: *ui.Context) void {
    const look = a.look;
    // The same 26 pt inset as the body below, so the mark, the first tab's rule
    // and the cards share a left edge.
    const head = ui.div(c).row().wFull().h(56).pl(26).pr(26).itemsCenter().gap(10);
    defer head.end();
    themeMark(a, c, 28, 8);
    ui.text(c, "Settings", .{ .size = 15, .weight = .semibold, .color = look.heading });
    ui.text(c, "oi-app", .{ .size = 10.5, .color = look.faint });
    ui.spacer(c);
    if (ui.button(c, "Done", .{ .variant = .primary, .size = 12 }).clicked) close(a);
}

/// The pages as tabs across the top, and, at the right, where the files are.
fn tabBar(a: *App, c: *ui.Context) void {
    const look = a.look;
    const s = &a.settings;
    const bar = ui.div(c).row().wFull().h(40).pl(26).pr(26).itemsEnd().gap(2);
    defer bar.end();
    tab(a, c, .providers, "Providers", "key");
    tab(a, c, .mcp, "MCP", "server.rack");
    if (pageShown(on_phone, .plugins)) tab(a, c, .plugins, "Plugins", "puzzlepiece.extension");
    ui.spacer(c);
    const saved = ui.div(c).column().maxW(@max(160, c.size.w * 0.4)).minW(0).gap(2).pb(6);
    defer saved.end();
    ui.text(c, "Saved in", .{ .size = 9.5, .color = look.faint });
    ui.text(c, if (s.dir.len > 0) s.dir else "(no config directory)", .{
        .size = 10,
        .mono = true,
        .color = look.theme.muted,
        .truncate = .middle,
        .max_lines = 1,
    });
}

fn themeMark(a: *App, c: *ui.Context, size: f32, radius: f32) void {
    const look = a.look;
    const tile = ui.div(c).size(size, size).rounded(radius).bg(look.hover).center();
    defer tile.end();
    theme.mark(c, look, size * 0.58);
}

/// One tab: its icon and name over a rule that takes the accent's color
/// while the tab is the one selected.
fn tab(a: *App, c: *ui.Context, page: Tab, label: []const u8, icon: []const u8) void {
    const look = a.look;
    const active = a.settings.tab == page;
    // The hover belongs to the control: a child that takes hover would take
    // the click too.
    const col = ui.div(c).column().h(40).px(10).hover(look.hover).control();
    defer col.end();
    c.addA11y(col.index, .tab, label, "settings", active, true);
    {
        const row = ui.div(c).row().grow().wFull().itemsCenter().justifyCenter().gap(6);
        defer row.end();
        ui.icon(c, icon, .{ .size = 12, .color = if (active) look.primary else look.theme.muted });
        ui.text(c, label, .{ .size = 12.5, .weight = if (active) .medium else .regular, .color = if (active) look.primary_text else look.theme.text });
    }
    _ = ui.div(c).h(2).wFull().rounded(1).bg(if (active) look.primary else look.paper.alpha(0)).end();
    if (col.clicked()) {
        if (a.settings.tab != page) a.settings.setStatus("", false);
        a.settings.api_open = false;
        a.settings.tab = page;
    }
}

/// The selected page, below the tabs: what it is for, the last save's
/// status, then its forms.
fn body(a: *App, c: *ui.Context) void {
    const look = a.look;
    const s = &a.settings;
    const scroll = ui.div(c).column().wFull().grow().p(26).pt(18).gap(14).scrollY();
    c.node(scroll.index).style.scrollbar = .{ .overlay = look.line_strong };
    defer scroll.end();
    const inner = ui.div(c).column().wFull().maxW(780).gap(14);
    defer inner.end();
    // A page this platform does not show (plugins on a phone) is the first one.
    const page: Tab = if (pageShown(on_phone, s.tab)) s.tab else .providers;
    const subtitle = switch (page) {
        .providers => "API keys, endpoints and models. Credentials are kept in the OS keychain.",
        .mcp => if (stdioOffered(on_phone)) "stdio and streamable HTTP servers loaded from this app's mcp.json." else "Streamable HTTP servers loaded from this app's mcp.json.",
        .plugins => "JavaScript tools and commands from this app's plugins directory.",
    };
    ui.text(c, subtitle, .{ .size = 11.5, .color = look.theme.muted, .wrap = true });
    if (s.status.len > 0) statusPill(a, c);
    switch (page) {
        .providers => providersPage(a, c),
        .mcp => mcpPage(a, c),
        .plugins => pluginsPage(a, c),
    }
}

fn statusPill(a: *App, c: *ui.Context) void {
    const look = a.look;
    const s = &a.settings;
    const pill = ui.div(c).row().wFull().px(10).py(8).itemsCenter().gap(7).rounded(7).bg(if (s.status_is_error) look.danger_bg else look.soft).border(if (s.status_is_error) look.danger_line else look.line);
    defer pill.end();
    if (s.status_is_error) ui.icon(c, "exclamationmark.circle", .{ .size = 12, .color = look.danger }) else ui.icon(c, "checkmark.circle", .{ .size = 12, .color = look.success });
    ui.text(c, s.status, .{ .size = 11.5, .color = if (s.status_is_error) look.danger else look.theme.muted, .wrap = true });
}

fn providersPage(a: *App, c: *ui.Context) void {
    const look = a.look;
    const s = &a.settings;
    {
        const card = ui.div(c).row().wFull().p(12).gap(10).itemsEnd().rounded(9).bg(look.raised).border(look.line);
        defer card.end();
        field(a, c, &s.p_default_model, "Default model", "provider/model");
        if (ui.button(c, "Save default", .{ .variant = .secondary, .size = 12 }).clicked) saveDefaultModel(a);
    }
    sectionHeading(a, c, "Configured providers", "Custom entries in config.json. Built-in providers inherit their catalog endpoint.");
    if (s.providers.len == 0) {
        ui.text(c, "No provider overrides yet. Add one below or use a built-in provider id.", .{ .size = 12, .color = look.theme.muted, .wrap = true });
    }
    for (s.providers, 0..) |p, i| {
        const row = ui.div(c).row().wFull().h(56).p(10).gap(10).itemsCenter().rounded(8).bg(look.raised).border(look.line).hover(look.soft);
        defer row.end();
        if (row.control().clicked()) fillProvider(a, i);
        {
            const icon = ui.div(c).size(28, 28).rounded(7).bg(look.hover).center();
            defer icon.end();
            ui.icon(c, "key", .{ .size = 12, .color = look.theme.muted });
        }
        {
            const words = ui.div(c).column().grow().gap(1);
            defer words.end();
            ui.text(c, p.id, .{ .size = 12.5, .weight = .medium, .color = look.heading });
            const bits = ui.div(c).row().gap(5).itemsCenter();
            defer bits.end();
            ui.text(c, if (p.api.len > 0) p.api else "catalog", .{ .size = 10.5, .mono = true, .color = look.faint });
            if (p.base_url.len > 0) ui.text(c, p.base_url, .{ .size = 10.5, .mono = true, .color = look.faint, .truncate = .middle, .max_lines = 1 });
            if (p.key_ref.len > 0) ui.text(c, p.key_ref, .{ .size = 10.5, .color = look.theme.muted });
        }
        if (ui.button(c, "", .{ .icon = "trash", .size = 10, .variant = .ghost }).clicked) removeProvider(a, i);
    }

    const card = ui.div(c).column().wFull().p(14).gap(10).rounded(9).bg(look.raised).border(look.line);
    defer card.end();
    ui.text(c, if (s.provider_editing) "Edit provider" else "New provider", .{ .size = 13, .weight = .semibold, .color = look.heading });
    ui.text(c, "Built-in ids (anthropic, openai, google, …) need only a key. A custom id needs an API type, base URL and at least one model.", .{
        .size = 11,
        .color = look.theme.muted,
        .wrap = true,
    });
    row2(a, c, &s.p_id, "Provider id", "openai", &s.p_name, "Display name", "OpenAI");
    apiAndBase(a, c);
    area(a, c, &s.p_models, "Models", "One model id per line", 3);
    keyFields(a, c);
    {
        const buttons = ui.div(c).row().wFull().gap(8).itemsCenter();
        defer buttons.end();
        if (ui.button(c, if (s.provider_editing) "Save provider" else "Add provider", .{ .variant = .primary, .size = 12 }).clicked) saveProvider(a);
        if (ui.button(c, "New", .{ .variant = .secondary, .size = 12 }).clicked) newProvider(a);
        ui.spacer(c);
        ui.text(c, "API keys are never written to config.json.", .{ .size = 10.5, .color = look.faint });
    }
}

fn mcpPage(a: *App, c: *ui.Context) void {
    const look = a.look;
    const s = &a.settings;
    sectionHeading(a, c, "Configured servers", "Only servers in this app's mcp.json; project .oi/mcp.json files still load per session.");
    if (s.servers.len == 0) {
        ui.text(c, "No MCP servers configured.", .{ .size = 12, .color = look.theme.muted, .wrap = true });
    }
    for (s.servers, 0..) |srv, i| {
        const row = ui.div(c).row().wFull().h(54).p(10).gap(10).itemsCenter().rounded(8).bg(look.raised).border(look.line).hover(look.soft);
        defer row.end();
        if (row.control().clicked()) fillServer(a, i);
        {
            const icon = ui.div(c).size(28, 28).rounded(7).bg(look.hover).center();
            defer icon.end();
            ui.icon(c, if (srv.http) "globe" else "server.rack", .{ .size = 12, .color = look.theme.muted });
        }
        {
            const words = ui.div(c).column().grow().gap(1);
            defer words.end();
            ui.text(c, srv.name, .{ .size = 12.5, .weight = .medium, .color = look.heading });
            ui.text(c, srv.detail, .{ .size = 10.5, .mono = true, .color = look.faint, .truncate = .middle, .max_lines = 1 });
        }
        if (ui.button(c, "", .{ .icon = "trash", .size = 10, .variant = .ghost }).clicked) removeServer(a, i);
    }

    const card = ui.div(c).column().wFull().p(14).gap(10).rounded(9).bg(look.raised).border(look.line);
    defer card.end();
    ui.text(c, if (s.server_editing) "Edit MCP server" else "Add MCP server", .{ .size = 13, .weight = .semibold, .color = look.heading });
    fieldFull(a, c, &s.m_name, "Name", "github");
    {
        const buttons = ui.div(c).row().gap(6).itemsCenter();
        defer buttons.end();
        ui.text(c, "Transport", .{ .size = 10.5, .color = look.theme.muted });
        if (stdioOffered(on_phone)) {
            if (ui.button(c, "stdio", .{ .variant = if (!s.mcp_http) .primary else .secondary, .size = 11 }).clicked) s.mcp_http = false;
            if (ui.button(c, "HTTP", .{ .variant = if (s.mcp_http) .primary else .secondary, .size = 11 }).clicked) s.mcp_http = true;
        } else {
            // An entry that is stdio keeps showing what it is; nothing new can be.
            ui.text(c, if (s.mcp_http) "HTTP" else "stdio", .{ .size = 12, .weight = .medium, .color = look.theme.text });
        }
    }
    if (s.mcp_http) {
        fieldFull(a, c, &s.m_url, "URL", "https://example.com/mcp");
        area(a, c, &s.m_headers, "Headers (JSON)", "{\"Authorization\": {\"keychain\": \"mcp:github\"}}", 3);
    } else {
        fieldFull(a, c, &s.m_command, "Command", "/usr/local/bin/server");
        area(a, c, &s.m_args, "Arguments", "One argument per line", 2);
        area(a, c, &s.m_env, "Environment (JSON)", "{\"TOKEN\": {\"env\": \"GITHUB_TOKEN\"}}", 2);
    }
    {
        const buttons = ui.div(c).row().wFull().gap(8).itemsCenter();
        defer buttons.end();
        if (ui.button(c, if (s.server_editing) "Save server" else "Add server", .{ .variant = .primary, .size = 12 }).clicked) saveServer(a);
        if (ui.button(c, "New", .{ .variant = .secondary, .size = 12 }).clicked) newServer(a);
        ui.spacer(c);
        ui.text(c, "Use {\"env\": \"VAR\"} or {\"keychain\": \"name\"} for credentials.", .{ .size = 10.5, .color = look.faint, .wrap = true });
    }
}

fn pluginsPage(a: *App, c: *ui.Context) void {
    const look = a.look;
    const s = &a.settings;
    {
        const head = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer head.end();
        {
            const words = ui.div(c).column().grow().gap(1);
            defer words.end();
            ui.text(c, "Installed plugins", .{ .size = 13, .weight = .semibold, .color = look.heading });
            ui.text(c, "Plugins are loaded from this app's plugins directory; project .oi/plugins still load too.", .{ .size = 11, .color = look.theme.muted });
        }
        if (ui.button(c, "Add plugin…", .{ .variant = .secondary, .size = 12, .icon = "plus" }).clicked) addPluginFile(a);
    }
    if (s.plugins.len == 0) {
        ui.text(c, "No plugins installed.", .{ .size = 12, .color = look.theme.muted, .wrap = true });
    }
    for (s.plugins, 0..) |p, i| {
        const row = ui.div(c).row().wFull().h(54).p(10).gap(10).itemsCenter().rounded(8).bg(look.raised).border(look.line);
        defer row.end();
        {
            const icon = ui.div(c).size(28, 28).rounded(7).bg(look.hover).center();
            defer icon.end();
            ui.icon(c, "puzzlepiece.extension", .{ .size = 12, .color = look.theme.muted });
        }
        {
            const words = ui.div(c).column().grow().gap(1).control();
            defer words.end();
            c.addA11y(words.index, .button, p.name, "plugin", s.plugin_editing and s.selected_plugin == i, true);
            ui.text(c, p.name, .{ .size = 12.5, .weight = .medium, .color = look.heading });
            ui.text(c, if (p.has_file) p.path else "configured (no file)", .{ .size = 10.5, .mono = true, .color = look.faint, .truncate = .middle, .max_lines = 1 });
            if (words.clicked()) fillPlugin(a, i);
        }
        var enabled = p.enabled;
        if (ui.toggle(c, "", &enabled)) setPluginEnabled(a, i, enabled);
        if (ui.button(c, "", .{ .icon = "trash", .size = 10, .variant = .ghost }).clicked) removePlugin(a, i);
    }
    if (s.plugin_editing and s.selected_plugin < s.plugins.len) {
        const p = s.plugins[s.selected_plugin];
        const card = ui.div(c).column().wFull().p(14).gap(10).rounded(9).bg(look.raised).border(look.line);
        defer card.end();
        ui.text(c, "Plugin settings", .{ .size = 13, .weight = .semibold, .color = look.heading });
        ui.text(c, p.name, .{ .size = 11.5, .mono = true, .color = look.theme.muted });
        area(a, c, &s.pl_options, "Options (JSON)", "{}", 3);
        area(a, c, &s.pl_net, "Allowed hosts", "api.github.com\n*.example.com", 2);
        {
            const buttons = ui.div(c).row().wFull().gap(8).itemsCenter();
            defer buttons.end();
            if (ui.button(c, "Save plugin settings", .{ .variant = .primary, .size = 12 }).clicked) savePlugin(a);
            ui.spacer(c);
            ui.text(c, if (p.enabled) "Enabled: yes" else "Enabled: no", .{ .size = 10.5, .color = look.faint });
        }
    } else {
        ui.text(c, "Select a plugin to edit its options, hosts and enabled state.", .{ .size = 11.5, .color = look.theme.muted });
    }
}

fn sectionHeading(a: *App, c: *ui.Context, title: []const u8, subtitle: []const u8) void {
    const look = a.look;
    const head = ui.div(c).column().wFull().gap(2);
    defer head.end();
    ui.text(c, title, .{ .size = 12, .weight = .semibold, .color = look.heading });
    ui.text(c, subtitle, .{ .size = 10.5, .color = look.faint, .wrap = true });
}

fn field(a: *App, c: *ui.Context, buffer: *ui.TextBuffer, label: []const u8, placeholder: []const u8) void {
    fieldWith(a, c, buffer, label, placeholder, false);
}

fn fieldSecret(a: *App, c: *ui.Context, buffer: *ui.TextBuffer, label: []const u8, placeholder: []const u8) void {
    fieldWith(a, c, buffer, label, placeholder, true);
}

fn fieldWith(a: *App, c: *ui.Context, buffer: *ui.TextBuffer, label: []const u8, placeholder: []const u8, secret: bool) void {
    const look = a.look;
    const col = ui.div(c).column().grow().minW(0).gap(4);
    defer col.end();
    ui.text(c, label, .{ .size = 10.5, .weight = .medium, .color = look.theme.muted });
    const box = ui.div(c).row().wFull().h(32).px(9).itemsCenter().rounded(7).bg(look.raised).border(look.line);
    defer box.end();
    _ = ui.textField(c, buffer, .{
        .placeholder = placeholder,
        .width = .fill,
        .size = 12,
        .bare = true,
        .password = secret,
        .color = look.theme.text,
        .placeholder_color = look.faint,
    });
}

/// The width the form has inside its card: the settings body is capped at
/// `maxW(780)`, less the body's padding (26 a side) and the card's (15).
fn formWidth(c: *const ui.Context) f32 {
    return @min(c.size.w - 52 - 30, 780 - 30);
}

const form_col_gap: f32 = 12;

/// Two fields on one line share one width, so they line up.
fn formColumnWidth(c: *const ui.Context) f32 {
    return @max(120, (formWidth(c) - form_col_gap) / 2);
}

fn fieldSized(a: *App, c: *ui.Context, buffer: *ui.TextBuffer, label: []const u8, placeholder: []const u8, secret: bool, width: ?f32) void {
    const look = a.look;
    const w = width orelse formColumnWidth(c);
    const col = ui.div(c).column().w(w).minW(0).gap(4);
    defer col.end();
    ui.text(c, label, .{ .size = 10.5, .weight = .medium, .color = look.theme.muted });
    const box = ui.div(c).row().w(w).h(32).px(9).itemsCenter().rounded(7).bg(look.raised).border(look.line);
    defer box.end();
    _ = ui.textField(c, buffer, .{
        .placeholder = placeholder,
        .width = .{ .px = w - 20 },
        .size = 12,
        .bare = true,
        .password = secret,
        .color = look.theme.text,
        .placeholder_color = look.faint,
    });
}

fn fieldFull(a: *App, c: *ui.Context, buffer: *ui.TextBuffer, label: []const u8, placeholder: []const u8) void {
    const row = ui.div(c).row().wFull();
    defer row.end();
    field(a, c, buffer, label, placeholder);
}

fn area(a: *App, c: *ui.Context, buffer: *ui.TextBuffer, label: []const u8, placeholder: []const u8, lines: u8) void {
    const look = a.look;
    const col = ui.div(c).column().wFull().gap(4);
    defer col.end();
    ui.text(c, label, .{ .size = 10.5, .weight = .medium, .color = look.theme.muted });
    _ = ui.textArea(c, buffer, .{
        .placeholder = placeholder,
        .width = .fill,
        .size = 11.5,
        .min_lines = lines,
        .max_lines = lines + 2,
        .submit_on_return = false,
        .bare = false,
        .color = look.theme.text,
    });
}

fn row2(a: *App, c: *ui.Context, b1: *ui.TextBuffer, l1: []const u8, p1: []const u8, b2: *ui.TextBuffer, l2: []const u8, p2: []const u8) void {
    const w = formColumnWidth(c);
    const row = ui.div(c).row().wFull().gap(form_col_gap).itemsStart();
    defer row.end();
    fieldSized(a, c, b1, l1, p1, false, w);
    fieldSized(a, c, b2, l2, p2, false, w);
}

/// The API key, and on a desktop the environment variable that may name it
/// instead. One is stored in the keychain, the other read from the
/// environment at startup; a phone sets no environment, so it gets the key
/// alone, across the whole form.
fn keyFields(a: *App, c: *ui.Context) void {
    const s = &a.settings;
    if (sideBySide(on_phone)) {
        const w = formColumnWidth(c);
        const row = ui.div(c).row().wFull().gap(form_col_gap).itemsStart();
        defer row.end();
        fieldSized(a, c, &s.p_key_env, "API key env var", "OPENAI_API_KEY", false, w);
        fieldSized(a, c, &s.p_key, "API key (stored in Keychain)", "sk-…", true, w);
        return;
    }
    fieldSized(a, c, &s.p_key, "API key (stored in Keychain)", "sk-…", true, formWidth(c));
}

/// API type and base URL: side by side on a desktop, one a line on a phone.
/// The type is a real select: a button showing the choice and a popup list,
/// not free text.
fn apiAndBase(a: *App, c: *ui.Context) void {
    if (sideBySide(on_phone)) {
        const w = formColumnWidth(c);
        const row = ui.div(c).row().wFull().gap(form_col_gap).itemsStart();
        defer row.end();
        apiSelect(a, c, w);
        fieldSized(a, c, &a.settings.p_base, "Base URL", "https://api.example.com/v1", false, w);
        return;
    }
    const w = formWidth(c);
    apiSelect(a, c, w);
    fieldSized(a, c, &a.settings.p_base, "Base URL", "https://api.example.com/v1", false, w);
}

fn apiSelect(a: *App, c: *ui.Context, width: f32) void {
    const look = a.look;
    const s = &a.settings;
    const col = ui.div(c).column().w(width).minW(0).gap(4);
    defer col.end();
    ui.text(c, "API type", .{ .size = 10.5, .weight = .medium, .color = look.theme.muted });
    const box = ui.div(c).row().w(width).h(32).px(9).itemsCenter().gap(6).rounded(7).bg(look.raised).border(if (s.api_open) look.line_strong else look.line).hover(look.soft).control();
    defer box.end();
    const chosen = std.mem.trim(u8, s.p_api.text(), " \t\r\n");
    c.addA11y(box.index, .button, "API type", chosen, s.api_open, true);
    ui.text(c, if (chosen.len > 0) chosen else "Select API type", .{
        .size = 12,
        .mono = chosen.len > 0,
        .color = if (chosen.len > 0) look.theme.text else look.faint,
        .truncate = .ellipsis,
        .max_lines = 1,
    });
    ui.spacer(c);
    ui.icon(c, if (s.api_open) "chevron.up" else "chevron.down", .{ .size = 9, .color = look.faint });
    if (c.rects.get(c.node(box.index).id)) |r| s.api_rect = r;
    if (box.clicked()) s.api_open = !s.api_open;
}

fn apiMenu(a: *App, c: *ui.Context) void {
    const look = a.look;
    const s = &a.settings;
    const overlay = ui.div(c).fixed().sizeFull().occlude().layer(30);
    defer overlay.end();
    if (overlay.clicked()) {
        s.api_open = false;
        return;
    }
    const x = if (s.api_rect.w > 0) s.api_rect.x else 30;
    const y = if (s.api_rect.w > 0) s.api_rect.y + s.api_rect.h + 4 else 200;
    const w = if (s.api_rect.w > 0) s.api_rect.w else 280;
    const menu = ui.div(c).fixed().offset(x, y).w(w).column().p(4).gap(1).rounded(8).bg(look.raised).border(look.line).shadowLg().layer(31);
    defer menu.end();
    const chosen = std.mem.trim(u8, s.p_api.text(), " \t\r\n");
    for (api_types) |api| {
        const active = std.mem.eql(u8, api, chosen);
        const row = ui.div(c).row().wFull().h(30).px(8).itemsCenter().gap(6).rounded(5).bg(if (active) look.accent_soft else look.raised).hover(look.hover).control();
        defer row.end();
        c.addA11y(row.index, .option, api, "api type", active, true);
        ui.text(c, api, .{
            .size = 12,
            .mono = true,
            .color = if (active) look.primary_text else look.theme.text,
        });
        ui.spacer(c);
        if (active) ui.icon(c, "checkmark", .{ .size = 10, .color = look.primary });
        if (row.clicked()) {
            s.p_api.set(api);
            s.api_open = false;
        }
    }
}

// ── tests ──────────────────────────────────────────────────────────────

test "settings save providers, MCP servers and plugins in the app directory" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "plugins");
    try tmp.dir.writeFile(io, .{ .sub_path = "plugins/hello.js", .data = "// plugin" });

    const app = try App.init(std.testing.allocator, io, dir, "dev", true);
    defer app.deinit();
    app.setConfigDir(dir);
    app.settings_open = true;
    load(app);

    {
        const s = &app.settings;
        s.p_id.set("local");
        s.p_name.set("Local");
        s.p_api.set("openai-completions");
        s.p_base.set("http://127.0.0.1:8080/v1");
        s.p_models.set("qwen\nllama");
        s.p_key_env.set("LOCAL_KEY");
        s.p_default_model.set("local/qwen");
        saveProvider(app);
        try std.testing.expect(std.mem.startsWith(u8, s.status, "Provider saved"));
        try std.testing.expect(!s.loaded);
    }
    load(app);
    {
        const s = &app.settings;
        try std.testing.expectEqual(@as(usize, 1), s.providers.len);
        try std.testing.expectEqualStrings("local", s.providers[0].id);
        try std.testing.expectEqualStrings("env LOCAL_KEY", s.providers[0].key_ref);
        try std.testing.expectEqualStrings("local/qwen", s.default_model);
    }

    {
        const s = &app.settings;
        s.m_name.set("local-server");
        s.mcp_http = false;
        s.m_command.set("/bin/echo");
        s.m_args.set("--stdio\nhello");
        s.m_env.set("{\"TOKEN\":{\"env\":\"TOKEN\"}}");
        saveServer(app);
        try std.testing.expect(!s.loaded);
    }
    load(app);
    {
        const s = &app.settings;
        try std.testing.expectEqual(@as(usize, 1), s.servers.len);
        try std.testing.expectEqualStrings("local-server", s.servers[0].name);
        try std.testing.expectEqualStrings("/bin/echo", s.servers[0].command);
    }

    load(app);
    {
        const s = &app.settings;
        var index: usize = 0;
        for (s.plugins, 0..) |p, i| if (std.mem.eql(u8, p.name, "hello")) {
            index = i;
        };
        fillPlugin(app, index);
        s.pl_options.set("{\"api\":\"https://example.com\"}");
        s.pl_net.set("example.com\nexample.org");
        savePlugin(app);
        try std.testing.expect(!s.loaded);
    }
    load(app);
    {
        const s = &app.settings;
        var index: usize = 0;
        for (s.plugins, 0..) |p, i| if (std.mem.eql(u8, p.name, "hello")) {
            index = i;
        };
        try std.testing.expect(s.plugins[index].enabled);
        setPluginEnabled(app, index, false);
    }
    {
        const config_text = util.readFile(a, io, try util.join(a, &.{ dir, "config.json" }), max_file).?;
        const parsed = json.parseOrNull(a, config_text).?;
        const provider = json.get(json.get(parsed, "providers").?, "local").?;
        try std.testing.expectEqualStrings("http://127.0.0.1:8080/v1", json.str(provider, "base_url"));
        try std.testing.expectEqualStrings("LOCAL_KEY", json.str(json.get(provider, "api_key").?, "env"));
        const plugin = json.get(json.get(parsed, "plugins").?, "hello").?;
        try std.testing.expect(!json.boolOr(plugin, "enabled", true));
        const mcp_text = util.readFile(a, io, try util.join(a, &.{ dir, "mcp.json" }), max_file).?;
        const mcp = json.parseOrNull(a, mcp_text).?;
        const server = json.get(json.get(mcp, "servers").?, "local-server").?;
        try std.testing.expectEqualStrings("/bin/echo", json.str(server, "command"));
    }
}

test "provider and MCP saves preserve unedited fields and secrets on rename" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data =
        \\{"model":"local/qwen","providers":{"local":{"name":"Local","api":"openai-completions","base_url":"http://127.0.0.1:1/v1","cache_control":true,"headers":{"X-Team":"infra"},"api_key":{"keychain":"shared"},"models":{"qwen":{"context":65536,"reasoning":true,"cost":{"input":2}}}}}}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "mcp.json", .data =
        \\{"servers":{"docs":{"url":"https://docs.example.com/mcp","description":"Docs","oauth":{"scopes":["read"]}}}}
    });

    const app = try App.init(std.testing.allocator, io, dir, "dev", true);
    defer app.deinit();
    app.setConfigDir(dir);
    load(app);
    {
        const s = &app.settings;
        try std.testing.expectEqual(@as(usize, 1), s.providers.len);
        fillProvider(app, 0);
        s.p_name.set("Local GPU");
        saveProvider(app);
    }
    load(app);
    {
        const s = &app.settings;
        try std.testing.expectEqualStrings("local/qwen", s.p_default_model.text());
        fillProvider(app, 0);
        s.p_id.set("renamed");
        saveProvider(app);
    }
    const config_text = util.readFile(a, io, try util.join(a, &.{ dir, "config.json" }), max_file).?;
    const parsed = json.parseOrNull(a, config_text).?;
    const renamed = json.get(json.get(parsed, "providers").?, "renamed").?;
    try std.testing.expect(json.boolean(renamed, "cache_control"));
    try std.testing.expectEqualStrings("infra", json.str(json.get(renamed, "headers").?, "X-Team"));
    try std.testing.expectEqualStrings("shared", json.str(json.get(renamed, "api_key").?, "keychain"));
    const model = json.get(json.get(renamed, "models").?, "qwen").?;
    try std.testing.expectEqual(@as(i64, 65536), json.int(model, "context"));
    try std.testing.expect(json.boolean(model, "reasoning"));
    try std.testing.expectEqual(@as(i64, 2), json.int(json.get(model, "cost").?, "input"));

    load(app);
    fillServer(app, 0);
    saveServer(app);
    const mcp_text = util.readFile(a, io, try util.join(a, &.{ dir, "mcp.json" }), max_file).?;
    const mcp = json.parseOrNull(a, mcp_text).?;
    const docs = json.get(json.get(mcp, "servers").?, "docs").?;
    try std.testing.expectEqualStrings("Docs", json.str(docs, "description"));
    try std.testing.expectEqualStrings("read", json.asStr(json.items(json.get(json.get(docs, "oauth").?, "scopes").?)[0]).?);
}
