//! The in-process oi backend.
//!
//! The app does not talk to `oi serve`: it links the kernel (`Kernel`) and
//! runs the same agent loop, tools, permission gate, sub-agents, swarms,
//! plugins and MCP supervisor in this process. `Engine` owns the kernel on
//! the UI thread; `Client` pumps it from the UI event loop.
//!
//! Requests and replies keep the shapes the view already understood (the old
//! HTTP JSON), so the UI is independent of the backend's transport.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const oi = @import("oi");
const protocol = @import("protocol.zig");

const Kernel = oi.Kernel;
const json = oi.json;
const util = oi.util;
const config = oi.config;
const agent = oi.agent;
const commands = oi.commands;
const checkpoint = oi.checkpoint;
const rewind_mod = oi.rewind;
const subagent = oi.subagent;

pub const Diagnostic = Kernel.Diagnostic;

/// Owns one running turn until its continuation fires.
const Run = struct {
    engine: *Engine,
    turn: ?*oi.Turn = null,

    fn done(ctx: *Run, _: *Kernel, _: Kernel.Result) void {
        if (ctx.turn) |t| t.destroy();
        const gpa = ctx.engine.gpa;
        gpa.destroy(ctx);
    }
};

pub const Engine = struct {
    gpa: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    k: *Kernel,
    /// The kernel is open. A failed reload leaves it false until the caller
    /// restores the previous config and retries.
    live: bool = false,
    /// The config strings passed to `Kernel.open` must outlive it.
    cfg_arena: std.heap.ArenaAllocator,
    /// Where sessions run and the optional sandbox helper: copied before the
    /// config arena is reset by a reload.
    cwd: []const u8,
    sandbox_helper: []const u8,
    out: std.ArrayList(protocol.Message) = .empty,
    /// Open approvals by permission id ("p{ask}").
    asks: std.StringArrayHashMapUnmanaged(Pending) = .empty,
    /// Sessions with a turn running (roots and sub-agents).
    busy: std.StringHashMapUnmanaged(void) = .empty,
    sink_id: u32 = 0,
    started: bool = false,

    pub const Pending = struct {
        ask: u32,
        /// The permission notice's event data, for GET /permission.
        update: []u8,
    };

    pub fn create(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, cwd: []const u8, sandbox_helper: []const u8, diag: *Kernel.Diagnostic) !*Engine {
        const self = try gpa.create(Engine);
        errdefer gpa.destroy(self);
        const cwd_copy = try gpa.dupe(u8, cwd);
        errdefer gpa.free(cwd_copy);
        const helper_copy = try gpa.dupe(u8, sandbox_helper);
        errdefer gpa.free(helper_copy);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .env = env,
            .k = undefined,
            .cfg_arena = .init(gpa),
            .cwd = cwd_copy,
            .sandbox_helper = helper_copy,
        };
        errdefer self.cfg_arena.deinit();
        try self.openKernel(diag);
        return self;
    }

    /// Opens the kernel with the current config files. Assumes no old kernel
    /// is live and the config arena is fresh.
    fn openKernel(self: *Engine, diag: *Kernel.Diagnostic) !void {
        const a = self.cfg_arena.allocator();
        var cfg = config.defaults(a, self.io, self.env) catch return error.OutOfMemory;
        cfg.cwd = a.dupe(u8, self.cwd) catch return error.OutOfMemory;
        config.load(&cfg, a, self.io, self.env, diag) catch return error.InvalidConfig;

        const k = Kernel.open(self.gpa, self.io, self.env, cfg, diag) catch return error.OpenFailed;
        errdefer k.close();
        if (self.sandbox_helper.len > 0) {
            k.self_exe = k.arena.allocator().dupe(u8, self.sandbox_helper) catch "";
        }
        oi.plane.start(k, diag) catch return error.OpenFailed;

        k.asker = Kernel.Asker.init(self, ask, dismiss);
        const sink_id = k.subscribe(Kernel.Sink.init(self, sink));
        self.k = k;
        self.sink_id = sink_id;
        self.live = true;
        self.started = false;
    }

    /// Stops all work and closes the kernel, keeping the engine object usable
    /// for another `openKernel`.
    fn closeKernel(self: *Engine) void {
        if (!self.live) return;
        // Decline every open approval (even when `dismiss` does not fire),
        // then cancel and pump turns to completion.
        while (self.asks.count() > 0) {
            var it = self.asks.iterator();
            const first = it.next() orelse break;
            const kv = self.asks.fetchOrderedRemove(first.key_ptr.*) orelse break;
            self.gpa.free(kv.key);
            self.gpa.free(kv.value.update);
            self.k.answer(kv.value.ask, .no);
        }
        self.k.asker = null;
        self.k.requestCancel();
        var n: usize = 0;
        while (n < 100 and (self.k.runningTurns() > 0 or self.k.inflight > 0 or self.k.agents.queued() > 0)) : (n += 1) {
            self.k.pumpFor(10);
        }
        self.k.unsubscribe(self.sink_id);
        self.k.close();
        self.live = false;
        self.clearQueue();
        self.clearAsks();
        var bit = self.busy.keyIterator();
        while (bit.next()) |key| self.gpa.free(key.*);
        self.busy.deinit(self.gpa);
        self.busy = .empty;
    }

    fn clearAsks(self: *Engine) void {
        var it = self.asks.iterator();
        while (it.next()) |e| {
            self.gpa.free(e.key_ptr.*);
            self.gpa.free(e.value_ptr.update);
        }
        self.asks.deinit(self.gpa);
        self.asks = .empty;
    }

    /// Restarts the kernel so saved provider, MCP and plugin changes load.
    /// Refuses while a turn or background job is active. If opening fails the
    /// engine is left closed; callers can restore their files and retry.
    pub fn reload(self: *Engine, diag: *Kernel.Diagnostic) !void {
        if (self.live) {
            if (self.k.runningTurns() > 0 or self.k.inflight > 0 or self.k.agents.queued() > 0) return error.Busy;
            self.closeKernel();
        }
        self.cfg_arena.deinit();
        self.cfg_arena = .init(self.gpa);
        self.sink_id = 0;
        try self.openKernel(diag);
    }

    pub fn deinit(self: *Engine) void {
        self.closeKernel();
        self.cfg_arena.deinit();
        self.clearQueue();
        self.out.deinit(self.gpa);
        self.clearAsks();
        var bit = self.busy.keyIterator();
        while (bit.next()) |key| self.gpa.free(key.*);
        self.busy.deinit(self.gpa);
        self.gpa.free(self.cwd);
        self.gpa.free(self.sandbox_helper);
        self.gpa.destroy(self);
    }

    fn clearQueue(self: *Engine) void {
        for (self.out.items) |m| {
            if (m.body.len > 0) self.gpa.free(m.body);
            if (m.tag.len > 0) self.gpa.free(m.tag);
        }
        self.out.clearRetainingCapacity();
    }

    /// Announces the live link once; the view then asks for the first lists.
    pub fn start(self: *Engine) void {
        if (!self.live or self.started) return;
        self.started = true;
        self.emit(.sse_open, 0, "", "", 0);
    }

    /// Stores a provider/plugin credential in the OS keychain (or its 0600
    /// fallback) under the name the config file refers to.
    pub fn setSecret(self: *Engine, name: []const u8, value: []const u8) bool {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        return oi.secrets.keychainSet(arena.allocator(), self.io, name, value);
    }

    pub fn deleteSecret(self: *Engine, name: []const u8) bool {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        return oi.secrets.keychainDelete(arena.allocator(), self.io, name);
    }

    /// True when the engine has no running turn/job. Callers should use
    /// `Client.canReload`, which also accounts for requests waiting in the
    /// client queue.
    pub fn canReload(self: *const Engine) bool {
        return !self.live or (self.k.runningTurns() == 0 and self.k.inflight == 0 and self.k.agents.queued() == 0);
    }

    /// Processes finished jobs and continuations. Called on the UI thread.
    pub fn pump(self: *Engine) void {
        if (!self.live) return;
        self.k.pumpFor(0);
    }

    pub fn active(self: *const Engine) bool {
        if (!self.live) return false;
        return self.k.runningTurns() > 0 or
            self.k.inflight > 0 or
            self.k.agents.queued() > 0 or
            self.k.agents.children.items.len > 0 or
            self.k.timerDueIn() != null;
    }

    pub fn nextDelay(self: *const Engine) u64 {
        if (!self.live) return 16;
        const due = self.k.timerDueIn() orelse 16;
        return @intCast(@max(@min(due, 16), 0));
    }

    pub fn hasMessages(self: *const Engine) bool {
        return self.out.items.len > 0;
    }

    /// Hands the queued messages to the view. The caller frees each message.
    pub fn takeMessages(self: *Engine, out: *std.ArrayList(protocol.Message)) void {
        std.mem.swap(std.ArrayList(protocol.Message), out, &self.out);
    }

    fn emit(self: *Engine, kind: protocol.Kind, status: u16, body: []const u8, tag: []const u8, epoch: u64) void {
        var b: []u8 = @constCast(&[_]u8{});
        if (body.len > 0) b = self.gpa.dupe(u8, body) catch return;
        var t: []u8 = @constCast(&[_]u8{});
        if (tag.len > 0) t = self.gpa.dupe(u8, tag) catch {
            if (b.len > 0) self.gpa.free(b);
            return;
        };
        self.pushOwned(kind, status, b, t, epoch);
    }

    fn pushOwned(self: *Engine, kind: protocol.Kind, status: u16, body: []u8, tag: []u8, epoch: u64) void {
        self.out.append(self.gpa, .{ .kind = kind, .status = status, .body = body, .tag = tag, .epoch = epoch }) catch {
            if (body.len > 0) self.gpa.free(body);
            if (tag.len > 0) self.gpa.free(tag);
        };
    }

    /// One kernel update, in the same JSON the HTTP client used to receive.
    fn sink(self: *Engine, u: Kernel.Update) void {
        switch (u.kind) {
            .turn_start, .agent_start => self.markBusy(u.session_id, true),
            .turn_end, .agent_end => self.markBusy(u.session_id, false),
            else => {},
        }
        const body = updateJson(self.gpa, u) catch return;
        const tag = self.gpa.dupe(u8, u.kind.name()) catch {
            self.gpa.free(body);
            return;
        };
        self.pushOwned(.event, 0, body, tag, 0);
    }

    fn markBusy(self: *Engine, sid: []const u8, on: bool) void {
        if (sid.len == 0) return;
        if (on) {
            if (self.busy.contains(sid)) return;
            const key = self.gpa.dupe(u8, sid) catch return;
            self.busy.put(self.gpa, key, {}) catch self.gpa.free(key);
        } else {
            if (self.busy.fetchRemove(sid)) |kv| self.gpa.free(kv.key);
        }
    }

    fn isBusy(self: *const Engine, sid: []const u8) bool {
        return self.busy.contains(sid);
    }

    /// The gate asks the view to approve a tool call. The request stays open
    /// until the user answers it (or the turn is cancelled).
    fn ask(self: *Engine, k: *Kernel, q: Kernel.Ask) void {
        var pid_buf: [16]u8 = undefined;
        const pid = std.fmt.bufPrint(&pid_buf, "p{d}", .{q.id}) catch return k.answer(q.id, .no);
        var text_buf: [1024]u8 = undefined;
        const label = if (q.label.len > 0) (std.fmt.allocPrint(self.gpa, "[{s}] ", .{q.label}) catch "") else "";
        defer if (label.len > 0) self.gpa.free(label);
        const text = std.fmt.bufPrint(&text_buf, "permission {s}: {s}{s}", .{ pid, label, util.cutUtf8(q.summary, 800) }) catch q.summary;

        var raw_arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer raw_arena.deinit();
        const ra = raw_arena.allocator();
        const raw = json.stringify(ra, json.object(ra, .{
            .permission_id = pid,
            .command = q.command,
            .diff = q.diff,
            .rules = json.from(ra, q.rules) catch json.emptyArray(ra),
        }) catch json.emptyObject()) catch "";

        const root = if (k.scopeOf(q.session_id)) |sc| sc.root().sid else q.session_id;
        const u: Kernel.Update = .{
            .kind = .notice,
            .session_id = q.session_id,
            .parent_session_id = q.parent_session_id,
            .root_session_id = root,
            .agent = q.agent,
            .tool_name = q.tool,
            .tool_id = pid,
            .text = text,
            .raw = raw,
        };
        const key = self.gpa.dupe(u8, pid) catch return k.answer(q.id, .no);
        const data = updateJson(self.gpa, u) catch {
            self.gpa.free(key);
            return k.answer(q.id, .no);
        };
        self.asks.put(self.gpa, key, .{ .ask = q.id, .update = data }) catch {
            self.gpa.free(key);
            self.gpa.free(data);
            return k.answer(q.id, .no);
        };
        k.emit(u);
    }

    fn dismiss(self: *Engine, id: u32) void {
        var pid_buf: [16]u8 = undefined;
        const pid = std.fmt.bufPrint(&pid_buf, "p{d}", .{id}) catch return;
        const kv = self.asks.fetchOrderedRemove(pid);
        if (kv) |e| {
            self.gpa.free(e.key);
            self.gpa.free(e.value.update);
        }
    }

    // ---- requests --------------------------------------------------------------

    pub fn handle(self: *Engine, req: protocol.Request) void {
        if (!self.live) return;
        switch (req) {
            .health => self.emit(.health, 200, self.healthJson(), "", 0),
            .sessions => self.sessions(),
            .projects => self.projects(),
            .add_project => |path| self.addProject(path),
            .remove_project => |path| self.removeProject(path),
            .models => self.models(),
            .commands => self.listCommands(),
            .permissions => self.permissions(),
            .session => |s| self.session(s.id, s.epoch),
            .create => |cwd| self.createSession(cwd),
            .prompt => |p| self.prompt(p),
            .rewind => |r| self.rewind(r.sid, r.event_id, r.files),
            .checkpoint => |sid| self.exportCheckpoint(sid),
            .swarm => |s| self.startSwarm(s.sid, s.task),
            .swarms => |s| self.swarms(s.id, s.epoch),
            .swarms_all => self.swarmsAll(),
            .swarm_stop => |s| self.stopSwarms(s.sid, s.id, s.all),
            .cancel => |sid| self.cancel(sid),
            .answer => |a| self.answer(a.id, a.decision),
        }
    }

    fn healthJson(self: *Engine) []const u8 {
        _ = self;
        return std.fmt.comptimePrint("{{\"ok\":true,\"name\":\"oi\",\"version\":\"{s}\",\"token\":false}}", .{oi.version});
    }

    fn sessions(self: *Engine) void {
        var realm: std.heap.ArenaAllocator = .init(self.gpa);
        defer realm.deinit();
        const a = realm.allocator();
        const list = self.k.store.listSessions(a, 1000) catch |e| return self.fail(.sessions, 500, @errorName(e));
        var aw: Io.Writer.Allocating = .init(a);
        const w = &aw.writer;
        w.writeAll("{\"sessions\":[") catch return;
        for (list, 0..) |info, i| {
            if (i > 0) w.writeByte(',') catch return;
            w.print("{{\"id\":{f},\"title\":{f},\"cwd\":{f},\"head\":{f},\"events\":{d},\"created_ns\":{d},\"running\":{}}}", .{
                json.fmtString(info.id), json.fmtString(info.title), json.fmtString(info.cwd), json.fmtString(info.head), info.n_events, info.created_ns, self.isBusy(info.id),
            }) catch return;
        }
        w.writeAll("]}") catch return;
        self.emit(.sessions, 200, aw.written(), "", 0);
    }

    fn projects(self: *Engine) void {
        var realm: std.heap.ArenaAllocator = .init(self.gpa);
        defer realm.deinit();
        const a = realm.allocator();
        const list = self.k.store.listProjects(a) catch |e| return self.fail(.projects, 500, @errorName(e));
        var aw: Io.Writer.Allocating = .init(a);
        const w = &aw.writer;
        w.print("{{\"default\":{f},\"home\":{f},\"projects\":[", .{ json.fmtString(self.k.cfg.cwd), json.fmtString(util.homeDir(self.k.env)) }) catch return;
        for (list, 0..) |p, i| {
            if (i > 0) w.writeByte(',') catch return;
            w.print("{{\"path\":{f},\"name\":{f},\"sessions\":{d},\"last_ns\":{d}}}", .{
                json.fmtString(p.path), json.fmtString(std.fs.path.basename(p.path)), p.sessions, p.last_ns,
            }) catch return;
        }
        w.writeAll("]}") catch return;
        self.emit(.projects, 200, aw.written(), "", 0);
    }

    fn addProject(self: *Engine, raw: []const u8) void {
        var realm: std.heap.ArenaAllocator = .init(self.gpa);
        defer realm.deinit();
        const a = realm.allocator();
        const path = projectPath(self, a, raw) catch |e| return self.fail(.add_project, 400, projectError(e));
        self.k.store.addProject(path) catch |e| return self.fail(.add_project, 500, @errorName(e));
        var aw: Io.Writer.Allocating = .init(a);
        aw.writer.print("{{\"path\":{f}}}", .{json.fmtString(path)}) catch return;
        self.emit(.add_project, 201, aw.written(), "", 0);
    }

    fn removeProject(self: *Engine, raw: []const u8) void {
        var realm: std.heap.ArenaAllocator = .init(self.gpa);
        defer realm.deinit();
        const a = realm.allocator();
        const path = absPath(self, a, raw) catch |e| return self.fail(.remove_project, 400, projectError(e));
        self.k.store.removeProject(path) catch |e| return self.fail(.remove_project, 500, @errorName(e));
        var aw: Io.Writer.Allocating = .init(a);
        aw.writer.print("{{\"path\":{f}}}", .{json.fmtString(path)}) catch return;
        self.emit(.remove_project, 200, aw.written(), "", 0);
    }

    fn models(self: *Engine) void {
        self.k.refreshCatalogInBackground();
        var realm: std.heap.ArenaAllocator = .init(self.gpa);
        defer realm.deinit();
        const a = realm.allocator();
        var b: std.ArrayList(u8) = .empty;
        b.print(a, "{{\"current\":{f},\"effort\":{f},\"fast\":{},\"models\":[", .{ json.fmtString(self.k.model.ref(a) catch ""), json.fmtString(self.k.cfg.effort), self.k.cfg.fast }) catch return;
        var n: usize = 0;
        for (self.k.catalog.providers.values()) |p| for (p.models.values()) |m| {
            if (m.api == .unsupported) continue;
            b.print(a, "{s}{{\"id\":{f},\"name\":{f},\"provider\":{f},\"provider_name\":{f},\"connected\":true,", .{
                if (n > 0) "," else "", json.fmtString(m.ref(a) catch ""), json.fmtString(m.name), json.fmtString(p.id), json.fmtString(p.name),
            }) catch return;
            oi.serve.modelCaps(&b, a, m) catch return;
            b.append(a, '}') catch return;
            n += 1;
        };
        b.appendSlice(a, "]}") catch return;
        self.emit(.models, 200, b.items, "", 0);
    }

    fn listCommands(self: *Engine) void {
        var realm: std.heap.ArenaAllocator = .init(self.gpa);
        defer realm.deinit();
        const a = realm.allocator();
        var b: std.ArrayList(u8) = .empty;
        b.appendSlice(a, "{\"commands\":[") catch return;
        var n: usize = 0;
        for (commands.builtin) |c| {
            b.print(a, "{s}{{\"name\":{f},\"description\":{f},\"argument_hint\":{f},\"source\":\"builtin\"}}", .{
                if (n > 0) "," else "", json.fmtString(c.name), json.fmtString(c.description), json.fmtString(c.args),
            }) catch return;
            n += 1;
        }
        for (self.k.commands.list.items) |c| {
            b.print(a, ",{{\"name\":{f},\"description\":{f},\"argument_hint\":{f},\"source\":{f}}}", .{
                json.fmtString(c.name), json.fmtString(c.description), json.fmtString(c.argument_hint), json.fmtString(c.source),
            }) catch return;
        }
        for (self.k.skills.list.items) |sk| {
            b.print(a, ",{{\"name\":{f},\"description\":{f},\"argument_hint\":\"[task]\",\"source\":{f}}}", .{
                json.fmtString(sk.name), json.fmtString(sk.description), json.fmtString(sk.path),
            }) catch return;
        }
        b.appendSlice(a, "]}") catch return;
        self.emit(.commands, 200, b.items, "", 0);
    }

    fn permissions(self: *Engine) void {
        var realm: std.heap.ArenaAllocator = .init(self.gpa);
        defer realm.deinit();
        const a = realm.allocator();
        var b: std.ArrayList(u8) = .empty;
        b.appendSlice(a, "{\"permissions\":[") catch return;
        for (self.asks.values(), 0..) |p, i| {
            if (i > 0) b.append(a, ',') catch return;
            b.appendSlice(a, p.update) catch return;
        }
        b.appendSlice(a, "]}") catch return;
        self.emit(.permissions, 200, b.items, "", 0);
    }

    fn session(self: *Engine, sid: []const u8, epoch: u64) void {
        var realm: std.heap.ArenaAllocator = .init(self.gpa);
        defer realm.deinit();
        const a = realm.allocator();
        const info = (self.k.store.getSession(a, sid) catch null) orelse return self.failEpoch(.session, 404, "{\"error\":\"no such session\"}", epoch);
        var aw: Io.Writer.Allocating = .init(a);
        const w = &aw.writer;
        w.print("{{\"id\":{f},\"title\":{f},\"cwd\":{f},\"head\":{f},\"running\":{},\"path\":[", .{
            json.fmtString(info.id), json.fmtString(info.title), json.fmtString(info.cwd), json.fmtString(info.head), self.isBusy(info.id),
        }) catch return;
        for (self.k.store.path(a, info.head) catch &.{}, 0..) |ev, i| {
            if (i > 0) w.writeByte(',') catch return;
            w.print("{{\"id\":{f},\"kind\":{f},\"ts_ns\":{d},\"tokens_in\":{d},\"tokens_out\":{d},\"tainted\":{},\"payload\":{s}}}", .{
                json.fmtString(ev.id), json.fmtString(ev.kind), ev.ts_ns, ev.tokens_in, ev.tokens_out, ev.tainted, ev.payload,
            }) catch return;
        }
        w.writeAll("]}") catch return;
        self.emit(.session, 200, aw.written(), "", epoch);
    }

    fn createSession(self: *Engine, cwd: []const u8) void {
        var realm: std.heap.ArenaAllocator = .init(self.gpa);
        defer realm.deinit();
        const a = realm.allocator();
        const sid = self.k.store.createSession(a, if (cwd.len > 0) cwd else self.k.cfg.cwd, .{}) catch |e| return self.fail(.create, 500, @errorName(e));
        var aw: Io.Writer.Allocating = .init(a);
        aw.writer.print("{{\"id\":{f}}}", .{json.fmtString(sid)}) catch return;
        self.emit(.create, 201, aw.written(), "", 0);
    }

    fn prompt(self: *Engine, p: protocol.PromptRequest) void {
        if (p.text.len == 0 and p.images.len == 0) return self.fail(.prompt, 400, "{\"error\":\"text is required\"}");
        var realm: std.heap.ArenaAllocator = .init(self.gpa);
        defer realm.deinit();
        const a = realm.allocator();
        const info = (self.k.store.getSession(a, p.sid) catch null) orelse return self.fail(.prompt, 404, "{\"error\":\"no such session\"}");

        var model = self.k.model;
        var model_ref = p.model;
        if (model_ref.len == 0) model_ref = self.k.sessionLastModel(a, info.id);
        if (model_ref.len > 0) {
            if (self.k.catalog.resolve(model_ref)) |m| {
                model = m;
            } else if (p.model.len > 0) {
                const msg = std.fmt.allocPrint(a, "{{\"error\":{f}}}", .{json.fmtString(std.fmt.allocPrint(a, "unknown model \"{s}\"", .{p.model}) catch "unknown model")}) catch return;
                return self.fail(.prompt, 400, msg);
            }
        }

        var why: []const u8 = "";
        var images = json.emptyArray(a);
        for (p.images) |im| {
            json.push(&images, json.object(a, .{ .media_type = im.media_type, .data = im.data }) catch return) catch return;
        }
        const blocks = agent.imageBlocks(a, json.items(images), &why) catch {
            const msg = std.fmt.allocPrint(a, "{{\"error\":{f}}}", .{json.fmtString(why)}) catch return;
            return self.fail(.prompt, 400, msg);
        };
        const effort: ?[]const u8 = if (p.effort.len > 0) p.effort else null;
        if (effort) |e| {
            var ok = false;
            for (config.effort_levels) |l| if (std.mem.eql(u8, l, e)) {
                ok = true;
            };
            if (!ok) return self.fail(.prompt, 400, "{\"error\":\"effort must be none, minimal, low, medium, high, xhigh or max\"}");
        }

        const run = self.gpa.create(Run) catch return self.fail(.prompt, 500, "{\"error\":\"out of memory\"}");
        run.* = .{ .engine = self };
        const turn = agent.startPrompt(self.k, .{
            .sid = info.id,
            .text = p.text,
            .model = model,
            .effort = effort,
            .fast = p.fast,
            .blocks = blocks,
        }, .init(run, Run.done)) catch |e| {
            self.gpa.destroy(run);
            const msg = switch (e) {
                error.Busy => "{\"error\":\"a turn is already running on this session\"}",
                error.OutOfMemory => "{\"error\":\"out of memory\"}",
                error.Store => "{\"error\":\"store error\"}",
            };
            return self.fail(.prompt, if (e == error.Busy) 409 else 500, msg);
        };
        run.turn = turn;
        var aw: Io.Writer.Allocating = .init(a);
        aw.writer.print("{{\"session_id\":{f},\"model\":{f},\"status\":\"running\"}}", .{
            json.fmtString(info.id), json.fmtString(model.ref(a) catch ""),
        }) catch return;
        self.emit(.prompt, 202, aw.written(), "", 0);
    }

    fn rewind(self: *Engine, sid: []const u8, event_id: []const u8, files: bool) void {
        var realm: std.heap.ArenaAllocator = .init(self.gpa);
        defer realm.deinit();
        const a = realm.allocator();
        const ev = (self.k.store.getEvent(a, event_id) catch null) orelse return self.fail(.rewind, 404, "{\"error\":\"no such event in this session\"}");
        if (sid.len > 0 and !std.mem.startsWith(u8, ev.session_id, sid)) return self.fail(.rewind, 404, "{\"error\":\"no such event in this session\"}");
        if (self.k.scopeOf(ev.session_id) != null) return self.fail(.rewind, 409, "{\"error\":\"the session is busy\"}");
        const res = rewind_mod.rewind(self.k, a, ev.session_id, ev.id, .{ .files = files }) catch |e| return self.fail(.rewind, 404, jsonError(a, @errorName(e)));
        const restored = json.from(a, res.outcome.restored) catch json.emptyArray(a);
        const conflicts = json.from(a, res.outcome.conflicts) catch json.emptyArray(a);
        const failed = json.from(a, res.outcome.failed) catch json.emptyArray(a);
        var aw: Io.Writer.Allocating = .init(a);
        aw.writer.print("{{\"session_id\":{f},\"head\":{f},\"restored\":{f},\"conflicts\":{f},\"failed\":{f}}}", .{
            json.fmtString(ev.session_id), json.fmtString(ev.id),
            json.fmtValue(restored), json.fmtValue(conflicts), json.fmtValue(failed),
        }) catch return;
        self.emit(.rewind, 200, aw.written(), "", 0);
    }

    fn exportCheckpoint(self: *Engine, sid: []const u8) void {
        var realm: std.heap.ArenaAllocator = .init(self.gpa);
        defer realm.deinit();
        const a = realm.allocator();
        const data = checkpoint.exportSession(self.k, a, sid) catch |e| return self.fail(.checkpoint, 404, jsonError(a, @errorName(e)));
        self.emit(.checkpoint, 200, data, "", 0);
    }

    fn startSwarm(self: *Engine, sid: []const u8, task: []const u8) void {
        var realm: std.heap.ArenaAllocator = .init(self.gpa);
        defer realm.deinit();
        const a = realm.allocator();
        const info = (self.k.store.getSession(a, sid) catch null) orelse return self.fail(.swarm, 404, "{\"error\":\"no such session\"}");
        if (info.parent_session.len > 0) return self.fail(.swarm, 409, "{\"error\":\"a sub-agent session cannot start a swarm\"}");
        const msg = subagent.requestSwarm(self.k, a, sid, task) catch |e| return self.fail(.swarm, switch (e) {
            error.Empty => 400,
            error.NoSession => 404,
            error.ReadOnly => 409,
            error.OutOfMemory => 500,
        }, jsonError(a, switch (e) {
            error.Empty => "task is required",
            error.NoSession => "no such session",
            error.ReadOnly => "swarm sessions write files; leave read-only mode first",
            error.OutOfMemory => "out of memory",
        }));
        var b: std.ArrayList(u8) = .empty;
        b.print(a, "{{\"text\":{f},", .{json.fmtString(msg)}) catch return;
        writeSwarms(&b, a, self.k, sid) catch return;
        b.append(a, '}') catch return;
        self.emit(.swarm, 202, b.items, "", 0);
    }

    fn swarms(self: *Engine, sid: []const u8, epoch: u64) void {
        var realm: std.heap.ArenaAllocator = .init(self.gpa);
        defer realm.deinit();
        const a = realm.allocator();
        var b: std.ArrayList(u8) = .empty;
        b.append(a, '{') catch return;
        writeSwarms(&b, a, self.k, sid) catch return;
        b.append(a, '}') catch return;
        self.emit(.swarms, 200, b.items, "", epoch);
    }

    fn swarmsAll(self: *Engine) void {
        var realm: std.heap.ArenaAllocator = .init(self.gpa);
        defer realm.deinit();
        const a = realm.allocator();
        var b: std.ArrayList(u8) = .empty;
        b.append(a, '{') catch return;
        writeSwarms(&b, a, self.k, "") catch return;
        b.append(a, '}') catch return;
        self.emit(.swarms_all, 200, b.items, "", 0);
    }

    fn stopSwarms(self: *Engine, sid: []const u8, id: []const u8, all: bool) void {
        const which = if (all) "all" else id;
        const n = subagent.stopSwarms(self.k, sid, which);
        var buf: [128]u8 = undefined;
        const body = std.fmt.bufPrint(&buf, "{{\"stopped\":{d}}}", .{n}) catch return;
        self.emit(.swarm_stop, 200, body, "", 0);
    }

    fn cancel(self: *Engine, sid: []const u8) void {
        const ok = self.k.cancelSession(sid);
        self.emit(.cancel, if (ok) 202 else 409, if (ok) "{\"ok\":true}" else "{\"error\":\"no turn is running on this session\"}", "", 0);
    }

    fn answer(self: *Engine, id: []const u8, decision: []const u8) void {
        const ans: Kernel.AskAnswer = if (std.mem.eql(u8, decision, "allow"))
            .yes
        else if (std.mem.eql(u8, decision, "always"))
            .always
        else if (std.mem.eql(u8, decision, "reject"))
            .no
        else
            return self.fail(.answer, 400, "{\"error\":\"decision must be allow|always|reject\"}");
        const kv = self.asks.fetchOrderedRemove(id) orelse return self.fail(.answer, 404, "{\"error\":\"no such permission request (answered, expired or cancelled)\"}");
        self.gpa.free(kv.key);
        self.gpa.free(kv.value.update);
        self.k.answer(kv.value.ask, ans);
        self.emit(.answer, 200, "{\"ok\":true}", "", 0);
    }

    fn fail(self: *Engine, kind: protocol.Kind, status: u16, msg: []const u8) void {
        self.failEpoch(kind, status, msg, 0);
    }

    fn failEpoch(self: *Engine, kind: protocol.Kind, status: u16, msg: []const u8, epoch: u64) void {
        var buf: [256]u8 = undefined;
        const body = if (msg.len > 0 and msg[0] == '{') msg else std.fmt.bufPrint(&buf, "{{\"error\":{f}}}", .{json.fmtString(util.cutUtf8(msg, 200))}) catch msg;
        self.emit(kind, status, body, "", epoch);
    }

    fn absPath(self: *Engine, a: Allocator, raw: []const u8) error{ NotAbsolute, OutOfMemory }![]const u8 {
        const p = std.mem.trim(u8, raw, " \t\r\n");
        const home = util.homeDir(self.k.env);
        const full = if (std.mem.eql(u8, p, "~"))
            home
        else if (std.mem.startsWith(u8, p, "~/") or std.mem.startsWith(u8, p, "~\\"))
            util.join(a, &.{ home, p[2..] }) catch return error.OutOfMemory
        else
            p;
        if (full.len == 0 or !std.fs.path.isAbsolute(full)) return error.NotAbsolute;
        return std.fs.path.resolveAlloc(a, &.{full}) catch error.OutOfMemory;
    }

    fn projectPath(self: *Engine, a: Allocator, raw: []const u8) error{ NotAbsolute, NotADirectory, OutOfMemory }![]const u8 {
        const p = self.absPath(a, raw) catch |e| return e;
        var d = Io.Dir.cwd().openDir(self.io, p, .{}) catch return error.NotADirectory;
        d.close(self.io);
        return p;
    }
};

fn projectError(e: anyerror) []const u8 {
    return switch (e) {
        error.NotAbsolute => "path must be absolute (or start with ~)",
        error.NotADirectory => "not a directory",
        else => @errorName(e),
    };
}

fn jsonError(a: Allocator, msg: []const u8) []const u8 {
    return std.fmt.allocPrint(a, "{{\"error\":{f}}}", .{json.fmtString(msg)}) catch "{\"error\":\"out of memory\"}";
}

/// The `oi` executable the optional OS sandbox re-executes. An empty result
/// means no helper was found; the agent still runs, but `sandbox: require`
/// refuses shell and MCP children.
pub fn findOi(gpa: Allocator, io: Io, env: *const std.process.Environ.Map) ?[]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (env.get("PATH")) |path| {
        const sep: u8 = if (@import("builtin").os.tag == .windows) ';' else ':';
        var dirs = std.mem.splitScalar(u8, path, sep);
        while (dirs.next()) |dir| {
            if (dir.len == 0) continue;
            const p = std.fs.path.join(a, &.{ dir, "oi" }) catch continue;
            if (Io.Dir.cwd().access(io, p, .{ .execute = true })) |_| return gpa.dupe(u8, p) catch null else |_| {}
        }
    }
    const home = util.homeDir(env);
    const common = [_][]const u8{
        std.fs.path.join(a, &.{ home, ".local", "bin", "oi" }) catch "",
        "/opt/homebrew/bin/oi",
        "/usr/local/bin/oi",
        "/usr/bin/oi",
    };
    for (common) |p| {
        if (p.len == 0) continue;
        if (Io.Dir.cwd().access(io, p, .{ .execute = true })) |_| return gpa.dupe(u8, p) catch null else |_| {}
    }
    return null;
}

/// The event data, matching the old SSE schema exactly (the view parses it).
fn updateJson(gpa: Allocator, u: Kernel.Update) Allocator.Error![]u8 {
    return std.fmt.allocPrint(gpa, "{{\"session_id\":{f},\"text\":{f},\"tool_id\":{f},\"tool_name\":{f},\"is_error\":{},\"parent_session_id\":{f},\"parent_tool_id\":{f},\"root_session_id\":{f},\"agent\":{f},\"depth\":{d},\"tokens_in\":{d},\"tokens_out\":{d},\"cost_usd\":{d},\"raw\":{f}}}", .{
        json.fmtString(u.session_id),        json.fmtString(u.text),           json.fmtString(u.tool_id),         json.fmtString(u.tool_name), u.is_error,
        json.fmtString(u.parent_session_id), json.fmtString(u.parent_tool_id), json.fmtString(u.root_session_id), json.fmtString(u.agent),     u.depth,
        u.tokens_in,                         u.tokens_out,                     u.cost_usd,                        json.fmtString(u.raw),
    });
}

/// `"swarms":[…],"queued":[…]` for one session (`sid` = "" lists all).
fn writeSwarms(b: *std.ArrayList(u8), a: Allocator, k: *Kernel, sid: []const u8) Allocator.Error!void {
    try b.appendSlice(a, "\"swarms\":[");
    var n: usize = 0;
    for (k.agents.swarms.items) |e| {
        if (sid.len > 0 and !std.mem.eql(u8, e.parent_sid, sid)) continue;
        if (n > 0) try b.append(a, ',');
        const settled = e.state == .done or e.state == .failed;
        try b.print(a, "{{\"id\":{f},\"request_id\":{f},\"parent_session_id\":{f},\"state\":\"{s}\",\"description\":{f},\"cwd\":{f},\"report\":{f},\"footer\":{f},\"stop_reason\":{f},\"err\":{f},\"stopped\":{},\"delivered\":{},\"tokens_in\":{d},\"tokens_out\":{d},\"cost_usd\":{d}}}", .{
            json.fmtString(e.id),
            json.fmtString(e.request_id),
            json.fmtString(e.parent_sid),
            @tagName(e.state),
            json.fmtString(e.description),
            json.fmtString(e.cwd),
            json.fmtString(if (settled) e.report else ""),
            json.fmtString(if (settled) e.footer else ""),
            json.fmtString(e.stop_reason),
            json.fmtString(e.err),
            e.stopped,
            e.delivered,
            e.tokens_in,
            e.tokens_out,
            e.cost_usd,
        });
        n += 1;
    }
    try b.appendSlice(a, "],\"queued\":[");
    var qn: usize = 0;
    for (k.agents.swarm_requests.items) |q| {
        if (sid.len > 0 and !std.mem.eql(u8, q.parent_sid, sid)) continue;
        if (qn > 0) try b.append(a, ',');
        try b.print(a, "{{\"request_id\":{f},\"parent_session_id\":{f},\"description\":{f}}}", .{
            json.fmtString(q.id),
            json.fmtString(q.parent_sid),
            json.fmtString(q.description),
        });
        qn += 1;
    }
    try b.append(a, ']');
}

test "the local engine can reload its kernel" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(a);
    try env.put("HOME", root);
    try env.put("XDG_CONFIG_HOME", root);
    try env.put("XDG_DATA_HOME", root);
    try env.put("XDG_CACHE_HOME", root);
    try env.put("OI_CONFIG_DIR", root);
    try env.put("OI_OFFLINE", "1");

    var diag: Diagnostic = .{};
    const e = try Engine.create(std.testing.allocator, io, &env, root, "", &diag);
    defer e.deinit();
    try e.reload(&diag);
    try e.reload(&diag);
    try std.testing.expect(e.canReload());
}
