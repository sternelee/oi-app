//! State and form buffers for the native Settings pages. Kept apart from
//! `app.zig` and `settings.zig` so both can use it without an import cycle.
const std = @import("std");
const builtin = @import("builtin");
const nanoui = @import("nanoui");
const ui = nanoui.ui;

/// iOS and Android. iOS cannot start a process and Android only the
/// system's shell, so an MCP server added on a phone is reached over HTTP.
const on_phone = builtin.os.tag == .ios or builtin.abi.isAndroid();

pub const Tab = enum { providers, mcp, plugins };

pub const ProviderRow = struct {
    id: []const u8,
    name: []const u8,
    api: []const u8,
    base_url: []const u8,
    models_text: []const u8,
    key_ref: []const u8,
    env_ref: []const u8,
};

pub const ServerRow = struct {
    name: []const u8,
    http: bool,
    detail: []const u8,
    command: []const u8,
    args_text: []const u8,
    env_text: []const u8,
    url: []const u8,
    headers_text: []const u8,
};

pub const PluginRow = struct {
    name: []const u8,
    path: []const u8,
    has_file: bool,
    enabled: bool,
    options_text: []const u8,
    net_text: []const u8,
};

pub const State = struct {
    loaded: bool = false,
    tab: Tab = .providers,
    dir: []const u8 = "",
    /// Copies of the loaded JSON and rows. Reset on every reload.
    arena: std.heap.ArenaAllocator = undefined,
    /// The status line is replaced often; it gets its own arena so resetting
    /// the loaded lists cannot leave it dangling.
    status_arena: std.heap.ArenaAllocator = undefined,
    status: []const u8 = "",
    status_is_error: bool = false,

    providers: []ProviderRow = &.{},
    default_model: []const u8 = "",
    provider_editing: bool = false,
    selected_provider: usize = 0,
    api_open: bool = false,
    api_rect: ui.Rect = .{},

    servers: []ServerRow = &.{},
    server_editing: bool = false,
    selected_server: usize = 0,
    /// The form's transport. A new server is HTTP on a phone.
    mcp_http: bool = on_phone,

    plugins: []PluginRow = &.{},
    selected_plugin: usize = 0,
    plugin_editing: bool = false,

    // Provider form.
    p_id: ui.TextBuffer = .{},
    p_name: ui.TextBuffer = .{},
    p_api: ui.TextBuffer = .{},
    p_base: ui.TextBuffer = .{},
    p_models: ui.TextBuffer = .{},
    p_key: ui.TextBuffer = .{},
    p_key_env: ui.TextBuffer = .{},
    p_default_model: ui.TextBuffer = .{},

    // MCP form.
    m_name: ui.TextBuffer = .{},
    m_command: ui.TextBuffer = .{},
    m_args: ui.TextBuffer = .{},
    m_env: ui.TextBuffer = .{},
    m_url: ui.TextBuffer = .{},
    m_headers: ui.TextBuffer = .{},

    // Plugin form.
    pl_options: ui.TextBuffer = .{},
    pl_net: ui.TextBuffer = .{},

    pub fn init(self: *State, gpa: std.mem.Allocator) void {
        self.* = .{};
        self.arena = .init(gpa);
        self.status_arena = .init(gpa);
    }

    pub fn deinit(self: *State) void {
        const info = @typeInfo(State).@"struct";
        inline for (info.field_names, info.field_types) |name, T| {
            if (T == ui.TextBuffer) @field(self, name).deinit();
        }
        self.arena.deinit();
        self.status_arena.deinit();
        self.* = undefined;
    }

    /// Drops the loaded rows/JSON; form buffers and the open tab stay.
    pub fn reset(self: *State) void {
        self.arena.deinit();
        self.arena = .init(self.arena.child_allocator);
        self.providers = &.{};
        self.servers = &.{};
        self.plugins = &.{};
        self.default_model = "";
        self.loaded = false;
        self.provider_editing = false;
        self.server_editing = false;
        self.plugin_editing = false;
        self.api_open = false;
    }

    pub fn setStatus(self: *State, text: []const u8, is_error: bool) void {
        self.status_arena.deinit();
        self.status_arena = .init(self.status_arena.child_allocator);
        self.status = self.status_arena.allocator().dupe(u8, text) catch "";
        self.status_is_error = is_error;
    }

    pub fn a(self: *State) std.mem.Allocator {
        return self.arena.allocator();
    }
};
