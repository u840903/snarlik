-- Ask Postgres how pg_trgm treats every Unicode codepoint:
--   word:  does pg_trgm count it as part of a word? ('a' || c || 'a' is one
--          word with 4 trigrams if so, two words "a" with 2 trigrams if not)
--   lower: what lower() turns it into, as hex codepoints
-- Only the libc locale provider works: ICU lowercases some characters to
-- several, and by context (Greek final sigma), which a per-codepoint table
-- can't hold.
-- Run with: psql -tA -F $'\t' -f tools/pgchars.sql > pgchars.tsv
SELECT cp,
       array_length(show_trgm('a' || chr(cp) || 'a'), 1) > 2 AS word,
       (SELECT string_agg(to_hex(ascii(c)), ' ')
          FROM regexp_split_to_table(lower(chr(cp)), '') c) AS lower
FROM generate_series(1, 1114111) cp
WHERE cp NOT BETWEEN 55296 AND 57343  -- surrogates
ORDER BY cp;
