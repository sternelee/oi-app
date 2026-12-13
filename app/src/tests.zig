const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const app_mod = @import("app.zig");
const view = @import("view.zig");
const client_mod = @import("client.zig");
const entry = @import("main.zig");
const settings_state = @import("settings_state.zig");
const settings_view = @import("settings.zig");
const App = app_mod.App;
const parseSwarmCommand = app_mod.parseSwarmCommand;

test "the demo conversation draws" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.settle(0.1);
    try std.testing.expect(a.current.items.items.len > 0);
    try std.testing.expectEqualStrings("s_demo_native", a.current.id);
}

test "the sidebar lists every conversation at a readable size" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var els: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &els);
    var rows: usize = 0;
    for (els.items) |e| {
        if (std.mem.startsWith(u8, e.label, "Native app client with nanoui") or
            std.mem.startsWith(u8, e.label, "Review the swarm integration") or
            std.mem.startsWith(u8, e.label, "Polish the docs site"))
        {
            if (e.rect.h > 20) rows += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 3), rows);
}

test "conversation text can be selected and copied" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.settle(0.1);
    // The demo ends with swarm cards; start at the top of the conversation.
    t.scroll(700, 400, 4000);
    t.settle(0.1);
    var found: ?ui.Rect = null;
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .text => |tx| if (std.mem.indexOf(u8, tx.str, "native client") != null) {
            found = n.rect;
        },
        else => {},
    };
    const r = found orelse return error.TestUnexpectedResult;
    t.drag(r.x + 5, r.y + 20, r.x + 240, r.y + 20);
    t.settle(0.1);
    _ = t.shortcut(.{ .key = 'c', .cmd = true });
    try std.testing.expect(std.mem.indexOf(u8, t.clipboard.items, "native") != null);
}

test "sessions are grouped under their directory" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var els: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &els);
    var dir: ?ui.Rect = null;
    var session: ?ui.Rect = null;
    var website = false;
    for (els.items) |e| {
        if (std.mem.eql(u8, e.label, "app")) dir = e.rect;
        if (std.mem.eql(u8, e.label, "website")) website = true;
        if (std.mem.startsWith(u8, e.label, "Native app client with nanoui")) session = e.rect;
    }
    try std.testing.expect(dir != null);
    try std.testing.expect(session != null);
    try std.testing.expect(website);
    try std.testing.expect(session.?.x > dir.?.x);
}

test "thinking is collapsed with its latest line and opens" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.settle(0.1);
    t.scroll(700, 400, 4000);
    t.settle(0.1);
    var open = true;
    for (a.current.items.items) |item| switch (item) {
        .assistant => |x| {
            open = x.thinking_open;
            break;
        },
        else => {},
    };
    try std.testing.expect(!open);
    try std.testing.expect(t.containsText("The composer should stay out of the way"));
    try t.clickText("Thought");
    t.frame();
    for (a.current.items.items) |item| switch (item) {
        .assistant => |x| {
            open = x.thinking_open;
            break;
        },
        else => {},
    };
    try std.testing.expect(open);
    try std.testing.expect(t.containsText("First check how the kernel is embedded"));
}

test "scrolling the conversation reuses the last scene" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const sa = arena.allocator();
    // A message long enough to overflow the conversation by many screens.
    var buf: std.ArrayList(u8) = .empty;
    for (0..300) |_| {
        try buf.appendSlice(sa, "The quick brown fox jumps over the lazy dog. This is a long paragraph with `code` and **bold** words to shape.\n\n");
    }
    try a.current.items.append(sa, .{ .assistant = .{ .text = buf } });
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    // The live turn is over, so scrolling up only moves the offset.
    t.scroll(700, 400, 40);
    t.scroll(700, 400, 40);
    try std.testing.expect(t.ctx.stats.retained);
}

test "scrolling with thinking open still reuses the last scene" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.settle(0.1);
    for (a.current.items.items) |*item| switch (item.*) {
        .assistant => |*x| {
            x.thinking_open = true;
            break;
        },
        else => {},
    };
    t.settle(0.2);
    t.scroll(700, 400, 40);
    t.scroll(700, 400, 40);
    try std.testing.expect(t.ctx.stats.retained);
}

test "a prompt typed during a turn is queued" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    a.current.id = "s1";
    a.current.loaded = true;
    a.current.running = true;
    a.composer.set("look at the retry loop next");
    a.submit();
    try std.testing.expectEqual(@as(usize, 1), a.queuedCount());
    try std.testing.expectEqualStrings("look at the retry loop next", a.queued.items[0].text);
    try std.testing.expectEqualStrings("", a.composer.text());
}

test "/swarm is a command, not a queued prompt" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    a.current.id = "s1";
    a.current.loaded = true;
    a.current.running = true;
    a.composer.set("/swarm fix the retry loop");
    a.submit();
    // It never becomes a prompt in the queue, also while a turn runs.
    try std.testing.expectEqual(@as(usize, 0), a.queuedCount());
    try std.testing.expectEqualStrings("", a.composer.text());
}

test "swarm subcommands parse as the terminal's do" {
    try std.testing.expect(parseSwarmCommand("/swarmy") == null);
    try std.testing.expect(parseSwarmCommand("swarm fix") == null);
    try std.testing.expect(parseSwarmCommand("/swarm") != null);
    try std.testing.expect(parseSwarmCommand("/swarm status") != null);
    try std.testing.expectEqualStrings("fix the tests", parseSwarmCommand("/swarm fix the tests").?.start);
    try std.testing.expectEqualStrings("all", parseSwarmCommand("/swarm stop").?.stop);
    try std.testing.expectEqualStrings("s_abc", parseSwarmCommand("/swarm stop s_abc").?.stop);
}

test "a swarm typed before a conversation exists waits for it" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    a.creating = true;
    a.composer.set("/swarm review the merge code");
    a.submit();
    try std.testing.expectEqual(@as(usize, 1), a.pending_swarms.items.len);
    try std.testing.expectEqualStrings("/swarm review the merge code", a.pending_swarms.items[0]);
    try std.testing.expectEqual(@as(usize, 0), a.queuedCount());
}

test "several swarms fit beside one another and keep their reports" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    a.applySwarms(
        \\{"swarms":[
        \\{"id":"s_a","request_id":"q_a","state":"done","description":"first task","report":"first report","tokens_in":10,"tokens_out":2,"stop_reason":"end_turn"},
        \\{"id":"s_b","request_id":"q_b","state":"running","description":"second task"}
        \\],"queued":[]}
    );
    try std.testing.expectEqual(@as(usize, 2), a.swarms.len);
    try std.testing.expectEqual(@as(usize, 1), a.activeSwarms());
    try std.testing.expectEqualStrings("first report", a.swarms[0].report);
    try std.testing.expect(a.swarms[0].expanded);
    try std.testing.expect(!a.swarms[1].expanded);
    // A running swarm and a finished one stay in their start order.
    a.applySwarms(
        \\{"swarms":[
        \\{"id":"s_a","request_id":"q_a","state":"done","description":"first task","report":"first report"},
        \\{"id":"s_b","request_id":"q_b","state":"done","description":"second task","report":"second report"}
        \\],"queued":[]}
    );
    try std.testing.expectEqual(@as(usize, 0), a.activeSwarms());
    try std.testing.expectEqualStrings("second report", a.swarms[1].report);
}

test "a queued swarm is shown until it starts" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    a.applySwarms(
        \\{"swarms":[],"queued":[{"request_id":"q_waiting","description":"waiting task"}]}
    );
    try std.testing.expectEqual(@as(usize, 1), a.swarms.len);
    try std.testing.expectEqualStrings("queued", a.swarms[0].state);
    try std.testing.expectEqual(@as(usize, 1), a.activeSwarms());
}

test "swarm cards show every concurrent session and its reply" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    try std.testing.expect(t.containsText("Review the conflict resolver in src/subagent.zig"));
    try std.testing.expect(t.containsText("Add a swarm session view to the native app"));
    try std.testing.expect(t.containsText("The resolver runs one per file"));
    try std.testing.expect(t.containsText("Stop all"));
}

test "a swarm opens as its own read-only conversation and goes back" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    const parent = try std.testing.allocator.dupe(u8, a.current.id);
    defer std.testing.allocator.free(parent);
    try std.testing.expect(a.swarms.len > 0);
    const description = try std.testing.allocator.dupe(u8, a.swarms[0].description);
    defer std.testing.allocator.free(description);
    const child = try std.testing.allocator.dupe(u8, a.swarms[0].id);
    defer std.testing.allocator.free(child);
    a.openSwarm(a.swarms[0]);
    try std.testing.expect(a.viewingSwarm());
    try std.testing.expectEqualStrings(child, a.current.id);
    try std.testing.expectEqualStrings(description, a.currentTitle());
    try std.testing.expect(a.current.items.items.len > 0);
    // Sending into a swarm view is refused; the composer stays untouched.
    a.composer.set("hello");
    a.submit();
    try std.testing.expect(a.error_text.len > 0);
    try std.testing.expectEqual(@as(usize, 0), a.queuedCount());
    a.backToParent();
    try std.testing.expect(!a.viewingSwarm());
    try std.testing.expectEqualStrings(parent, a.current.id);
    try std.testing.expect(a.swarms.len > 0);
}

test "the sidebar keeps the parent selected while a swarm is open" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    const parent = try std.testing.allocator.dupe(u8, a.current.id);
    defer std.testing.allocator.free(parent);
    a.openSwarm(a.swarms[0]);
    try std.testing.expect(a.sessionSelected(parent));
    a.backToParent();
    try std.testing.expect(a.sessionSelected(parent));
}

test "clicking Open switches to the swarm conversation and Back returns" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    try t.clickText("Open");
    t.frame();
    try std.testing.expect(a.viewingSwarm());
    try std.testing.expect(t.containsText("Reading a swarm session"));
    try std.testing.expect(t.containsText("Back to parent"));
    try t.clickText("Back to parent");
    t.frame();
    try std.testing.expect(!a.viewingSwarm());
    try std.testing.expect(t.containsText("Swarms"));
}

test "swarm starts go out at once, without a prompt queue" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    a.current.id = "s1";
    a.current.loaded = true;
    a.current.running = true;
    var client = try client_mod.Client.createTest(std.testing.allocator);
    defer client.deinit();
    a.client = client;

    a.composer.set("/swarm first task");
    a.submit();
    a.composer.set("/swarm second task");
    a.submit();

    // Both are start requests, in order, sent beside the running turn.
    try std.testing.expectEqual(@as(usize, 0), a.queuedCount());
    try std.testing.expectEqual(@as(usize, 2), client.pending.items.len);
    try std.testing.expectEqualStrings("first task", client.pending.items[0].swarm.task);
    try std.testing.expectEqualStrings("second task", client.pending.items[1].swarm.task);
    try std.testing.expectEqualStrings("s1", client.pending.items[0].swarm.sid);
    try std.testing.expectEqual(@as(usize, 2), a.swarm_outbox.items.len);
    try std.testing.expectEqualStrings("", a.composer.text());
}

test "swarm sessions are listed under their parent and open from the sidebar" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var els: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &els);
    var rows: usize = 0;
    var target: ?ui.Rect = null;
    for (els.items) |e| {
        if (!std.mem.eql(u8, e.label, "swarm session")) continue;
        rows += 1;
        if (std.mem.indexOf(u8, e.value, "Review the conflict") != null) target = e.rect;
    }
    try std.testing.expectEqual(@as(usize, 2), rows);
    const r = target orelse return error.TestUnexpectedResult;
    t.click(r.x + 20, r.y + r.h / 2);
    t.frame();
    try std.testing.expect(a.viewingSwarm());
    try std.testing.expectEqualStrings("s_demo_swarm_a", a.current.id);
}

test "a failed startup health check does not raise a toast" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    a.onHealth(.{ .kind = .health, .status = 0 });
    try std.testing.expectEqual(@as(usize, 0), a.error_text.len);
    try std.testing.expectEqual(app_mod.Connection.offline, a.connection);
}

test "the error toast shows its message" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    a.setError("Cannot reach the agent.");
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.frame();
    var found = false;
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .text => |tx| {
            if (std.mem.indexOf(u8, tx.str, "Cannot reach the agent") != null and n.rect.w > 100) found = true;
        },
        else => {},
    };
    try std.testing.expect(found);
}

test "a running turn shows Stop only in the composer, not a send arrow" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    a.current.running = true;
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.frame();
    var arrows: usize = 0;
    var header_stops: usize = 0;
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .icon => |ic| {
            if (std.mem.eql(u8, ic.name, "arrow.up")) arrows += 1;
            if (std.mem.eql(u8, ic.name, "stop.fill") and n.rect.y < 60) header_stops += 1;
        },
        else => {},
    };
    var composer_stops: usize = 0;
    for (t.ctx.a11y_items.items) |item| {
        if (item.role == .button and std.mem.eql(u8, item.label, "Stop")) composer_stops += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), arrows);
    try std.testing.expectEqual(@as(usize, 0), header_stops);
    try std.testing.expectEqual(@as(usize, 1), composer_stops);
}

test "the sidebar toggle widens the conversation" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.settle(0.1);
    try std.testing.expect(a.show_sidebar);
    _ = t.shortcut(.{ .key = '\\', .cmd = true });
    try std.testing.expect(!a.show_sidebar);
    var widest: f32 = 0;
    for (t.ctx.nodes.items) |n| {
        switch (n.content) {
            .text => |tx| {
                if (std.mem.indexOf(u8, tx.str, "native client") != null) widest = @max(widest, n.rect.w);
            },
            else => {},
        }
    }
    // The conversation stays at the web client's readable 48rem column.
    try std.testing.expect(widest > 500 and widest <= 768);
}

/// The on-screen rect of the button labelled `label`, or null.
fn buttonRect(t: *ui.Tester, arena: std.mem.Allocator, label: []const u8) !?ui.Rect {
    var els: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena, &els);
    var found: ?ui.Rect = null;
    for (els.items) |e| {
        if (e.role != .button or !std.mem.eql(u8, e.label, label)) continue;
        // Exactly one: a second would be a button drawn twice.
        try std.testing.expect(found == null);
        found = e.rect;
    }
    return found;
}

test "the sidebar's button is in the sidebar, or leads the header when closed" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    t.settle(0.1);
    try std.testing.expect(a.show_sidebar);

    // Open: "Hide sidebar" is the sidebar's own, at the right end of its head.
    const hide = (try buttonRect(&t, arena.allocator(), "Hide sidebar")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(hide.x > a.sidebar_w / 2 and hide.x + hide.w <= a.sidebar_w);
    try std.testing.expect(hide.y < 58);
    try std.testing.expect((try buttonRect(&t, arena.allocator(), "Show sidebar")) == null);

    t.click(hide.x + hide.w / 2, hide.y + hide.h / 2);
    t.frame();
    try std.testing.expect(!a.show_sidebar);

    // Closed: "Show sidebar" is the first thing in the conversation's header,
    // over where the sidebar opens, and nothing hides it any more.
    const show = (try buttonRect(&t, arena.allocator(), "Show sidebar")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(show.x >= 20 and show.x <= 24);
    try std.testing.expect(show.y >= 12 and show.y + show.h <= 44);
    try std.testing.expect((try buttonRect(&t, arena.allocator(), "Hide sidebar")) == null);

    t.click(show.x + show.w / 2, show.y + show.h / 2);
    t.frame();
    try std.testing.expect(a.show_sidebar);
}

test "the model picker opens and shows the catalog" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    a.show_models = true;
    t.frame();
    try std.testing.expect(a.show_models);
    a.chooseModel("openai/gpt-6.2-sol");
    t.frame();
    try std.testing.expectEqualStrings("openai/gpt-6.2-sol", a.chosen_model);
    try std.testing.expect(!a.show_models);
}

test "the welcome state draws" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    a.current.items.clearRetainingCapacity();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.frame();
}

test "a prompt sent while the session starts is kept" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    a.creating = true;
    a.composer.set("hello");
    a.submit();
    try std.testing.expectEqualStrings("hello", a.pending_text);
    try std.testing.expectEqualStrings("", a.composer.text());
}

test "slash opens, filters and inserts a command" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    a.composer_focused = true;
    a.composer.set("/re");
    try std.testing.expect(a.slashOpen());
    try std.testing.expectEqualStrings("re", a.slashQuery());
    try std.testing.expectEqual(@as(usize, 1), a.slashCount());
    a.chooseSlash();
    try std.testing.expectEqualStrings("/review ", a.composer.text());
    try std.testing.expect(!a.slashOpen());
    a.composer.set("/compact focus");
    try std.testing.expect(!a.slashOpen());
}

test "the model filter matches names, providers and ids" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    try std.testing.expect(a.modelMatches(a.models[0]));
    a.model_search.set("gpt");
    try std.testing.expect(!a.modelMatches(a.models[0]));
    try std.testing.expect(a.modelMatches(a.models[2]));
    try std.testing.expectEqual(@as(usize, 1), a.modelCount());
    a.model_search.set("openai");
    try std.testing.expect(a.modelMatches(a.models[2]));
    a.model_search.set("gemini");
    try std.testing.expect(a.modelMatches(a.models[3]));
}

test "a filter matches titles without case" {
    try std.testing.expect(contains("Native app client", "native"));
    try std.testing.expect(!contains("Native app client", "swarm"));
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

test "a new session shows the home hero before its first prompt" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    var client = try client_mod.Client.createTest(std.testing.allocator);
    defer client.deinit();
    a.client = client;

    a.startDraft("/tmp/project-a");
    try std.testing.expect(a.drafting);
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.frame();
    try std.testing.expect(t.containsText("What should we build in "));
    try std.testing.expectEqual(@as(usize, 0), client.pending.items.len);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // Only the hero's centered composer is drawn, never a second one at
    // the bottom.
    var els: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &els);
    var fields: usize = 0;
    for (els.items) |e| if (e.role == .text_field) {
        fields += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), fields);
}

test "the home project picker opens below the project button" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    a.drafting = true;
    a.show_project_menu = true;
    a.project_query.set("");
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.frame();
    // First frame records the trigger's rect; build once more with it.
    t.frame();
    try std.testing.expect(a.project_btn_rect.y > 100);
    const r = t.findText("Add project…") orelse return error.TestUnexpectedResult;
    try std.testing.expect(r.y >= a.project_btn_rect.y + a.project_btn_rect.h);
}

test "mentions name project files relatively and quote spaces" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    a.home_dir = "/Users/me";
    try std.testing.expectEqualStrings("@src/main.zig", a.mentionFor("/tmp/oi-app-demo/src/main.zig"));
    try std.testing.expectEqualStrings("@\"docs/my file.md\"", a.mentionFor("/tmp/oi-app-demo/docs/my file.md"));
    try std.testing.expectEqualStrings("@~/notes.txt", a.mentionFor("/Users/me/notes.txt"));

    a.composer.set("look at");
    a.composer_caret = a.composer.text().len;
    a.mention("/tmp/oi-app-demo/src/main.zig");
    try std.testing.expectEqualStrings("look at @src/main.zig ", a.composer.text());
}

test "approvals draw inline above the composer" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    a.permissions = try a.app_arena.allocator().alloc(app_mod.Permission, 1);
    a.permissions[0] = .{
        .id = "p1",
        .session_id = "s_demo_native",
        .root_id = "s_demo_native",
        .agent = "oi",
        .tool = "bash",
        .summary = "run git status",
        .command = "git status --short",
        .diff = "",
        .rules = &.{"bash:git status"},
    };
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.settle(0.1);
    try std.testing.expect(t.containsText("run git status"));
    try std.testing.expect(t.containsText("Reject"));
    try std.testing.expect(t.containsText("Always allow"));
    try std.testing.expect(t.containsText("Allow"));
    // The conversation above is still drawn, not covered by a modal.
    try std.testing.expect(t.containsText("The app is ready to run."));
}

test "projects fold away in the sidebar" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.settle(0.1);
    try std.testing.expect(t.containsText("Polish the docs site"));
    a.setProjectOpen("/tmp/oi-app-demo/website", false);
    t.frame();
    try std.testing.expect(a.projectCollapsed("/tmp/oi-app-demo/website"));
    try std.testing.expect(!t.containsText("Polish the docs site"));
    a.setProjectOpen("/tmp/oi-app-demo/website", true);
    t.frame();
    try std.testing.expect(t.containsText("Polish the docs site"));
}

test "tool inputs and compact token counts match the web client" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(),
        \\{"path":"src/a.zig","old_string":"foo","new_string":"bar"}
    , .{});
    defer parsed.deinit();
    const inp = app_mod.toolInput(arena.allocator(), "edit", parsed.value);
    try std.testing.expect(inp.diff);
    try std.testing.expectEqualStrings("src/a.zig", inp.label);
    try std.testing.expectEqualStrings("-foo\n+bar", inp.text);

    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("843", app_mod.compactNumber(&buf, 843));
    try std.testing.expectEqualStrings("1.2k", app_mod.compactNumber(&buf, 1234));
    try std.testing.expectEqualStrings("18k", app_mod.compactNumber(&buf, 18432));
}

test "session menu items stack vertically" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    a.session_menu = true;
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.settle(0.1);
    const export_r = t.findText("Export checkpoint") orelse return error.TestUnexpectedResult;
    const reload_r = t.findText("Reload") orelse return error.TestUnexpectedResult;
    try std.testing.expect(reload_r.y > export_r.y + export_r.h - 1);
    try std.testing.expect(@abs(export_r.x - reload_r.x) <= 1.5);
}

test "model picker stays bounded and rows keep their height on hover" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // Many providers must not stretch the popup past its 400pt cap.
    const extra = try a.app_arena.allocator().alloc(app_mod.ModelInfo, 20);
    for (extra, 0..) |*m, i| {
        const pid = try std.fmt.allocPrint(a.app_arena.allocator(), "p{d}", .{i});
        m.* = .{ .id = "m_x", .name = "Model", .provider = pid, .provider_id = pid, .connected = true };
    }
    a.models = extra;
    a.show_models = true;
    a.model_tab = .{ .provider = "p0" };

    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.settle(0.1);
    var els: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &els);
    var row_rect: ?ui.Rect = null;
    for (els.items) |e| {
        if (e.role == .button and std.mem.eql(u8, e.value, "m_x")) {
            row_rect = e.rect;
            break;
        }
    }
    const before = row_rect orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f32, 33), before.h);
    t.moveTo(before.x + before.w / 2, before.y + before.h / 2);
    t.frame();
    var els2: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &els2);
    var after: ?ui.Rect = null;
    for (els2.items) |e| {
        if (e.role == .button and std.mem.eql(u8, e.value, "m_x")) {
            after = e.rect;
            break;
        }
    }
    try std.testing.expectEqual(before.h, after.?.h);
}

test "composer hint sits below the card, not inside it" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    t.settle(0.1);
    try std.testing.expect(a.composer_y > 0);
    const hint = t.findText("Enter to send · Shift+Enter for a new line · @path or the clip attaches a file · paste an image") orelse return error.TestUnexpectedResult;
    // The card's top is composer_y; its height is well under 120pt, so the
    // hint must start below composer_y + 60 (never tucked inside the box).
    try std.testing.expect(hint.y > a.composer_y + 70);
    try std.testing.expect(hint.y + hint.h <= 800);
}

test "switching sessions drops staged attachments" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", false);
    defer a.deinit();
    var client = try client_mod.Client.createTest(std.testing.allocator);
    defer client.deinit();
    a.client = client;
    a.current.id = "s1";
    a.current.loaded = true;
    a.attachImageBytes("a.png", "image/png", "png");
    try std.testing.expectEqual(@as(usize, 1), a.attachments.items.len);

    a.startDraft("/tmp/other");
    try std.testing.expectEqual(@as(usize, 0), a.attachments.items.len);

    a.attachImageBytes("b.png", "image/png", "png");
    a.sessions = try a.sessions_arena.allocator().dupe(app_mod.SessionInfo, &.{
        .{ .id = "s2", .title = "Other", .cwd = "/tmp" },
    });
    a.selectSession("s2");
    try std.testing.expectEqual(@as(usize, 0), a.attachments.items.len);
}

test {
    _ = @import("client.zig");
    _ = @import("jsonx.zig");
    _ = @import("app.zig");
    _ = @import("markdown.zig");
}

test "provider form inputs share one width and stay inside the card" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    a.settings_open = true;
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 1400, .scale = 1 });
    defer t.deinit();
    t.settle(0.1);
    // The bordered single-line inputs, top to bottom: the default model's,
    // then the new provider form's two columns of three.
    var rects: [7]ui.Rect = undefined;
    var n_found: usize = 0;
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .none => {
            if (n.style.border != null and n.rect.h > 25 and n.rect.h < 36 and n.rect.w > 300) {
                if (n_found < 7) {
                    rects[n_found] = n.rect;
                    n_found += 1;
                }
            }
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 7), n_found);
    const form = rects[1..7];
    for (form, 0..) |r, i| {
        const column: ui.Rect = if (i % 2 == 0) form[0] else form[1];
        try std.testing.expectApproxEqAbs(column.x, r.x, 0.5);
        try std.testing.expectApproxEqAbs(form[0].w, r.w, 0.5);
        // Rows: left and right on one line.
        try std.testing.expectApproxEqAbs(form[i ^ 1].y, r.y, 0.5);
    }
    // No side rail: the form starts at the window's left, inside its padding.
    try std.testing.expect(form[0].x < 60);
    try std.testing.expectApproxEqAbs(form[0].x + form[0].w + 12, form[1].x, 0.5);
}

test "settings shows its pages as tabs across the top, with no side rail" {
    const a = try App.init(std.testing.allocator, undefined, "/tmp/oi-app-demo", "dev", true);
    defer a.deinit();
    a.settings_open = true;
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(a, view.view), .{ .width = 1180, .height = 800, .scale = 1 });
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    t.settle(0.1);

    // Three tabs on one line near the top, taking little of the width.
    var tabs: [3]ui.Rect = undefined;
    var names: [3][]const u8 = undefined;
    var n_tabs: usize = 0;
    var selected: usize = 0;
    var dones: usize = 0;
    for (t.ctx.a11y_items.items) |item| {
        if (item.role == .tab) {
            if (n_tabs < 3) {
                tabs[n_tabs] = t.ctx.nodes.items[item.node_index].rect;
                names[n_tabs] = try arena.allocator().dupe(u8, item.label);
            }
            n_tabs += 1;
            if (item.selected) selected += 1;
        }
        if (item.role == .button and std.mem.eql(u8, item.label, "Done")) dones += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), n_tabs);
    try std.testing.expectEqual(@as(usize, 1), selected);
    try std.testing.expectEqual(@as(usize, 1), dones);
    try std.testing.expectEqualStrings("Providers", names[0]);
    try std.testing.expectEqualStrings("MCP", names[1]);
    try std.testing.expectEqualStrings("Plugins", names[2]);
    for (tabs) |r| {
        try std.testing.expect(r.y >= 56 and r.y + r.h <= 97);
        try std.testing.expectApproxEqAbs(tabs[0].y, r.y, 0.5);
    }
    try std.testing.expect(tabs[0].x >= 24 and tabs[0].x <= 28);
    try std.testing.expect(tabs[2].x + tabs[2].w < 300);
    // They get a finger's room.
    for (tabs) |r| try std.testing.expect(r.h >= 40 and r.w >= 44);

    // One is the page shown; the others are a tap away.
    try std.testing.expect(t.containsText("Provider id"));
    try std.testing.expect(!t.containsText("plugins directory"));
    const mcp = tabs[1];
    t.click(mcp.x + mcp.w / 2, mcp.y + mcp.h / 2);
    t.frame();
    try std.testing.expectEqual(settings_state.Tab.mcp, a.settings.tab);
    try std.testing.expect(!t.containsText("Provider id"));
    try std.testing.expect(t.containsText("Command"));
    const plugins = tabs[2];
    t.click(plugins.x + plugins.w / 2, plugins.y + plugins.h / 2);
    t.frame();
    try std.testing.expectEqual(settings_state.Tab.plugins, a.settings.tab);
    try std.testing.expect(t.containsText("plugins directory"));
}

test "without a home directory the app keeps its settings in its own folder" {
    // Android starts an app with no `$HOME`: the app's own folder stands in.
    const io = std.Io.Threaded.global_single_threaded.io();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    try entry.ensureHome(&env, "");
    try std.testing.expect(env.get("HOME") == null);

    try entry.ensureHome(&env, "/data/user/0/dev.oi.app");
    try std.testing.expectEqualStrings("/data/user/0/dev.oi.app", env.get("HOME").?);
    const dir = try entry.configDirPath(io, &env, a, "");
    try std.testing.expect(std.mem.startsWith(u8, dir, "/data/user/0/dev.oi.app/"));
    try std.testing.expect(std.mem.endsWith(u8, dir, "/oi-app"));

    // A home the system set (a desktop's, an iOS sandbox container) is kept.
    env.put("HOME", "/var/mobile/Containers/Data/Application/aa") catch unreachable;
    try entry.ensureHome(&env, "/data/user/0/dev.oi.app");
    try std.testing.expectEqualStrings("/var/mobile/Containers/Data/Application/aa", env.get("HOME").?);
    // So is one the app was started with explicitly.
    try entry.ensureHome(&env, "");
    try std.testing.expectEqualStrings("/var/mobile/Containers/Data/Application/aa", env.get("HOME").?);

    // The kernel's secret store reads the process's environment, not this
    // map: what the app sets reaches that too.
    const name = "OI_TEST_EXPORTED_DIR";
    const before: ?[]const u8 = if (std.c.getenv(name)) |v| std.mem.span(v) else null;
    entry.exportEnv(a, name, "/data/user/0/dev.oi.app");
    const after = std.c.getenv(name) orelse @as([*:0]const u8, "");
    try std.testing.expectEqualStrings("/data/user/0/dev.oi.app", std.mem.span(after));
    // Put back what was there, so other tests see nothing of this one.
    if (before) |v| entry.exportEnv(a, name, v);
}

test "a phone has no plugins page and adds MCP servers over HTTP only" {
    try std.testing.expect(!settings_view.pageShown(true, .plugins));
    try std.testing.expect(settings_view.pageShown(true, .providers));
    try std.testing.expect(settings_view.pageShown(true, .mcp));
    try std.testing.expect(settings_view.pageShown(false, .plugins));
    try std.testing.expect(!settings_view.stdioOffered(true));
    try std.testing.expect(settings_view.stdioOffered(false));
    // Its forms keep one field a line, and name no environment variable.
    try std.testing.expect(!settings_view.sideBySide(true));
    try std.testing.expect(settings_view.sideBySide(false));
    // Whatever the platform, the two agree on what the form starts as.
    const starts_http = !settings_view.stdioOffered(app_mod.mobile);
    const st: settings_state.State = .{};
    try std.testing.expectEqual(starts_http, st.mcp_http);
}
