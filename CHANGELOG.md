# Changelog

## 0.2.0 (2026-11-29)

- On PyPI: `pip install snarlik` installs the binary, and the `snarlik`
  Python module runs it (`self_join`, `find_snarlik_bin`). Wheels for Linux
  (x86-64, ARM64; glibc and musl), macOS 11+ and Windows.
- macOS release binaries run on macOS 11 and up, not only the newest.

## 0.1.0 (2026-11-29)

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
