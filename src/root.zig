//! snarlik: find every pair of strings whose pg_trgm similarity reaches a
//! threshold, with the same scores PostgreSQL's pg_trgm gives.

const trigram = @import("trigram.zig");
const join = @import("join.zig");

/// pg_trgm's similarity(a, b), for two strings.
pub const similarity = trigram.similarity;

pub const Pair = join.Pair;
pub const Options = join.Options;
pub const Stats = join.Stats;
pub const selfJoin = join.selfJoin;

test {
    _ = trigram;
    _ = join;
}
