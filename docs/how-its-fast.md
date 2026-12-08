# How it's fast

Postgres's trigram index answers "which rows share any trigram with this
one?" For common trigrams such as `pod` or `the` that is a large share of the
table, and every hit gets its similarity computed.

snarlik avoids nearly all of that work:

- **Prefix filter** (AllPairs; Bayardo, Ma and Srikant, 2007). Trigrams are
  ranked rarest first and records sorted smallest first. A record of *n*
  trigrams can only reach threshold *t* with a record that shares one of its
  first *n − ⌈t·n⌉ + 1* trigrams, so only those are indexed and looked up,
  and records too small to reach *t* are skipped.
- **Position filter** (PPJoin; Xiao et al., 2008). Where two records' first
  shared trigram sits caps how many they can share in all. Most candidates
  fail that test and are never compared; the rest are compared from that
  trigram on, and the comparison stops as soon as the pair can no longer
  reach *t*.
- **Threads.** Each record looks up the finished index on its own, so the
  records are split across all CPUs (`-j` to choose how many).

The filters use the same float4 arithmetic as the final score, so they never
drop a pair Postgres would return.
