const std = @import("std");
const Io = std.Io;
const snarlik = @import("snarlik");

const usage =
    \\usage: snarlik [-t THRESHOLD] [-j THREADS] [-v] [FILE]
    \\
    \\Prints every pair of rows whose pg_trgm similarity is >= THRESHOLD
    \\(default 0.3, pg_trgm's own default), as id_a<TAB>id_b<TAB>similarity.
    \\-j sets the number of threads, at most one per CPU (the default).
    \\
    \\Input (FILE or stdin) is PostgreSQL COPY text format: id<TAB>text in
    \\every row, or just text in every row, in which case the id is the row
    \\number. Rows with a NULL (\N) are skipped. Ids are printed as given.
    \\
    \\  psql -c "\copy (SELECT id, name FROM podcasts) TO 'names.tsv'"
    \\  snarlik -t 0.85 names.tsv
    \\
;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    var threshold: f64 = 0.3;
    var threads: usize = 0;
    var verbose = false;
    var path: ?[]const u8 = null;
    const args = try init.minimal.args.toSlice(arena);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eql(a, "-h") or eql(a, "--help")) {
            std.debug.print("{s}", .{usage});
            return;
        } else if (eql(a, "-t") or eql(a, "--threshold")) {
            const v = optionValue(args, &i);
            threshold = std.fmt.parseFloat(f64, v) catch fail("not a number: {s}", .{v});
        } else if (eql(a, "-j") or eql(a, "--threads")) {
            const v = optionValue(args, &i);
            threads = std.fmt.parseInt(usize, v, 10) catch fail("not a count: {s}", .{v});
        } else if (eql(a, "-v") or eql(a, "--verbose")) {
            verbose = true;
        } else if (a.len > 1 and a[0] == '-') {
            fail("unknown option {s}\n\n{s}", .{ a, usage });
        } else {
            if (path != null) fail("only one input file", .{});
            path = a;
        }
    }

    const file = path orelse "-";
    const data = if (eql(file, "-")) blk: {
        var buf: [64 * 1024]u8 = undefined;
        var r: Io.File.Reader = .init(.stdin(), io, &buf);
        break :blk try r.interface.allocRemaining(arena, .unlimited);
    } else Io.Dir.cwd().readFileAlloc(io, file, arena, .unlimited) catch |e|
        fail("cannot read {s}: {s}", .{ file, @errorName(e) });

    var rows: Rows = .{};
    parseCopyText(arena, data, &rows) catch |e| switch (e) {
        error.ColumnCount => fail("row {d}: every row needs the same number of columns, one or two", .{rows.row_no}),
        error.OutOfMemory => return e,
    };

    var stats: snarlik.Stats = .{};
    const pairs = snarlik.selfJoin(init.gpa, rows.texts.items, .{ .threshold = threshold, .threads = threads }, &stats) catch |e| switch (e) {
        error.InvalidThreshold => fail("threshold must be in (0, 1], got {d}", .{threshold}),
        error.SystemResources => fail("cannot start threads", .{}),
        error.TooLarge => fail("too much input: at most 4 billion rows and trigrams", .{}),
        error.OutOfMemory => return e,
    };
    defer init.gpa.free(pairs);

    var out_buf: [64 * 1024]u8 = undefined;
    var fw: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const w = &fw.interface;
    writePairs(arena, w, pairs, rows.ids.items) catch |e| {
        // The reader went away (`| head`): not an error worth a trace.
        if (fw.err) |err| if (err == error.BrokenPipe) std.process.exit(0);
        return e;
    };

    if (verbose) std.debug.print(
        "{d} rows, {d} with trigrams, {d} candidates, {d} compared, {d} pairs\n",
        .{ rows.texts.items.len, stats.records, stats.candidates, stats.verified, pairs.len },
    );
}

fn writePairs(arena: std.mem.Allocator, w: *Io.Writer, pairs: []const snarlik.Pair, ids: []const []const u8) !void {
    // A score is shared / union of two small counts, so few distinct ones
    // occur: format each once.
    var scores: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    for (pairs) |p| {
        const s = try scores.getOrPut(arena, @bitCast(p.similarity));
        if (!s.found_existing) s.value_ptr.* = try std.fmt.allocPrint(arena, "{d}", .{p.similarity});
        try w.writeAll(ids[p.a]);
        try w.writeByte('\t');
        try w.writeAll(ids[p.b]);
        try w.writeByte('\t');
        try w.writeAll(s.value_ptr.*);
        try w.writeByte('\n');
    }
    try w.flush();
}

/// The value after option args[i.*], moving i past it.
fn optionValue(args: []const [:0]const u8, i: *usize) []const u8 {
    i.* += 1;
    if (i.* == args.len) fail("{s} needs a value", .{args[i.* - 1]});
    return args[i.*];
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("snarlik: " ++ fmt ++ "\n", args);
    std.process.exit(2);
}

const Rows = struct {
    /// Ids as they appear in the input, still escaped, so they print back
    /// as valid COPY text.
    ids: std.ArrayList([]const u8) = .empty,
    texts: std.ArrayList([]const u8) = .empty,
    /// Rows read so far, counting skipped ones: the current row's number.
    row_no: usize = 0,
};

/// Parses COPY text format: rows end at an unescaped \n, \r\n or \r,
/// columns at an unescaped tab, and every row has the first row's number of
/// columns, one or two. Ids are kept as written; the text is decoded in
/// place, as COPY FROM decodes it. Rows with a NULL (\N) are skipped, and a
/// `\.` row ends the data.
fn parseCopyText(arena: std.mem.Allocator, data: []u8, rows: *Rows) error{ ColumnCount, OutOfMemory }!void {
    var columns: ?usize = null;
    var pos: usize = 0;
    while (pos < data.len) {
        var fields: [2][]u8 = undefined;
        var n: usize = 0;
        var start = pos;
        rows.row_no += 1;
        while (true) : (pos += 1) {
            const c: u8 = if (pos < data.len) data[pos] else '\n';
            if (c == '\\' and pos + 1 < data.len) {
                pos += 1; // the escaped byte is never a separator
                continue;
            }
            if (c != '\t' and c != '\n' and c != '\r') continue;
            if (n == 2) return error.ColumnCount;
            fields[n] = data[start..pos];
            n += 1;
            if (c == '\t') {
                start = pos + 1;
                continue;
            }
            const crlf = c == '\r' and pos + 1 < data.len and data[pos + 1] == '\n';
            pos += if (crlf) 2 else 1;
            break;
        }

        if (n == 1 and eql(fields[0], "\\.")) break;
        if (n != (columns orelse n)) return error.ColumnCount;
        columns = n;
        if (eql(fields[0], "\\N") or eql(fields[n - 1], "\\N")) continue;
        const id = if (n == 2) fields[0] else try std.fmt.allocPrint(arena, "{d}", .{rows.row_no});
        try rows.ids.append(arena, id);
        try rows.texts.append(arena, decode(fields[n - 1]));
    }
}

/// Decodes COPY text-format escapes in place: \n \t \r \b \f \v, octal
/// \N, \NN, \NNN, hex \xH, \xHH, and any other escaped byte as itself.
fn decode(field: []u8) []u8 {
    var r: usize = 0;
    var w: usize = 0;
    while (r < field.len) : (w += 1) {
        const c = field[r];
        r += 1;
        if (c != '\\' or r == field.len) {
            field[w] = c;
            continue;
        }
        const e = field[r];
        r += 1;
        field[w] = switch (e) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            'b' => 8,
            'f' => 12,
            'v' => 11,
            '0'...'7' => takeDigits(field, &r, 8, e - '0'),
            'x' => if (r < field.len and std.ascii.isHex(field[r])) takeDigits(field, &r, 16, 0) else 'x',
            else => e,
        };
    }
    return field[0..w];
}

/// Reads up to two more digits in `base` from field[r.*..] onto `start`,
/// wrapping to a byte as COPY does.
fn takeDigits(field: []const u8, r: *usize, base: u8, start: u8) u8 {
    var v = start;
    for (0..2) |_| {
        if (r.* == field.len) break;
        const d = std.fmt.charToDigit(field[r.*], base) catch break;
        v = v *% base +% d;
        r.* += 1;
    }
    return v;
}

const testing = std.testing;

test "decode handles every COPY escape" {
    var s = "a\\tb\\\\c\\101\\x42\\x\\q\\".*;
    try testing.expectEqualStrings("a\tb\\cAB" ++ "xq\\", decode(&s));
}

fn expectRows(input: []const u8, ids: []const []const u8, texts: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rows: Rows = .{};
    try parseCopyText(arena, try arena.dupe(u8, input), &rows);
    try testing.expectEqual(ids.len, rows.ids.items.len);
    for (ids, rows.ids.items) |want, got| try testing.expectEqualStrings(want, got);
    for (texts, rows.texts.items) |want, got| try testing.expectEqualStrings(want, got);
}

test "two columns: ids stay escaped, text is decoded, NULL rows are skipped" {
    try expectRows(
        "a\\tb\tThe\\x20Daily\n7\t\\N\n\\N\tx\nc\tline\\\ncontinued\r\nd\t\n\\.\nignored\n",
        &.{ "a\\tb", "c", "d" },
        &.{ "The Daily", "line\ncontinued", "" },
    );
}

test "one column: ids are row numbers; \\r, \\r\\n and \\n all end rows" {
    try expectRows("abc\rabd\r\n\\N\nxyz", &.{ "1", "2", "4" }, &.{ "abc", "abd", "xyz" });
}

fn expectColumnError(input: []const u8, row: usize) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var rows: Rows = .{};
    const data = try arena_state.allocator().dupe(u8, input);
    try testing.expectError(error.ColumnCount, parseCopyText(arena_state.allocator(), data, &rows));
    try testing.expectEqual(row, rows.row_no);
}

test "column counts must be one or two, and the same in every row" {
    try expectColumnError("1\tname\tauthor\n", 1);
    try expectColumnError("\\N\n\\N\n1\ta\tb\n", 3);
    try expectColumnError("2\tfoo\nfoo\n", 2);
}
