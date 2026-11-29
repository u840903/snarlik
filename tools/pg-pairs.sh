#!/usr/bin/env bash
# Postgres's own answer: every pair of rows that pg_trgm's % operator
# matches at THRESHOLD, as id_a<TAB>id_b<TAB>similarity, earlier row first.
# Loads the rows into a temp table and builds a GIN trigram index first, as
# a self-join in a database would.
#
#   PSQL="psql mydb" tools/pg-pairs.sh ROWS.tsv THRESHOLD
#
# ROWS.tsv is id<TAB>text in COPY text format. Needs pg_trgm installed.
set -euo pipefail

if [ $# -ne 2 ] || ! [[ $2 =~ ^[0-9]*\.?[0-9]+$ ]]; then
  echo "usage: [PSQL=...] $0 ROWS.tsv THRESHOLD" >&2
  exit 2
fi
# n numbers the rows, so rows that share an id still pair up as in snarlik.
${PSQL:-psql} -X -q -v ON_ERROR_STOP=1 \
  -c "CREATE TEMP TABLE r (n serial, id text, t text)" \
  -c "\\copy r (id, t) FROM pstdin" \
  -c "CREATE INDEX ON r USING gin (t gin_trgm_ops)" \
  -c "ANALYZE r" \
  -c "SET pg_trgm.similarity_threshold = $2" \
  -c "COPY (SELECT a.id, b.id, similarity(a.t, b.t) FROM r a JOIN r b ON b.n > a.n AND a.t % b.t) TO STDOUT" \
  < "$1"
