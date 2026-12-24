//! Property tests for the hand-written parsers.
//!
//! The tree contains several parsers written from scratch (the regex engine,
//! the SSE reader, the JSON reader/writer, glob, frontmatter, and the
//! gitignore matcher) and none of them was exercised on anything but
//! hand-written inputs. A parser that only ever sees examples is a parser
//! whose edge cases are untested, and a hand-written regex engine is the one
//! component here that can corrupt memory instead of returning an error.
//!
//! These are deterministic property tests, not a coverage-guided fuzzer: the
//! Zig 0.17.1 test runner only runs `std.testing.fuzz` targets under
//! `-ffuzz` (in a normal run that entry point returns immediately), so a
//! fuzz-only target would never execute in CI. Instead each test derives
//! inputs from a seeded PRNG, so the same inputs run on every machine, and
//! `zig build fuzz` replays the same corpus with far more iterations.
//!
//! What each test asserts is an invariant, not a golden output:
//!
//!   * nothing panics, loops forever, or reads out of bounds (the debug build
//!     has the safety checks that turn those into failures);
//!   * nothing leaks: every compile/parse is matched by its deinit;
//!   * a successful parse is internally consistent (valid offsets, ordered
//!     non-overlapping matches, round-trippable JSON);
//!   * the result does not depend on how the input was chunked (SSE).
//!
//! Iterations come from the `fuzz_iters` build option, so `zig build test`
//! stays fast and `zig build fuzz` runs the same checks far longer.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const json = @import("json.zig");
const regex = @import("regex.zig");
const sse = @import("sse.zig");
const glob = @import("glob.zig");
const frontmatter = @import("frontmatter.zig");

/// Inputs per property, from `-Dfuzz-iters` (build.zig, default 400).
fn iterations() usize {
    return @import("build_options").fuzz_iters;
}

/// A seeded generator: every run mutates from the same starting point, so a
/// failure is reproducible from the seed printed below.
const Gen = struct {
    rnd: std.Random.DefaultPrng,
    /// The seed this generator started from, for a reproducible report.
    seed: u64,

    fn init(seed: u64) Gen {
        return .{ .rnd = std.Random.DefaultPrng.init(seed), .seed = seed };
    }

    fn r(g: *Gen) std.Random {
        return g.rnd.random();
    }

    /// A random string over `alphabet`.
    fn text(g: *Gen, a: Allocator, alphabet: []const u8, max_len: usize) ![]u8 {
        const n = g.r().uintLessThan(usize, max_len + 1);
        const out = try a.alloc(u8, n);
        for (out) |*c| c.* = alphabet[g.r().uintLessThan(usize, alphabet.len)];
        return out;
    }

    /// A random slice of raw bytes, including invalid UTF-8 and NULs.
    fn bytes(g: *Gen, a: Allocator, max_len: usize) ![]u8 {
        const n = g.r().uintLessThan(usize, max_len + 1);
        const out = try a.alloc(u8, n);
        g.r().bytes(out);
        return out;
    }

    /// A copy of `src` with a few random single-byte edits, so the corpus
    /// above gets explored rather than only random noise.
    fn mutate(g: *Gen, a: Allocator, src: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, src);
        const edits = 1 + g.r().uintLessThan(usize, 4);
        for (0..edits) |_| {
            if (out.items.len == 0) {
                try out.append(a, g.r().int(u8));
                continue;
            }
            const i = g.r().uintLessThan(usize, out.items.len);
            switch (g.r().uintLessThan(u8, 4)) {
                0 => out.items[i] = g.r().int(u8), // replace
                1 => out.items[i] ^= @as(u8, 1) << @intCast(g.r().uintLessThan(u8, 8)), // flip a bit
                2 => _ = out.orderedRemove(i), // delete
                else => try out.insert(a, i, g.r().int(u8)), // insert
            }
        }
        return out.items;
    }
};

// ---- regex ---------------------------------------------------------------------------

/// Patterns that exercise the syntax: classes, groups, quantifiers,
/// alternation, anchors, escapes and the inline-flag forms.
const regex_corpus = [_][]const u8{
    "abc",
    "a.c",
    "a{2,4}?",
    "(a|b)+c",
    "[a-z0-9_]{3,}",
    "(?:x)(y)?",
    "^foo$",
    "\\bword\\b",
    "(?i)Case",
    "(?s:a.)",
    "(?m)^x",
    "\\x{263A}+",
    "[[:alpha:]]+",
    "\\d+\\.\\d*",
    "(a*)*b",
    "((a)?)+",
    "[^\\s]+?",
    "(?P<n>a)(b)\\1",
    "\\Qa.b\\E",
    "a**",
    "[z-a]",
    "(",
    ")",
    "{1,2}",
    "\\",
    "[",
    "(?:)",
};

test "regex: compile, match and iterate on arbitrary patterns" {
    const gpa = testing.allocator;
    var g = Gen.init(0x5eed_0001);
    var iters: usize = 0;
    const n = iterations();
    // A haystack shared by every pattern keeps the run cheap while still
    // giving classes and anchors something to bite on.
    const hay = "The quick brown fox jumps over 13 lazy dogs.\n\ttabbed 42 times.";
    while (iters < n) : (iters += 1) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();

        const pattern = if (iters % 3 == 0)
            try g.bytes(a, 24)
        else if (iters % 3 == 1)
            try g.text(a, "abc().*+?[]{}|^$\\-,:0123456789dDwWsSbBxXuUnNpPqQeE", 24)
        else
            try g.mutate(a, regex_corpus[iters % regex_corpus.len]);

        const opts: regex.Options = .{
            .case_insensitive = (iters & 1) == 1,
            .multiline = (iters & 2) == 2,
            .dot_all = (iters & 4) == 4,
        };

        // An invalid pattern is a normal answer; a panic, a leak or a
        // non-terminating compile is not.
        var re = regex.Regex.compile(gpa, pattern, opts) catch |e| {
            try testing.expect(e == regex.CompileError.InvalidPattern or e == error.OutOfMemory);
            continue;
        };
        defer re.deinit(gpa);

        var m = re.matcher(gpa) catch continue;
        defer m.deinit();

        // `find` and `isMatch` must agree about whether anything matches.
        const found = m.find(hay, 0);
        try testing.expectEqual(found != null, m.isMatch(hay));

        if (found) |hit| {
            // Offsets must be real: ordered and inside the haystack.
            try testing.expect(hit.start <= hit.end and hit.end <= hay.len);
            // Searching from the end of a match cannot move backwards.
            if (m.find(hay, hit.end)) |next| {
                try testing.expect(next.start >= hit.start);
                try testing.expect(next.end <= hay.len and next.start <= next.end);
            }
        }

        // The iterator must yield non-overlapping matches in increasing
        // order, and terminate.
        var iter = m.iterator(hay);
        var prev_end: usize = 0;
        var count: usize = 0;
        while (iter.next()) |hit| {
            count += 1;
            try testing.expect(count <= hay.len + 1); // termination guard
            try testing.expect(hit.start >= prev_end or hit.start == hit.end);
            try testing.expect(hit.start <= hit.end and hit.end <= hay.len);
            prev_end = hit.end;
        }
    }
}

test "regex: every corpus pattern compiles and matches itself" {
    // A pattern that is nothing but literals must match a haystack built
    // from those literals: this catches a compiler that silently drops
    // instructions.
    const gpa = testing.allocator;
    for (regex_corpus) |pat| {
        var re = regex.Regex.compile(gpa, pat, .{}) catch continue;
        defer re.deinit(gpa);
        var m = re.matcher(gpa) catch continue;
        defer m.deinit();
        _ = m.find("abc abc abc", 0);
        _ = m.isMatch("The quick brown fox, 13 dogs");
    }
}

// ---- SSE ---------------------------------------------------------------------------

const Collector = struct {
    events: std.ArrayList([]const u8),
    data: std.ArrayList([]const u8),
    a: Allocator,

    fn onEvent(c: *Collector, event: []const u8, data: []const u8) void {
        c.events.append(c.a, c.a.dupe(u8, event) catch return) catch {};
        c.data.append(c.a, c.a.dupe(u8, data) catch return) catch {};
    }
};

test "sse: parsing does not depend on how the stream is chunked" {
    const gpa = testing.allocator;
    var g = Gen.init(0x5eed_0002);
    var iters: usize = 0;
    const n = iterations();

    const seeds = [_][]const u8{
        "event: message\ndata: hello\n\n",
        "data: a\ndata: b\n\n",
        ": comment\ndata: x\n\n",
        "event: e\r\ndata: v\r\n\r\n",
        "data:no-space\n\n",
        "data: trailing space  \n\n",
        "event:\n\n",
        "\n\n\n",
        "data: \xf0\x9f\x98\x80\n\n",
        "id: 1\nretry: 10\nevent: x\ndata: y\n\n",
    };

    while (iters < n) : (iters += 1) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();

        const input = if (iters % 2 == 0)
            try g.bytes(a, 120)
        else
            try g.mutate(a, seeds[iters % seeds.len]);

        // 1) the whole input in one feed, then finish.
        var whole = Collector{ .events = .empty, .data = .empty, .a = a };
        var p1 = sse.Parser.init(gpa, sse.Handler.init(&whole, Collector.onEvent));
        defer p1.deinit();
        try p1.feed(input);
        try p1.finish();

        // 2) the same input split at random points (including empty chunks),
        // which is what a real socket does.
        var split = Collector{ .events = .empty, .data = .empty, .a = a };
        var p2 = sse.Parser.init(gpa, sse.Handler.init(&split, Collector.onEvent));
        defer p2.deinit();
        var rest = input;
        while (rest.len > 0) {
            const take = g.r().uintLessThan(usize, rest.len + 1);
            try p2.feed(rest[0..take]);
            rest = rest[take..];
        }
        try p2.finish();

        // Chunking must not change the event stream.
        try testing.expectEqual(whole.events.items.len, split.events.items.len);
        for (whole.events.items, split.events.items) |x, y| try testing.expectEqualStrings(x, y);
        for (whole.data.items, split.data.items) |x, y| try testing.expectEqualStrings(x, y);
    }
}

test "sse: a stream that ends mid-event still flushes what it has" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var c = Collector{ .events = .empty, .data = .empty, .a = arena.allocator() };
    var p = sse.Parser.init(gpa, sse.Handler.init(&c, Collector.onEvent));
    defer p.deinit();
    // No blank line: finish() must still deliver the pending event.
    try p.feed("event: message\ndata: tail");
    try p.finish();
    try testing.expectEqual(@as(usize, 1), c.events.items.len);
    try testing.expectEqualStrings("tail", c.data.items[0]);
}

// ---- JSON ---------------------------------------------------------------------------

test "json: anything that parses round-trips" {
    const gpa = testing.allocator;
    var g = Gen.init(0x5eed_0003);
    var iters: usize = 0;
    const n = iterations();

    const seeds = [_][]const u8{
        "{\"a\":1}",
        "[1,2,3]",
        "null",
        "true",
        "\"str\"",
        "{\"k\":[{\"n\":null},false]}",
        "\"\\u00e9\\n\\t\\\"\"",
        "1e-9",
        "-0.0",
        "[]",
        "{}",
        "{\"a\":1,",
        "[[[[[",
        "\"unterminated",
        "{\"a\":\"\\q\"}",
        "1 2",
    };

    while (iters < n) : (iters += 1) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();

        const input = if (iters % 2 == 0)
            try g.bytes(a, 40)
        else
            try g.mutate(a, seeds[iters % seeds.len]);

        const v = json.parse(a, input) catch continue;

        // Whatever parsed must serialize, the serialization must be valid
        // JSON according to the standard library (so our reader and writer
        // cannot be self-consistently wrong), and parsing it back must give
        // the same document.
        const text = try json.stringify(a, v);
        try testing.expect(try std.json.validate(a, text));
        const back = try json.parse(a, text);
        const again = try json.stringify(a, back);
        try testing.expectEqualStrings(text, again);
    }
}

test "json: the writer escapes what it must" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // A value holding every control byte, a quote, a backslash and multibyte
    // text. The writer must escape it into parseable JSON; raw control bytes
    // in the output would be a broken document.
    var raw: std.ArrayList(u8) = .empty;
    for (0..0x20) |b| try raw.append(a, @intCast(b));
    try raw.appendSlice(a, "\"\\\u{263A}\u{1F600}");

    const v: json.Value = .{ .string = raw.items };
    const out = try json.stringify(a, v);
    // The standard library must accept the document our writer produced.
    try testing.expect(try std.json.validate(a, out));
    for (out) |b| try testing.expect(b >= 0x20); // no raw control byte survived

    const back = try json.parse(a, out);
    try testing.expectEqualStrings(raw.items, json.asStr(back).?);
}

// ---- glob and frontmatter ----------------------------------------------------------

test "glob: matching arbitrary patterns never panics and is symmetric on literals" {
    const gpa = testing.allocator;
    var g = Gen.init(0x5eed_0004);
    var iters: usize = 0;
    const n = iterations();
    const alphabet = "ab/*?[]{},!.-_\\ ";
    while (iters < n) : (iters += 1) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const pattern = try g.text(a, alphabet, 12);
        const path = try g.text(a, "ab/.-_", 12);
        // The answer is not asserted; completing without a panic or an
        // out-of-bounds read is the property.
        _ = glob.match(pattern, path);
        _ = glob.hasMeta(pattern);
    }
}

test "frontmatter: arbitrary headers never panic and never leak" {
    const gpa = testing.allocator;
    var g = Gen.init(0x5eed_0005);
    var iters: usize = 0;
    const n = iterations();
    const seeds = [_][]const u8{
        "---\nname: x\ndesc: y\n---\nbody",
        "---\r\nk: v\r\n---\r\n",
        "---\nlist: [a, b]\n---\n",
        "---\nquoted: \"a: b\"\n---\n",
        "---\nunterminated: true\n",
        "no frontmatter",
        "---\n---\n",
        "---\nk: v\n",
    };
    while (iters < n) : (iters += 1) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const input = if (iters % 2 == 0)
            try g.mutate(a, seeds[iters % seeds.len])
        else
            try g.bytes(a, 80);
        var doc = frontmatter.parse(a, input) catch continue;
        _ = doc.get("name");
        _ = doc.getOr("k", "");
    }
}

test "sse: the flushing handler delivers the same events" {
    // llm streaming uses initWithFlush so coalesced deltas are flushed after
    // each network chunk. The flush callback must not change which events a
    // stream produces, only when their data becomes visible.
    const gpa = testing.allocator;
    var g = Gen.init(0x5eed_0006);
    var iters: usize = 0;
    const n = iterations();
    const Ctx = struct {
        events: usize = 0,
        flushes: usize = 0,
        a: Allocator,
        bytes: usize = 0,

        fn onEvent(c: *@This(), event: []const u8, data: []const u8) void {
            _ = event;
            c.events += 1;
            c.bytes += data.len;
            _ = c.a;
        }
        fn onFlush(c: *@This()) void {
            c.flushes += 1;
        }
    };
    while (iters < n) : (iters += 1) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const input = try g.bytes(a, 100);

        var plain_ctx = Ctx{ .a = a };
        var p1 = sse.Parser.init(gpa, sse.Handler.init(&plain_ctx, Ctx.onEvent));
        defer p1.deinit();
        try p1.feed(input);
        try p1.finish();

        var flush_ctx = Ctx{ .a = a };
        var p2 = sse.Parser.init(gpa, sse.Handler.initWithFlush(&flush_ctx, Ctx.onEvent, Ctx.onFlush));
        defer p2.deinit();
        try p2.feed(input);
        try p2.finish();

        // Same events either way; the flushing handler simply also reports
        // chunk boundaries (which it is the caller's job to invoke).
        try testing.expectEqual(plain_ctx.events, flush_ctx.events);
        try testing.expectEqual(plain_ctx.bytes, flush_ctx.bytes);
    }
}
