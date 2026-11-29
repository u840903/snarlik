#!/usr/bin/env bash
# Checks snarlik against Postgres: the same rows through pg_trgm's % self-join
# (tools/pg-pairs.sh) and through snarlik, pairs and scores diffed.
#
#   PSQL="psql mydb" tools/check-pg.sh ROWS.tsv [THRESHOLD]
#
# ROWS.tsv is id<TAB>text in COPY text format. PSQL can be any command that
# runs psql, e.g. "docker compose exec -T db psql -U me mydb". Needs pg_trgm
# installed there. Exits 1 if anything differs.
set -euo pipefail

if [ $# -lt 1 ]; then
  echo "usage: [PSQL=...] $0 ROWS.tsv [THRESHOLD]" >&2
  exit 2
fi
here=$(cd "$(dirname "$0")" && pwd)
rows=$1
threshold=${2:-0.3}
snarlik=${SNARLIK:-$here/../zig-out/bin/snarlik}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Both sides print pairs as (earlier row, later row); sort to compare.
"$here/pg-pairs.sh" "$rows" "$threshold" | LC_ALL=C sort > "$tmp/pg"
"$snarlik" -t "$threshold" "$rows" | LC_ALL=C sort > "$tmp/snarlik"
echo "postgres: $(wc -l < "$tmp/pg" | tr -d ' ') pairs, snarlik: $(wc -l < "$tmp/snarlik" | tr -d ' ') pairs"
if diff "$tmp/pg" "$tmp/snarlik" > "$tmp/diff"; then
  echo "identical"
else
  echo "DIFFERENT (< postgres only, > snarlik only):"
  head -20 "$tmp/diff"
  exit 1
fi
