"""Generate a synthetic list of titles with near-duplicates, for benchmarks.

    python3 bench/gen_names.py [ROWS] [SEED] > names.tsv

Prints id<TAB>title rows in COPY text format. Words follow a Zipf curve, and
filler words (the, podcast, show) are common, as in real catalogues. About one
row in ten is an edited copy of an earlier one: different case, punctuation,
a typo, a word added or dropped. Some words are Swedish, German, French,
Cyrillic or Japanese, so non-ASCII trigrams are exercised too. The same
ROWS and SEED always give the same file.
"""

import random
import sys

rows = int(sys.argv[1]) if len(sys.argv) > 1 else 200_000
rng = random.Random(int(sys.argv[2]) if len(sys.argv) > 2 else 1)

COMMON = ["the", "podcast", "show", "with", "and", "of", "daily", "radio",
          "talk", "news", "pod", "hour", "live", "official", "my", "a"]
ONSETS = list("bcdfghjklmnprstvwz") + ["br", "ch", "kr", "sh", "st", "th", "tr"]
VOWELS = ["a", "e", "i", "o", "u", "ai", "ou", "ee"]
CODAS = ["", "", "n", "r", "s", "t", "l", "ck", "ng"]
FOREIGN = ["på", "väg", "källa", "över", "straße", "grüße", "für", "été",
           "café", "naïve", "новости", "разговор", "подкаст", "ラジオ", "ニュース",
           "はなし", "ångest", "fjäril", "mörker"]


def word() -> str:
    return "".join(rng.choice(ONSETS) + rng.choice(VOWELS) + rng.choice(CODAS)
                   for _ in range(rng.choice([1, 2, 2, 3])))


vocab = FOREIGN + sorted({word() for _ in range(150_000)})
rng.shuffle(vocab)
cum = []
total = 0.0
for rank in range(len(vocab)):
    total += 1 / (rank + 1) ** 0.9
    cum.append(total)


def title() -> str:
    words = rng.choices(vocab, cum_weights=cum, k=rng.choice([2, 2, 3, 3, 4, 5]))
    if rng.random() < 0.4:  # at most one filler word
        words.insert(rng.randrange(len(words) + 1), rng.choice(COMMON))
    t = " ".join(words)
    return t.title() if rng.random() < 0.6 else t


def edit(t: str) -> str:
    kind = rng.randrange(6)
    if kind == 0:
        return t.upper() if rng.random() < 0.5 else t.lower()
    if kind == 1:
        return t + rng.choice(["!", "?", " -", ":", " (official)", " podcast"])
    if kind == 2 and len(t) > 3:  # typo
        i = rng.randrange(len(t))
        return t[:i] + rng.choice("aeiourstn") + t[i + 1:]
    if kind == 3:
        return rng.choice(COMMON).title() + " " + t
    if kind == 4 and " " in t:
        words = t.split()
        del words[rng.randrange(len(words))]
        return " ".join(words)
    return t.replace(" ", rng.choice([" ", "-", " & ", ", "]), 1)


titles: list[str] = []
out = sys.stdout
for i in range(rows):
    t = edit(rng.choice(titles)) if titles and rng.random() < 0.1 else title()
    titles.append(t)
    out.write(f"{i + 1}\t{t}\n")
