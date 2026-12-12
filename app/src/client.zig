//! The UI's link to the in-process oi kernel.
//!
//! There is no daemon and no socket: `Engine` owns the kernel on the UI
//! thread and `Client` turns the view's requests into kernel calls. Work that
//! the kernel hands to its job threads is pumped from a small main-thread
//! timer, and the kernel's updates become `.event` messages for `App.drain`.
const std = @import("std");
const Io = std.Io;
const nanoui = @import("nanoui");
const protocol = @import("protocol.zig");
const local = @import("local.zig");
const Allocator = std.mem.Allocator;

pub const SessionRequest = protocol.SessionRequest;
pub const ImagePayload = protocol.ImagePayload;
pub const PromptRequest = protocol.PromptRequest;
pub const Request = protocol.Request;
pub const Kind = protocol.Kind;
pub const Message = protocol.Message;
pub const Diagnostic = local.Diagnostic;
pub const findOi = local.findOi;

pub const Client = struct {
    gpa: Allocator,
    io: Io,
    window: ?*nanoui.Window = null,
    mu: Io.Mutex = .init,
    pending: std.ArrayList(Request) = .empty,
    stopping: std.atomic.Value(bool) = .init(false),
    engine: ?*local.Engine = null,
    /// A queue-only client for the view tests: no kernel, no pump.
    queue_only: bool = false,
    pump_scheduled: bool = false,

    /// The production client: one kernel in this process.
    pub fn createLocal(
        gpa: Allocator,
        io: Io,
        env: *const std.process.Environ.Map,
        cwd: []const u8,
        sandbox_helper: []const u8,
        diag: *local.Diagnostic,
    ) !*Client {
        const engine = try local.Engine.create(gpa, io, env, cwd, sandbox_helper, diag);
        errdefer engine.deinit();
        const self = try gpa.create(Client);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io, .engine = engine };
        return self;
    }

    /// A client that only records requests, for view tests.
    pub fn createTest(gpa: Allocator) !*Client {
        const self = try gpa.create(Client);
        self.* = .{ .gpa = gpa, .io = undefined, .queue_only = true };
        return self;
    }

    pub fn attach(self: *Client, window: ?*nanoui.Window) void {
        if (self.queue_only) {
            self.window = window;
            return;
        }
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.window = window;
    }

    pub fn start(self: *Client) !void {
        if (self.engine) |e| {
            e.start();
            self.schedule(0);
        }
    }

    pub fn stop(self: *Client) void {
        self.stopping.store(true, .release);
        if (self.queue_only) {
            self.window = null;
            return;
        }
        self.mu.lockUncancelable(self.io);
        self.window = null;
        self.mu.unlock(self.io);
    }

    /// Restarts the in-process kernel after settings changed config files.
    /// Refuses while a turn is running; the caller can retry after restoring.
    pub fn reload(self: *Client, diag: *local.Diagnostic) !void {
        const e = self.engine orelse return;
        try e.reload(diag);
        e.start();
        self.schedule(0);
    }

    /// True only when restarting cannot drop queued requests or in-flight
    /// work. The engine alone cannot see requests waiting in `pending`.
    pub fn canReload(self: *Client) bool {
        if (self.queue_only) return self.pending.items.len == 0 and !self.pump_scheduled;
        self.mu.lockUncancelable(self.io);
        const queued = self.pending.items.len;
        self.mu.unlock(self.io);
        if (queued > 0 or self.pump_scheduled) return false;
        if (self.engine) |e| return e.canReload();
        return true;
    }

    pub fn setSecret(self: *Client, name: []const u8, value: []const u8) bool {
        if (self.engine) |e| return e.setSecret(name, value);
        return false;
    }

    pub fn deleteSecret(self: *Client, name: []const u8) bool {
        if (self.engine) |e| return e.deleteSecret(name);
        return false;
    }

    /// Frees queued work, the kernel and this client. Call after `stop` and
    /// after the window loop has returned.
    pub fn deinit(self: *Client) void {
        if (self.engine) |e| e.deinit();
        for (self.pending.items) |r| self.freeRequest(r);
        self.pending.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    /// Queues a request; its strings are copied and freed by the client.
    pub fn send(self: *Client, req: Request) void {
        const owned = self.ownRequest(req) catch return;
        if (self.queue_only) {
            self.pending.append(self.gpa, owned) catch self.freeRequest(owned);
            return;
        }
        self.mu.lockUncancelable(self.io);
        self.pending.append(self.gpa, owned) catch {
            self.mu.unlock(self.io);
            self.freeRequest(owned);
            return;
        };
        self.mu.unlock(self.io);
        self.schedule(0);
    }

    /// Runs queued requests and kernel completions, then hands the resulting
    /// messages to `out` (which must be empty). The caller frees each with
    /// `freeMessage`.
    pub fn drain(self: *Client, out: *std.ArrayList(Message)) void {
        const e = self.engine orelse return;
        self.pump();
        e.takeMessages(out);
    }

    pub fn freeMessage(self: *Client, msg: Message) void {
        if (msg.body.len > 0) self.gpa.free(msg.body);
        if (msg.tag.len > 0) self.gpa.free(msg.tag);
    }

    /// Drains pending requests and pumps the kernel. Main thread only.
    pub fn pump(self: *Client) void {
        const e = self.engine orelse return;
        if (self.stopping.load(.acquire)) return;
        var batch: std.ArrayList(Request) = .empty;
        self.mu.lockUncancelable(self.io);
        std.mem.swap(std.ArrayList(Request), &batch, &self.pending);
        self.mu.unlock(self.io);
        for (batch.items) |req| {
            e.handle(req);
            self.freeRequest(req);
        }
        batch.deinit(self.gpa);
        e.pump();
        if (e.hasMessages()) {
            if (self.window) |w| w.redrawFromAnyThread();
        }
        if (e.active()) self.schedule(e.nextDelay());
    }

    fn schedule(self: *Client, ms: u64) void {
        if (self.queue_only or self.stopping.load(.acquire)) return;
        if (self.pump_scheduled) return;
        self.pump_scheduled = true;
        nanoui.App.after(ms, self, pumpCb);
    }

    fn pumpCb(ctx: ?*anyopaque) callconv(.c) void {
        const self: *Client = @ptrCast(@alignCast(ctx.?));
        self.pump_scheduled = false;
        self.pump();
    }

    fn ownRequest(self: *Client, req: Request) !Request {
        return switch (req) {
            .health, .sessions, .projects, .models, .commands, .permissions, .swarms_all => req,
            .add_project => |p| .{ .add_project = try self.gpa.dupe(u8, p) },
            .remove_project => |p| .{ .remove_project = try self.gpa.dupe(u8, p) },
            .session => |s| .{ .session = .{ .id = try self.gpa.dupe(u8, s.id), .epoch = s.epoch } },
            .create => |cwd| .{ .create = try self.gpa.dupe(u8, cwd) },
            .cancel => |id| .{ .cancel = try self.gpa.dupe(u8, id) },
            .rewind => |r| .{ .rewind = .{
                .sid = try self.gpa.dupe(u8, r.sid),
                .event_id = try self.gpa.dupe(u8, r.event_id),
                .files = r.files,
            } },
            .checkpoint => |id| .{ .checkpoint = try self.gpa.dupe(u8, id) },
            .prompt => |p| blk: {
                const imgs = try self.gpa.alloc(ImagePayload, p.images.len);
                var n: usize = 0;
                var sid: []u8 = &.{};
                var text: []u8 = &.{};
                var model: []u8 = &.{};
                var effort: []u8 = &.{};
                errdefer {
                    for (imgs[0..n]) |im| {
                        self.gpa.free(im.media_type);
                        self.gpa.free(im.data);
                    }
                    self.gpa.free(imgs);
                    if (sid.len > 0) self.gpa.free(sid);
                    if (text.len > 0) self.gpa.free(text);
                    if (model.len > 0) self.gpa.free(model);
                    if (effort.len > 0) self.gpa.free(effort);
                }
                for (p.images) |im| {
                    imgs[n] = .{
                        .media_type = try self.gpa.dupe(u8, im.media_type),
                        .data = try self.gpa.dupe(u8, im.data),
                    };
                    n += 1;
                }
                sid = try self.gpa.dupe(u8, p.sid);
                text = try self.gpa.dupe(u8, p.text);
                model = try self.gpa.dupe(u8, p.model);
                effort = try self.gpa.dupe(u8, p.effort);
                break :blk .{ .prompt = .{
                    .sid = sid,
                    .text = text,
                    .model = model,
                    .effort = effort,
                    .fast = p.fast,
                    .images = imgs,
                } };
            },
            .swarm => |s| .{ .swarm = .{
                .sid = try self.gpa.dupe(u8, s.sid),
                .task = try self.gpa.dupe(u8, s.task),
            } },
            .swarms => |s| .{ .swarms = .{ .id = try self.gpa.dupe(u8, s.id), .epoch = s.epoch } },
            .swarm_stop => |s| .{ .swarm_stop = .{
                .sid = try self.gpa.dupe(u8, s.sid),
                .id = try self.gpa.dupe(u8, s.id),
                .all = s.all,
            } },
            .answer => |a| .{ .answer = .{
                .id = try self.gpa.dupe(u8, a.id),
                .decision = try self.gpa.dupe(u8, a.decision),
            } },
        };
    }

    fn freeRequest(self: *Client, req: Request) void {
        switch (req) {
            .health, .sessions, .projects, .models, .commands, .permissions, .swarms_all => {},
            .add_project => |p| self.gpa.free(p),
            .remove_project => |p| self.gpa.free(p),
            .session => |s| self.gpa.free(s.id),
            .create => |cwd| self.gpa.free(cwd),
            .cancel => |id| self.gpa.free(id),
            .rewind => |r| {
                self.gpa.free(r.sid);
                self.gpa.free(r.event_id);
            },
            .checkpoint => |id| self.gpa.free(id),
            .prompt => |p| {
                self.gpa.free(p.sid);
                self.gpa.free(p.text);
                self.gpa.free(p.model);
                self.gpa.free(p.effort);
                for (p.images) |im| {
                    self.gpa.free(im.media_type);
                    self.gpa.free(im.data);
                }
                self.gpa.free(p.images);
            },
            .swarm => |s| {
                self.gpa.free(s.sid);
                self.gpa.free(s.task);
            },
            .swarms => |s| self.gpa.free(s.id),
            .swarm_stop => |s| {
                self.gpa.free(s.sid);
                self.gpa.free(s.id);
            },
            .answer => |a| {
                self.gpa.free(a.id);
                self.gpa.free(a.decision);
            },
        }
    }
};

test "client request ownership" {
    const client = try Client.createTest(std.testing.allocator);
    defer client.deinit();
    client.send(.{ .create = "/tmp/a" });
    try std.testing.expectEqual(@as(usize, 1), client.pending.items.len);
    try std.testing.expectEqualStrings("/tmp/a", client.pending.items[0].create);
}

test "a pending request blocks kernel reload" {
    const c = try Client.createTest(std.testing.allocator);
    defer c.deinit();
    try std.testing.expect(c.canReload());
    c.send(.{ .create = "/tmp/a" });
    try std.testing.expect(!c.canReload());
}
