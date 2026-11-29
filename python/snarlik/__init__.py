"""snarlik: every pair of near-identical strings, scored as pg_trgm does.

The wheel carries the snarlik binary; this module runs it.

    >>> import snarlik
    >>> snarlik.self_join(["The Daily", "the daily!", "Daily Show"], threshold=0.85)
    [(0, 1, 1.0)]
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import sysconfig
from collections.abc import Sequence

__all__ = ["find_snarlik_bin", "self_join"]

_EXE = "snarlik" + (".exe" if sys.platform == "win32" else "")
_NULL = "\\N"
_ESCAPES = str.maketrans({"\\": "\\\\", "\t": "\\t", "\n": "\\n", "\r": "\\r"})


def find_snarlik_bin() -> str:
    """Path of the snarlik binary this package installed."""
    schemes = [sysconfig.get_default_scheme()]
    user = sysconfig.get_preferred_scheme("user")
    if user not in schemes:
        schemes.append(user)
    for scheme in schemes:
        path = os.path.join(sysconfig.get_path("scripts", scheme), _EXE)
        if os.path.isfile(path):
            return path
    # Installed with --target or --prefix: bin/ next to the package's root.
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    for path in (os.path.join(root, "bin", _EXE), shutil.which(_EXE)):
        if path and os.path.isfile(path):
            return path
    raise FileNotFoundError(f"the {_EXE} binary isn't installed next to this package")


def self_join(
    texts: Sequence[str | None], threshold: float = 0.3, threads: int | None = None
) -> list[tuple[int, int, float]]:
    """Every pair (i, j, similarity) of texts whose pg_trgm similarity is at
    least threshold, with i < j indexes into texts and the score Postgres's
    similarity() gives. None entries are skipped, like NULL. Pairs come in
    no particular order. threads: at most one per CPU, the default."""
    if not 0 < threshold <= 1:
        raise ValueError(f"threshold must be in (0, 1], got {threshold}")
    rows = "".join(
        f"{i}\t{_NULL if t is None else t.translate(_ESCAPES)}\n" for i, t in enumerate(texts)
    )
    args = [find_snarlik_bin(), "-t", repr(float(threshold))]
    if threads is not None:
        args += ["-j", str(threads)]
    out = subprocess.run(args, input=rows.encode(), capture_output=True, check=False)
    if out.returncode != 0:
        raise RuntimeError(f"snarlik failed: {out.stderr.decode(errors='replace').strip()}")
    pairs = []
    for line in out.stdout.splitlines():
        a, b, sim = line.split(b"\t")
        i, j = int(a), int(b)
        pairs.append((i, j, float(sim)) if i < j else (j, i, float(sim)))
    return pairs
