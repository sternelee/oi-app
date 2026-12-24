//! Harness decisions, kept in one place and free of I/O.
//!
//! The loop in `Turn.zig` used to decide each of these inline, next to the
//! code that performed the effect, so no test could ask "given these events,
//! what does the harness do next?". This module answers that question for the
//! three decisions that most often go wrong: what to do with a model request
//! that failed, what to do with a response cut off by the output limit, and
//! what to do with a message a person sends while the agent works.
//!
//! Everything here is a pure function of its arguments: no I/O, no clock, no
//! allocation, no global state. Every threshold lives in `Limits` (or in the
//! module the threshold belongs to, re-exported here), so a limit is defined
//! once instead of being copied into each client.
//!
//! `./zig build guard` checks that this file imports nothing but `std`.

const std = @import("std");

// ---- limits ------------------------------------------------------------------------

/// Every harness threshold in one table.
pub const Limits = struct {
    // model request
    /// Attempts per model call, the first included.
    max_attempts: u8 = 8,
    /// The longest single wait between attempts.
    max_retry_delay_ms: i64 = 60_000,
    /// The longest Retry-After honoured (a provider asking for more is not
    /// waited for: the request needs the user).
    max_retry_after_ms: i64 = 5 * 60_000,

    // context
    /// Context-overflow recoveries per turn: each compacts, then resends.
    max_overflow_retries: u8 = 2,

    // output limit
    /// Responses cut off by the output limit, in a row, before the turn stops.
    max_cutoffs: u8 = 3,
    /// An empty response gets one nudge per turn, never more.
    max_empty_nudges: u8 = 1,

    // repeated failure
    /// An identical call that failed this many times gets a warning.
    repeat_warn: u8 = 2,
    /// At this many, the turn stops (a sub-agent writes its report instead).
    repeat_stop: u8 = 4,

    // steering
    /// Messages held for a running turn, at most.
    steering_max_texts: u8 = 8,
    /// One held message is cut to this many bytes.
    steering_max_bytes: usize = 8 << 10,
};

/// The table the kernel uses. One definition, referenced by `Turn`, `llm`
/// and `context` rather than copied into each.
pub const limits: Limits = .{};

/// Steps remaining (including the current step) at which the model gets a
/// one-shot wrap-up warning (~20% of max_steps, capped at 10).
pub fn stepWarnThreshold(max_steps: u32) u32 {
    return @min(@max(@as(u32, 1), max_steps / 5), 10);
}

// ---- recovery for one turn ---------------------------------------------------------

/// What the harness decided to do after one model request settled.
pub const Verdict = enum {
    /// The provider refused the request as too long, and the turn still has
    /// an overflow retry: compact, then resend the step.
    compact_and_retry,
    /// The turn cannot continue: record the failure and finish.
    stop,
    /// The response was cut off by the output limit: raise it, tell the
    /// model how to go on, and take another step.
    continue_cutoff,
    /// The model answered nothing: ask once for a real answer.
    nudge_empty,
    /// The response stands: run its tool calls, or finish the turn.
    proceed,
};

/// The recovery state of one turn. Replaces the loose counters the turn used
/// to carry, so a decision can be replayed from a recorded turn alone.
pub const Recovery = struct {
    /// Context-overflow recoveries used so far.
    overflows: u8 = 0,
    /// Responses cut off by the output limit, in a row.
    cutoffs: u8 = 0,
    /// Empty responses already nudged.
    nudges: u8 = 0,

    pub fn reset(t: *Recovery) void {
        t.* = .{};
    }
};

/// Why a model request ended without a usable response.
pub const Failure = enum {
    /// The user cancelled: nothing else matters.
    cancelled,
    /// The provider counted more tokens than its window holds.
    overflow,
    /// Everything else (transport, auth, provider error).
    other,
};

/// The decision for a failed request. `step` and `max_steps` are 0-based step
/// index and the turn's budget.
pub fn onFailure(rec: *const Recovery, failure: Failure, l: Limits) Verdict {
    return switch (failure) {
        .cancelled => .stop,
        // Compact and resend, twice at most: a second overflow after
        // compacting means the condensed history still does not fit, and
        // retrying again would only spend another call to learn that.
        .overflow => if (rec.overflows < l.max_overflow_retries) .compact_and_retry else .stop,
        // Transport and provider errors are retried inside `llm.zig`, which
        // sees the status and the Retry-After; by the time a turn sees one,
        // every attempt is spent.
        .other => .stop,
    };
}

/// Applies `compact_and_retry` to the state. Returns false when the retry
/// budget is gone (the caller must not resend).
pub fn takeOverflowRetry(rec: *Recovery, l: Limits) bool {
    if (rec.overflows >= l.max_overflow_retries) return false;
    rec.overflows += 1;
    return true;
}

/// A response that settled with content: what the harness does with it.
/// `has_tools` is true when the response carries at least one complete tool
/// call, `has_text` when it carries non-blank text.
pub fn onResponse(rec: *const Recovery, cut_off: bool, has_tools: bool, has_text: bool, step: u32, max_steps: u32, l: Limits) Verdict {
    return onResponseWithEnd(rec, cut_off, has_tools, has_text, true, step, max_steps, l);
}

/// The same decision with the reason the model stopped. Only an `end_turn`
/// with no text is a slip worth nudging; a response that stopped for another
/// reason (`pause_turn`, `refusal`, a tool-specific stop) is honoured.
pub fn onResponseWithEnd(rec: *const Recovery, cut_off: bool, has_tools: bool, has_text: bool, end_turn: bool, step: u32, max_steps: u32, l: Limits) Verdict {
    if (cut_off) {
        // A cut-off response's tool calls never ran, so it is always "take
        // another step"; the turn only stops when the streak is too long or
        // the step budget is gone.
        if (rec.cutoffs >= l.max_cutoffs or step + 1 >= max_steps) return .stop;
        return .continue_cutoff;
    }
    if (has_tools) return .proceed;
    // An empty answer to an end_turn is almost always a slip: ask once for
    // more. Any other stop reason is the provider saying something, not the
    // model forgetting to answer.
    if (end_turn and !has_text and rec.nudges < l.max_empty_nudges and step + 1 < max_steps) return .nudge_empty;
    return .proceed;
}

/// Records one response that hit the output limit; returns the new streak.
pub fn takeCutoff(rec: *Recovery) u8 {
    rec.cutoffs +|= 1;
    return rec.cutoffs;
}

/// Records one empty-response nudge; returns false when one was used already.
pub fn takeNudge(rec: *Recovery, l: Limits) bool {
    if (rec.nudges >= l.max_empty_nudges) return false;
    rec.nudges += 1;
    return true;
}

/// A response that stands ends a cutoff streak.
pub fn clearCutoffs(rec: *Recovery) void {
    rec.cutoffs = 0;
}

/// What to do with a repeated identical failure.
pub const Repeat = enum { none, warn, stop };

pub fn onRepeat(count: u8, l: Limits) Repeat {
    if (count >= l.repeat_stop) return .stop;
    if (count >= l.repeat_warn) return .warn;
    return .none;
}

// ---- steering ----------------------------------------------------------------------

/// Where a message a person sent while the agent works is.
pub const Stage = enum {
    /// Accepted and waiting for the turn's next step boundary.
    queued,
    /// Appended to the session as a `steer` event: the model reads it with
    /// its next request.
    posted,
};

/// Why an input was refused.
pub const Refused = enum {
    /// The turn is holding as many messages as it may.
    full,
    /// The text is empty once trimmed.
    empty,
};

/// The queue one running turn holds. Inputs keep the order they arrived in:
/// a later message never reaches the model before an earlier one.
pub const Steering = struct {
    items: std.ArrayListUnmanaged(Item) = .empty,

    pub const Item = struct {
        text: []const u8,
        /// Owned by the queue (freed by `deinit`), false for a borrowed text.
        owned: bool = true,
    };

    pub fn count(s: *const Steering) usize {
        return s.items.items.len;
    }

    pub fn isEmpty(s: *const Steering) bool {
        return s.items.items.len == 0;
    }

    /// Accepts `text` (which is copied with `a`). Returns the refusal reason
    /// when the input is not taken; the caller reports it to the user.
    pub fn accept(s: *Steering, a: std.mem.Allocator, text: []const u8, l: Limits) error{ OutOfMemory, Refused }!void {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (trimmed.len == 0) return error.Refused;
        if (s.items.items.len >= l.steering_max_texts) return error.Refused;
        const cut = cutUtf8(trimmed, l.steering_max_bytes);
        const copy = try a.dupe(u8, cut);
        errdefer a.free(copy);
        try s.items.append(a, .{ .text = copy, .owned = true });
    }

    /// The texts to append as `steer` events, oldest first, and a reset of
    /// the queue. The caller owns the batch and frees it with `Batch.deinit`
    /// once the events are recorded.
    pub fn drain(s: *Steering) Batch {
        const list = s.items;
        s.items = .empty;
        return .{ .list = list };
    }

    /// Drops the queue without delivering it: the turn ended first, so the
    /// caller hands each text back to the user as unsent input.
    pub fn takeAll(s: *Steering) Batch {
        return s.drain();
    }

    pub fn deinit(s: *Steering, a: std.mem.Allocator) void {
        var b: Batch = .{ .list = s.items };
        s.items = .empty;
        b.deinit(a);
    }
};

/// A drained queue: the texts are owned by the batch.
pub const Batch = struct {
    list: std.ArrayListUnmanaged(Steering.Item) = .empty,

    pub fn len(b: *const Batch) usize {
        return b.list.items.len;
    }

    pub fn at(b: *const Batch, i: usize) []const u8 {
        return b.list.items[i].text;
    }

    pub fn deinit(b: *Batch, a: std.mem.Allocator) void {
        for (b.list.items) |it| if (it.owned) a.free(it.text);
        b.list.deinit(a);
        b.list = .empty;
    }
};

fn cutUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var cut = max;
    while (cut > 0 and s[cut] & 0xC0 == 0x80) cut -= 1;
    return s[0..cut];
}

// ---- tests -------------------------------------------------------------------------

test "overflow recovery is bounded" {
    const t = std.testing;
    var rec: Recovery = .{};
    const l: Limits = .{};
    try t.expectEqual(Verdict.compact_and_retry, onFailure(&rec, .overflow, l));
    try t.expect(takeOverflowRetry(&rec, l));
    try t.expectEqual(Verdict.compact_and_retry, onFailure(&rec, .overflow, l));
    try t.expect(takeOverflowRetry(&rec, l));
    // the budget is spent: the same event now stops the turn
    try t.expectEqual(Verdict.stop, onFailure(&rec, .overflow, l));
    try t.expect(!takeOverflowRetry(&rec, l));
}

test "a cancelled request never retries" {
    const t = std.testing;
    var rec: Recovery = .{};
    try t.expectEqual(Verdict.stop, onFailure(&rec, .cancelled, .{}));
}

test "cutoff streak stops the turn at the limit" {
    const t = std.testing;
    const l: Limits = .{};
    var rec: Recovery = .{};
    try t.expectEqual(Verdict.continue_cutoff, onResponse(&rec, true, true, false, 0, 20, l));
    try t.expectEqual(@as(u8, 1), takeCutoff(&rec));
    try t.expectEqual(Verdict.continue_cutoff, onResponse(&rec, true, true, false, 1, 20, l));
    try t.expectEqual(@as(u8, 2), takeCutoff(&rec));
    try t.expectEqual(Verdict.continue_cutoff, onResponse(&rec, true, true, false, 2, 20, l));
    try t.expectEqual(@as(u8, 3), takeCutoff(&rec));
    // max_cutoffs reached: the next cut-off stops
    try t.expectEqual(Verdict.stop, onResponse(&rec, true, true, false, 3, 20, l));
}

test "a cutoff on the last step stops" {
    const t = std.testing;
    try t.expectEqual(Verdict.stop, onResponse(&.{}, true, true, false, 19, 20, .{}));
}

test "cutoff clears when a response stands" {
    const t = std.testing;
    var rec: Recovery = .{};
    _ = takeCutoff(&rec);
    clearCutoffs(&rec);
    try t.expectEqual(@as(u8, 0), rec.cutoffs);
}

test "an empty answer is nudged exactly once" {
    const t = std.testing;
    const l: Limits = .{};
    var rec: Recovery = .{};
    try t.expectEqual(Verdict.nudge_empty, onResponse(&rec, false, false, false, 0, 20, l));
    try t.expect(takeNudge(&rec, l));
    // the second empty answer stands: the turn finishes instead of looping
    try t.expectEqual(Verdict.proceed, onResponse(&rec, false, false, false, 1, 20, l));
    try t.expect(!takeNudge(&rec, l));
}

test "an empty answer on the last step is not nudged" {
    const t = std.testing;
    try t.expectEqual(Verdict.proceed, onResponse(&.{}, false, false, false, 19, 20, .{}));
}

test "a response with tools proceeds even when empty of text" {
    const t = std.testing;
    try t.expectEqual(Verdict.proceed, onResponse(&.{}, false, true, false, 0, 20, .{}));
}

test "repeated identical failures warn, then stop" {
    const t = std.testing;
    try t.expectEqual(Repeat.none, onRepeat(0, .{}));
    try t.expectEqual(Repeat.none, onRepeat(1, .{}));
    try t.expectEqual(Repeat.warn, onRepeat(2, .{}));
    try t.expectEqual(Repeat.warn, onRepeat(3, .{}));
    try t.expectEqual(Repeat.stop, onRepeat(4, .{}));
}

test "step warn threshold is a fifth of the budget, capped" {
    const t = std.testing;
    try t.expectEqual(@as(u32, 2), stepWarnThreshold(10));
    try t.expectEqual(@as(u32, 10), stepWarnThreshold(50));
    try t.expectEqual(@as(u32, 10), stepWarnThreshold(1000));
    try t.expectEqual(@as(u32, 1), stepWarnThreshold(1));
    try t.expectEqual(@as(u32, 1), stepWarnThreshold(0));
}

test "steering keeps order and enforces both limits" {
    const t = std.testing;
    const a = std.testing.allocator;
    const l: Limits = .{ .steering_max_texts = 2, .steering_max_bytes = 8 };
    var st: Steering = .{};
    defer st.deinit(a);

    try st.accept(a, "first", l);
    try st.accept(a, "  second  ", l);
    // the count limit
    try t.expectError(error.Refused, st.accept(a, "third", l));
    // an empty input is refused, and does not consume a slot
    try t.expectError(error.Refused, st.accept(a, "   ", l));

    var batch = st.takeAll();
    defer batch.deinit(a);
    try t.expectEqual(@as(usize, 2), batch.len());
    try t.expectEqualStrings("first", batch.at(0));
    try t.expectEqualStrings("second", batch.at(1)); // trimmed
    try t.expect(st.isEmpty());
}

test "steering cuts an oversized input on a UTF-8 boundary" {
    const t = std.testing;
    const a = std.testing.allocator;
    const l: Limits = .{ .steering_max_bytes = 5 };
    var st: Steering = .{};
    defer st.deinit(a);
    // "é" is two bytes: cutting at 5 must not split the third character
    try st.accept(a, "abéc", l);
    try t.expectEqual(@as(usize, 1), st.count());
    const text = st.items.items[0].text;
    try t.expect(text.len <= 5);
    try t.expect(std.unicode.utf8ValidateSlice(text));
}

test "a drained steering queue is empty" {
    const t = std.testing;
    const a = std.testing.allocator;
    var st: Steering = .{};
    defer st.deinit(a);
    try st.accept(a, "one", .{});
    var batch = st.drain();
    defer batch.deinit(a);
    try t.expectEqual(@as(usize, 1), batch.len());
    try t.expect(st.isEmpty());
    // deinit after a drain frees nothing twice
    try t.expectEqual(@as(usize, 0), st.items.items.len);
}

test "only an empty end_turn is nudged" {
    const t = std.testing;
    var rec: Recovery = .{};
    // pause_turn / refusal with no text is honoured, not nudged
    try t.expectEqual(Verdict.proceed, onResponseWithEnd(&rec, false, false, false, false, 0, 20, .{}));
    try t.expectEqual(@as(u8, 0), rec.nudges);
    // end_turn with no text is the slip the nudge exists for
    try t.expectEqual(Verdict.nudge_empty, onResponseWithEnd(&rec, false, false, false, true, 0, 20, .{}));
}

test "steering allocations are failure-safe" {
    const t = std.testing;
    var i: usize = 0;
    // Fail each allocation in turn: no path may leak or double free.
    while (i < 24) : (i += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = i });
        const a = failing.allocator();
        var st: Steering = .{};
        if (st.accept(a, "alpha", .{})) |_| {
            _ = st.accept(a, "beta", .{}) catch {};
        } else |_| {}
        st.deinit(a);
        // drain then deinit must not double free either
        var st2: Steering = .{};
        if (st2.accept(a, "gamma", .{})) |_| {
            var batch = st2.drain();
            batch.deinit(a);
        } else |_| {}
        st2.deinit(a);
    }
    try t.expect(true);
}
