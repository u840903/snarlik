//! pg_trgm's trigrams and similarity (contrib/pg_trgm/trgm_op.c).
//!
//! Split the text into words of word characters, lower-case each word, pad
//! it as "  word ", and take every three-character window. A window of three
//! ASCII characters is kept as its three bytes; any other window is hashed
//! to three bytes with Postgres's legacy CRC-32, collisions included.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tables = @import("tables.zig");

const ascii_word: [128]bool = blk: {
    var t: [128]bool = @splat(false);
    for (tables.word_ranges) |r| {
        var c = r[0];
        while (c <= r[1] and c < 128) : (c += 1) t[c] = true;
    }
    break :blk t;
};

// From the tables too, not std.ascii: under a Turkish locale 'I' lowers to 'ı'.
const ascii_lower: [128]u21 = blk: {
    @setEvalBranchQuota(10_000);
    var t: [128]u21 = undefined;
    for (&t, 0..) |*e, c| e.* = c;
    for (tables.lower_map) |m| {
        if (m[0] < 128) t[m[0]] = m[1];
    }
    break :blk t;
};

fn isWordChar(cp: u21) bool {
    if (cp < 128) return ascii_word[cp];
    const i = std.sort.partitionPoint([2]u21, &tables.word_ranges, cp, struct {
        fn below(c: u21, r: [2]u21) bool {
            return r[1] < c;
        }
    }.below);
    return i < tables.word_ranges.len and tables.word_ranges[i][0] <= cp;
}

fn toLower(cp: u21) u21 {
    if (cp < 128) return ascii_lower[cp];
    const i = std.sort.binarySearch([2]u21, &tables.lower_map, cp, struct {
        fn order(c: u21, m: [2]u21) std.math.Order {
            return std.math.order(c, m[0]);
        }
    }.order) orelse return cp;
    return tables.lower_map[i][1];
}

/// Postgres's "legacy" CRC-32: the reflected table driven the non-reflected
/// way (src/include/utils/pg_crc.h, COMP_CRC32_NORMAL_TABLE). Nothing in
/// std.hash.crc computes this variant.
const crc_table: [256]u32 = blk: {
    @setEvalBranchQuota(10_000);
    var t: [256]u32 = undefined;
    for (&t, 0..) |*e, i| {
        var c: u32 = i;
        for (0..8) |_| c = if (c & 1 != 0) (c >> 1) ^ 0xEDB88320 else c >> 1;
        e.* = c;
    }
    break :blk t;
};

fn legacyCrc32(bytes: []const u8) u32 {
    var crc: u32 = 0xFFFFFFFF;
    for (bytes) |b| crc = crc_table[((crc >> 24) ^ b) & 0xFF] ^ (crc << 8);
    return crc ^ 0xFFFFFFFF;
}

/// A window of three characters as pg_trgm stores it: three bytes, packed
/// little-endian.
fn compact(w: [3]u21) u32 {
    if (w[0] < 128 and w[1] < 128 and w[2] < 128) return w[0] | @as(u32, w[1]) << 8 | @as(u32, w[2]) << 16;
    var buf: [12]u8 = undefined;
    var n: usize = 0;
    for (w) |cp| n += std.unicode.utf8Encode(cp, buf[n..]) catch unreachable;
    // pg_trgm copies the CRC's first three bytes in memory: little-endian.
    return legacyCrc32(buf[0..n]) & 0xFFFFFF;
}

/// A character of the text: lower-cased if it's a word character, null if
/// not (bytes that aren't valid UTF-8 included), and its length in bytes.
const Char = struct { cp: ?u21, len: usize };

fn wordCharAt(text: []const u8, i: usize) Char {
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
    const cp: ?u21 = if (len == 1)
        (if (text[i] < 128) text[i] else null)
    else if (i + len <= text.len)
        std.unicode.utf8Decode(text[i..][0..len]) catch null
    else
        null;
    if (cp == null) return .{ .cp = null, .len = 1 };
    return .{ .cp = if (isWordChar(cp.?)) toLower(cp.?) else null, .len = len };
}

/// Appends every trigram of `text` to `out`, repeats included, unsorted.
pub fn appendAll(gpa: Allocator, text: []const u8, out: *std.ArrayList(u32)) Allocator.Error!void {
    var w: ?[3]u21 = null; // the current word's last three characters
    var i: usize = 0;
    // The end of the text ends a word like any separator.
    while (i <= text.len) {
        const c: Char = if (i < text.len) wordCharAt(text, i) else .{ .cp = null, .len = 1 };
        i += c.len;
        if (c.cp) |cp| {
            const prev = w orelse [3]u21{ ' ', ' ', ' ' };
            w = .{ prev[1], prev[2], cp };
            try out.append(gpa, compact(w.?));
        } else if (w) |prev| {
            try out.append(gpa, compact(.{ prev[1], prev[2], ' ' }));
            w = null;
        }
    }
}

/// Sorts `items` and removes repeats in place; returns the new length.
pub fn sortDedup(items: []u32) usize {
    if (items.len < 2) return items.len;
    // Sets are short (tens of trigrams): insertion sort that shifts rather
    // than swaps beats std's block sort and pdq here.
    for (1..items.len) |i| {
        const v = items[i];
        var j = i;
        while (j > 0 and items[j - 1] > v) : (j -= 1) items[j] = items[j - 1];
        items[j] = v;
    }
    var w: usize = 0;
    for (items) |t| {
        if (w == 0 or t != items[w - 1]) {
            items[w] = t;
            w += 1;
        }
    }
    return w;
}

/// pg_trgm's score for sets of `len_a` and `len_b` trigrams sharing `shared`:
/// float4 division, as trgm_op.c's cnt_sml does.
pub fn score(shared: usize, len_a: usize, len_b: usize) f32 {
    if (len_a == 0 or len_b == 0) return 0;
    return @as(f32, @floatFromInt(shared)) / @as(f32, @floatFromInt(len_a + len_b - shared));
}

/// The distinct trigrams of `text`, sorted; the caller frees the slice.
fn set(gpa: Allocator, text: []const u8) Allocator.Error![]u32 {
    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(gpa);
    try appendAll(gpa, text, &out);
    out.shrinkRetainingCapacity(sortDedup(out.items));
    return out.toOwnedSlice(gpa);
}

/// pg_trgm's similarity(a, b), for two strings.
pub fn similarity(gpa: Allocator, a: []const u8, b: []const u8) Allocator.Error!f32 {
    const sa = try set(gpa, a);
    defer gpa.free(sa);
    const sb = try set(gpa, b);
    defer gpa.free(sb);
    var shared: usize = 0;
    var i: usize = 0;
    var j: usize = 0;
    while (i < sa.len and j < sb.len) {
        shared += @intFromBool(sa[i] == sb[j]);
        const x = sa[i];
        i += @intFromBool(x <= sb[j]);
        j += @intFromBool(x >= sb[j]);
    }
    return score(shared, sa.len, sb.len);
}

const testing = std.testing;

fn expectCount(text: []const u8, want: usize) !void {
    const s = try set(testing.allocator, text);
    defer testing.allocator.free(s);
    try testing.expectEqual(want, s.len);
}

test "trigram counts match show_trgm" {
    // SELECT array_length(show_trgm(x), 1)
    try expectCount("podcast", 8);
    try expectCount("Podcast", 8);
    try expectCount("a a", 2);
    try expectCount("p² podcast", 9); // ² separates; "  p" appears twice
    try expectCount("!!!", 0);
    try expectCount("\xff\xfeab", 3); // invalid bytes separate
}

test "character classes match Postgres" {
    try testing.expect(!isWordChar('_'));
    try testing.expect(!isWordChar(0xB2)); // ²
    try testing.expect(isWordChar(0x650)); // Arabic kasra
    try testing.expect(isWordChar(0x1F173)); // 🅳
    try testing.expectEqual(@as(u21, 'a'), toLower('A'));
    try testing.expectEqual(@as(u21, 0xE5), toLower(0xC5)); // Å
}

test "similarity matches pg_trgm" {
    // SELECT similarity('podcast', 'p² podcast') = 0.8888889
    try testing.expectEqual(@as(f32, 8.0 / 9.0), try similarity(testing.allocator, "podcast", "p² podcast"));
    // SELECT similarity('Åsa på väg', 'åsa pa vag') = 0.375
    try testing.expectEqual(@as(f32, 0.375), try similarity(testing.allocator, "Åsa på väg", "åsa pa vag"));
}
