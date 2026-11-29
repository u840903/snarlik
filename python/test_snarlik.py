"""Checks an installed snarlik wheel: python3 python/test_snarlik.py"""

import os

import snarlik

assert os.access(snarlik.find_snarlik_bin(), os.X_OK)
assert snarlik.self_join(["The Daily", "the daily!", "Daily Show"], threshold=0.85) == [(0, 1, 1.0)]
# COPY escapes and NULLs survive the trip.
tricky = ["a\tb\\c\nd", None, "a\tb\\c\nd", None]
assert snarlik.self_join(tricky, threshold=1, threads=1) == [(0, 2, 1.0)]
assert snarlik.self_join([], threshold=0.5) == []
try:
    snarlik.self_join(["x"], threshold=0)
except ValueError:
    pass
else:
    raise AssertionError("threshold 0 accepted")
print("ok")
