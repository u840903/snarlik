//! The similarity self-join: AllPairs (Bayardo, Ma and Srikant, 2007) with
//! PPJoin's positional filter (Xiao et al., 2008).
//!
//! Records are sorted smallest first, each record's trigrams sorted rarest
//! first, and only a short prefix of each record indexed. Two sets can only
//! reach the threshold if their prefixes share a trigram, so the common
//! trigrams ("pod", "the") are never looked up. Where a candidate's first
//! shared trigram sits also caps how many it can share in all, which rules
//! out most candidates before their sets are compared, and the comparison
//! itself stops once the pair can no longer reach the threshold. Each
//! record probes the index independently, so the records are split across
//! threads.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const trigram = @import("trigram.zig");

pub const Pair = struct {
    /// Indexes into the input, a < b.
    a: u32,
    b: u32,
    similarity: f32,
};

pub const Options = struct {
    /// Lowest similarity to report, in (0, 1]. At 0 every pair would match,
    /// even pairs with no trigram in common, which no index can help find.
    threshold: f64,
    /// Threads to use, at most one per CPU; 0 picks one per CPU.
    threads: usize = 0,
};

pub const Stats = struct {
    /// Texts with at least one trigram.
    records: usize = 0,
    /// Pairs found through the index.
    candidates: usize = 0,
    /// Candidates whose trigram sets were compared, after the position filter.
    verified: usize = 0,
};

/// Every pair of `texts` with pg_trgm similarity >= `options.threshold`:
/// the pairs `a % b` finds under `SET pg_trgm.similarity_threshold`.
/// Pairs come out in no particular order; the caller frees the slice.
/// `gpa` is used from several threads at once, so it must be thread-safe,
/// as std.heap.DebugAllocator, smp_allocator and c_allocator are.
pub fn selfJoin(gpa: Allocator, texts: []const []const u8, options: Options, stats: ?*Stats) error{ InvalidThreshold, TooLarge, OutOfMemory, SystemResources }![]Pair {
    const t = options.threshold;
    if (!(t > 0 and t <= 1)) return error.InvalidThreshold;
    // Rows, positions and trigram offsets are u32, and seen[] stores pos + 1.
    if (texts.len >= std.math.maxInt(u32)) return error.TooLarge;

    var r = try Records.init(gpa, texts);
    defer r.deinit(gpa);
    if (stats) |st| st.* = .{ .records = r.order.len };

    // min_shared[pos]: the fewest trigrams the record must share with a
    // partner no larger than itself, which is also the smallest partner
    // worth looking at. Its prefix, the trigrams a match must share at least
    // one of, is the first size - min_shared + 1.
    const min_shared = try gpa.alloc(u32, r.order.len);
    defer gpa.free(min_shared);
    for (min_shared, 0..) |*m, pos| m.* = minShared(r.size(@intCast(pos)), t);

    // The index, flat: entries[start[g]..start[g + 1]] are the records with
    // trigram g in their prefix, in record order, so smallest first.
    const start = try gpa.alloc(u32, r.distinct + 1);
    defer gpa.free(start);
    @memset(start, 0);
    for (min_shared, 0..) |m, pos| {
        for (r.prefix(@intCast(pos), m)) |g| start[g + 1] += 1;
    }
    for (1..start.len) |g| start[g] += start[g - 1];
    const entries = try gpa.alloc(Entry, start[r.distinct]);
    defer gpa.free(entries);
    {
        const fill = try gpa.dupe(u32, start[0..r.distinct]);
        defer gpa.free(fill);
        for (min_shared, 0..) |m, pos| {
            for (r.prefix(@intCast(pos), m), 0..) |g, at| {
                entries[fill[g]] = .{ .pos = @intCast(pos), .at = @intCast(at) };
                fill[g] += 1;
            }
        }
    }

    const ctx: Probe = .{ .r = &r, .threshold = t, .min_shared = min_shared, .start = start, .entries = entries };
    const n_threads: usize = if (builtin.single_threaded) 1 else blk: {
        const cpus = std.Thread.getCpuCount() catch 1;
        const want = if (options.threads > 0) @min(options.threads, cpus) else cpus;
        // No more workers than chunks of work to hand out.
        break :blk @max(1, @min(want, std.math.divCeil(usize, r.order.len, Worker.chunk) catch unreachable));
    };
    const workers = try gpa.alloc(Worker, n_threads);
    defer {
        for (workers) |*w| w.pairs.deinit(gpa);
        gpa.free(workers);
    }
    var next: std.atomic.Value(usize) = .init(0);
    for (workers) |*w| w.* = .{ .ctx = &ctx, .next = &next };
    {
        const threads = try gpa.alloc(std.Thread, n_threads - 1);
        defer gpa.free(threads);
        var spawned: usize = 0;
        defer for (threads[0..spawned]) |th| th.join();
        for (threads, workers[1..]) |*th, *w| {
            th.* = std.Thread.spawn(.{}, Worker.run, .{ w, gpa }) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.SystemResources,
            };
            spawned += 1;
        }
        workers[0].run(gpa);
    }

    var total: usize = 0;
    for (workers) |w| {
        if (w.failed) return error.OutOfMemory;
        total += w.pairs.items.len;
        if (stats) |st| {
            st.candidates += w.candidates;
            st.verified += w.verified;
        }
    }
    const pairs = try gpa.alloc(Pair, total);
    var k: usize = 0;
    for (workers) |*w| {
        for (w.pairs.items) |p| {
            // Positions back to input indexes.
            const a = r.order[p.a];
            const b = r.order[p.b];
            pairs[k] = .{ .a = @min(a, b), .b = @max(a, b), .similarity = p.similarity };
            k += 1;
        }
        w.pairs.clearAndFree(gpa);
    }
    return pairs;
}

/// An index entry: the record at `pos` has the trigram at `at` in its set.
const Entry = struct { pos: u32, at: u32 };

/// The texts' trigram sets as ranks, rarest first, laid out smallest record
/// first so neighbouring records sit together in memory.
const Records = struct {
    /// order[pos]: the input index of the record at position pos.
    order: []u32,
    /// Trigrams of the record at pos: grams[off[pos]..off[pos + 1]].
    grams: []u32,
    off: []u32,
    distinct: usize,

    fn init(gpa: Allocator, texts: []const []const u8) error{ TooLarge, OutOfMemory }!Records {
        // Every trigram of every text, ranked, then each text's ranks sorted
        // and deduplicated in place: one sort per text.
        var raw: std.ArrayList(u32) = .empty;
        defer raw.deinit(gpa);
        const raw_off = try gpa.alloc(u32, texts.len + 1);
        defer gpa.free(raw_off);
        for (texts, 0..) |text, i| {
            raw_off[i] = std.math.cast(u32, raw.items.len) orelse return error.TooLarge;
            try trigram.appendAll(gpa, text, &raw);
        }
        raw_off[texts.len] = std.math.cast(u32, raw.items.len) orelse return error.TooLarge;
        const distinct = try rankByRarity(gpa, raw.items);
        const sizes = try gpa.alloc(u32, texts.len);
        defer gpa.free(sizes);
        for (sizes, 0..) |*s, i| s.* = @intCast(trigram.sortDedup(raw.items[raw_off[i]..raw_off[i + 1]]));

        var order: std.ArrayList(u32) = .empty;
        errdefer order.deinit(gpa);
        for (sizes, 0..) |s, i| {
            if (s > 0) try order.append(gpa, @intCast(i));
        }
        std.mem.sort(u32, order.items, sizes, struct {
            fn lt(sz: []const u32, x: u32, y: u32) bool {
                return if (sz[x] != sz[y]) sz[x] < sz[y] else x < y;
            }
        }.lt);

        var total: usize = 0;
        for (sizes) |s| total += s;
        const grams = try gpa.alloc(u32, total);
        errdefer gpa.free(grams);
        const off = try gpa.alloc(u32, order.items.len + 1);
        errdefer gpa.free(off);
        var k: u32 = 0;
        for (order.items, 0..) |i, pos| {
            off[pos] = k;
            @memcpy(grams[k..][0..sizes[i]], raw.items[raw_off[i]..][0..sizes[i]]);
            k += sizes[i];
        }
        off[order.items.len] = k;
        return .{ .order = try order.toOwnedSlice(gpa), .grams = grams, .off = off, .distinct = distinct };
    }

    fn deinit(r: *Records, gpa: Allocator) void {
        gpa.free(r.order);
        gpa.free(r.grams);
        gpa.free(r.off);
    }

    fn set(r: *const Records, pos: u32) []const u32 {
        return r.grams[r.off[pos]..r.off[pos + 1]];
    }

    fn size(r: *const Records, pos: u32) u32 {
        return r.off[pos + 1] - r.off[pos];
    }

    /// The record's first size - min_shared + 1 trigrams.
    fn prefix(r: *const Records, pos: u32, min_shared: u32) []const u32 {
        return r.set(pos)[0 .. r.size(pos) - min_shared + 1];
    }
};

/// What every worker reads; nothing in it changes while they run.
const Probe = struct {
    r: *const Records,
    threshold: f64,
    min_shared: []const u32,
    start: []const u32,
    entries: []const Entry,
};

const Worker = struct {
    ctx: *const Probe,
    next: *std.atomic.Value(usize),
    pairs: std.ArrayList(Pair) = .empty,
    candidates: usize = 0,
    verified: usize = 0,
    failed: bool = false,

    const chunk = 256;

    fn run(w: *Worker, gpa: Allocator) void {
        w.probeAll(gpa) catch {
            w.failed = true;
        };
    }

    fn probeAll(w: *Worker, gpa: Allocator) Allocator.Error!void {
        const c = w.ctx;
        const r = c.r;
        const t = c.threshold;
        const m: u32 = @intCast(r.order.len);
        if (m == 0) return;
        // seen[y] == x + 1: y was already considered as a partner of x.
        const seen = try gpa.alloc(u32, m);
        defer gpa.free(seen);
        @memset(seen, 0);
        // min_overlap[ny]: trigrams x must share with a partner of ny for the
        // current size of x. Partners are never larger than x.
        const min_overlap = try gpa.alloc(u32, r.size(m - 1) + 1);
        defer gpa.free(min_overlap);
        var table_for: u32 = 0;

        while (true) {
            const begin = w.next.fetchAdd(chunk, .monotonic);
            if (begin >= m) return;
            for (begin..@min(begin + chunk, m)) |xp| {
                const x: u32 = @intCast(xp);
                const xs = r.set(x);
                const n: u32 = @intCast(xs.len);
                const need = c.min_shared[x];
                if (n != table_for) {
                    for (need..n + 1) |ny| min_overlap[ny] = minOverlap(n, @intCast(ny), t);
                    table_for = n;
                }
                for (r.prefix(x, need), 0..) |g, ii| {
                    const i: u32 = @intCast(ii);
                    const list = c.entries[c.start[g]..c.start[g + 1]];
                    // Partners come before x and have at least `need`
                    // trigrams; the list is in record order, smallest first.
                    var k = std.sort.partitionPoint(Entry, list, SmallerThan{ .r = r, .size = need }, SmallerThan.check);
                    while (k < list.len and list[k].pos < x) : (k += 1) {
                        const e = list[k];
                        if (seen[e.pos] == x + 1) continue;
                        seen[e.pos] = x + 1;
                        w.candidates += 1;
                        // This is the pair's first shared trigram, so every
                        // shared one lies at or after it in both sets.
                        const ys = r.set(e.pos);
                        const ny: u32 = @intCast(ys.len);
                        const overlap = min_overlap[ny];
                        if (1 + @min(n - 1 - i, ny - 1 - e.at) < overlap) continue;
                        w.verified += 1;
                        const shared = countSharedAtLeast(xs[i..], ys[e.at..], overlap) orelse continue;
                        const sim = trigram.score(shared, n, ny);
                        if (sim >= t) try w.pairs.append(gpa, .{ .a = e.pos, .b = x, .similarity = sim });
                    }
                }
            }
        }
    }
};

const SmallerThan = struct {
    r: *const Records,
    size: u32,
    fn check(c: SmallerThan, e: Entry) bool {
        return c.r.size(e.pos) < c.size;
    }
};

/// How many values two sorted slices share, or null as soon as it's clear
/// they share fewer than `need`: each side can only skip so many values.
/// Both slices must hold at least `need` values.
fn countSharedAtLeast(a: []const u32, b: []const u32, need: u32) ?usize {
    var skip_a = a.len - need;
    var skip_b = b.len - need;
    var i: usize = 0;
    var j: usize = 0;
    var n: usize = 0;
    while (i < a.len and j < b.len) {
        if (a[i] < b[j]) {
            if (skip_a == 0) return null;
            skip_a -= 1;
            i += 1;
        } else if (a[i] > b[j]) {
            if (skip_b == 0) return null;
            skip_b -= 1;
            j += 1;
        } else {
            n += 1;
            i += 1;
            j += 1;
        }
    }
    return n;
}

/// The fewest trigrams sets of `a` and `b` must share to reach `threshold`
/// (float4 score, as the final check computes it); min(a, b) + 1 if no
/// overlap can.
fn minOverlap(a: u32, b: u32, threshold: f64) u32 {
    const most = @min(a, b);
    const guess = threshold / (1 + threshold) * @as(f64, @floatFromInt(a + b));
    var c: u32 = std.math.clamp(@as(u32, @intFromFloat(@ceil(guess))), 1, most);
    while (c > 1 and trigram.score(c - 1, a, b) >= threshold) c -= 1;
    while (c <= most and trigram.score(c, a, b) < threshold) c += 1;
    return c;
}

/// The fewest trigrams a set of `n` must share with a set no larger than
/// itself to reach `threshold`. The best such partner is the shared part
/// alone, so this is also the smallest partner size worth looking at.
fn minShared(n: u32, threshold: f64) u32 {
    var c: u32 = std.math.clamp(@as(u32, @intFromFloat(@ceil(threshold * @as(f64, @floatFromInt(n))))), 1, n);
    while (c > 1 and trigram.score(c - 1, n, c - 1) >= threshold) c -= 1;
    while (c < n and trigram.score(c, n, c) < threshold) c += 1;
    return c;
}

/// Replaces every trigram with its rank, rarest first (ties by value), and
/// returns how many distinct trigrams there are.
fn rankByRarity(gpa: Allocator, grams: []u32) Allocator.Error!usize {
    var counts: std.AutoArrayHashMapUnmanaged(u32, u32) = .empty;
    defer counts.deinit(gpa);
    // One hash per trigram: count in values, and keep the entry's index.
    for (grams) |*g| {
        const e = try counts.getOrPutValue(gpa, g.*, 0);
        e.value_ptr.* += 1;
        g.* = @intCast(e.index);
    }
    const keys = counts.keys();
    const values = counts.values();
    const by_rarity = try gpa.alloc(u32, keys.len);
    defer gpa.free(by_rarity);
    for (by_rarity, 0..) |*e, i| e.* = @intCast(i);
    const Kv = struct { keys: []const u32, values: []const u32 };
    std.mem.sortUnstable(u32, by_rarity, Kv{ .keys = keys, .values = values }, struct {
        fn lt(kv: Kv, a: u32, b: u32) bool {
            const ca = kv.values[a];
            const cb = kv.values[b];
            return if (ca != cb) ca < cb else kv.keys[a] < kv.keys[b];
        }
    }.lt);
    // values[] becomes each entry's rank.
    for (by_rarity, 0..) |e, rank| values[e] = @intCast(rank);
    for (grams) |*g| g.* = values[g.*];
    return keys.len;
}

const testing = std.testing;

test "finds near duplicates and nothing else" {
    const texts = [_][]const u8{ "The Daily", "the daily!", "Daily Show", "Serial", "" };
    const pairs = try selfJoin(testing.allocator, &texts, .{ .threshold = 0.85 }, null);
    defer testing.allocator.free(pairs);
    try testing.expectEqual(@as(usize, 1), pairs.len);
    try testing.expectEqual(Pair{ .a = 0, .b = 1, .similarity = 1 }, pairs[0]);
}

test "rejects thresholds outside (0, 1]" {
    const texts = [_][]const u8{"podcast"};
    for ([_]f64{ 0, -0.5, 1.5, std.math.nan(f64) }) |t| {
        try testing.expectError(error.InvalidThreshold, selfJoin(testing.allocator, &texts, .{ .threshold = t }, null));
    }
}

test "threshold 1 keeps only identical trigram sets" {
    const texts = [_][]const u8{ "podcast", "PODCAST", "podcasts" };
    const pairs = try selfJoin(testing.allocator, &texts, .{ .threshold = 1 }, null);
    defer testing.allocator.free(pairs);
    try testing.expectEqual(@as(usize, 1), pairs.len);
}

test "minShared and minOverlap are the exact float4 bounds" {
    // 17/20 = 0.85 exactly; 16/20 doesn't pass.
    try testing.expectEqual(@as(u32, 17), minShared(20, 0.85));
    try testing.expectEqual(@as(u32, 1), minShared(1, 0.85));
    try testing.expectEqual(@as(u32, 10), minShared(10, 1));
    try testing.expectEqual(@as(u32, 1), minShared(10, 1e-9));
    // 19/21 = 0.905 passes, 18/22 = 0.818 fails.
    try testing.expectEqual(@as(u32, 19), minOverlap(20, 20, 0.85));
    try testing.expectEqual(@as(u32, 11), minOverlap(10, 20, 0.85)); // impossible
}

test "countSharedAtLeast stops once the need is out of reach" {
    try testing.expectEqual(@as(?usize, 3), countSharedAtLeast(&.{ 1, 2, 3 }, &.{ 1, 2, 3, 4 }, 3));
    try testing.expectEqual(@as(?usize, null), countSharedAtLeast(&.{ 1, 5, 6 }, &.{ 2, 3, 4 }, 2));
}
