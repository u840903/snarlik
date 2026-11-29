#!/usr/bin/env bash
# Times snarlik on one thread and on all of them at several thresholds, and
# prints a Markdown table. With PSQL set it also times Postgres's own
# self-join on the same rows (tools/pg-pairs.sh: loading, indexing and the
# join, run once) and checks that both find the same pairs.
#
#   bench/run.sh [ROWS.tsv]
#
# Without ROWS.tsv it generates 100,000 synthetic titles (bench/gen_names.py)
# into bench/data/. Environment:
#   THRESHOLDS  thresholds to run (default "0.9 0.8 0.7 0.6")
#   RUNS        runs per snarlik timing; the best one counts (default 3)
#   PSQL        how to reach Postgres, e.g. "psql mydb" (optional; slow)
#   SNARLIK     the binary (default zig-out/bin/snarlik)
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
snarlik=${SNARLIK:-$here/../zig-out/bin/snarlik}
thresholds=${THRESHOLDS:-0.9 0.8 0.7 0.6}
runs=${RUNS:-3}
rows=${1:-}
if [ ! -x "$snarlik" ]; then
  echo "build first: zig build -Doptimize=ReleaseFast" >&2
  exit 2
fi
if [ -z "$rows" ]; then
  rows=$here/data/names-100k.tsv
  if [ ! -f "$rows" ]; then
    mkdir -p "$here/data"
    python3 "$here/gen_names.py" 100000 1 > "$rows"
  fi
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

TIMEFORMAT=%R
# Seconds the command takes, output kept in $tmp/out and $tmp/err.
timed() {
  { time "$@" > "$tmp/out" 2> "$tmp/err"; } 2>&1
}
# Best of $runs timings.
best() {
  local b="" t
  for _ in $(seq "$runs"); do
    t=$(timed "$@")
    if [ -z "$b" ] || awk -v t="$t" -v b="$b" 'BEGIN { exit !(t < b) }'; then b=$t; fi
  done
  echo "$b"
}

cpus=$(getconf _NPROCESSORS_ONLN)
pg_head="" pg_sep=""
if [ -n "${PSQL:-}" ]; then
  pg_head=" Postgres | Same pairs |" pg_sep="---|---|"
fi
echo "$(wc -l < "$rows" | tr -d ' ') rows from $(basename "$rows"), $cpus CPUs, best of $runs"
echo
echo "| Threshold | Pairs |$pg_head snarlik, 1 thread | snarlik, $cpus threads |"
echo "|---|---|$pg_sep---|---|"
for t in $thresholds; do
  one=$(best "$snarlik" -t "$t" -j 1 "$rows")
  all=$(best "$snarlik" -t "$t" -v "$rows")
  pairs=$(sed -n 's/.* \([0-9]*\) pairs$/\1/p' "$tmp/err")
  pg_cols=""
  if [ -n "${PSQL:-}" ]; then
    LC_ALL=C sort "$tmp/out" > "$tmp/snarlik"
    pg=$(timed "$here/../tools/pg-pairs.sh" "$rows" "$t")
    LC_ALL=C sort "$tmp/out" | cmp -s - "$tmp/snarlik" && same=yes || same=NO
    pg_cols=" ${pg} s | $same |"
  fi
  echo "| $t | $pairs |$pg_cols ${one} s | ${all} s |"
done
