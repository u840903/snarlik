# Changelog

## 0.1.0 (unreleased)

First release.

- `snarlik` CLI: every pair of rows with pg_trgm similarity at or above a
  threshold, from PostgreSQL COPY text input.
- Zig library: `selfJoin` and `similarity`.
- The same pairs and scores as pg_trgm on PostgreSQL 18.3 (Debian, libc
  provider, `en_US.utf8`), checked in CI; tables for other libc locales can be
  generated with `tools/`.
- AllPairs prefix filter, PPJoin position filter with early-stopping
  comparison, and threads.
- `tools/check-pg.sh` to diff against your own Postgres, and `bench/` to
  reproduce the benchmarks.
