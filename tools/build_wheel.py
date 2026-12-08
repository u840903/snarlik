#!/usr/bin/env python3
"""Package a snarlik binary and python/snarlik as a wheel for one platform.

    python3 tools/build_wheel.py zig-out/bin/snarlik macosx_11_0_arm64 dist/

The binary goes in the wheel's scripts, so installers put it on PATH and
mark it executable, and the python/snarlik module finds it there. The
version is build.zig.zon's.
"""

import base64
import hashlib
import os
import re
import sys
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def version() -> str:
    with open(os.path.join(ROOT, "build.zig.zon")) as f:
        return re.search(r'\.version = "([^"]+)"', f.read()).group(1)


def metadata(ver: str) -> str:
    with open(os.path.join(ROOT, "README.md")) as f:
        readme = f.read()
    return (
        "Metadata-Version: 2.4\n"
        "Name: snarlik\n"
        f"Version: {ver}\n"
        "Summary: Near-duplicate string finder with PostgreSQL's pg_trgm scores, no database needed\n"
        "Author: Jan K. Griffioen-Järfalk\n"
        "License-Expression: MIT\n"
        "License-File: LICENSE\n"
        "Project-URL: Homepage, https://github.com/u840903/snarlik\n"
        "Requires-Python: >=3.10\n"
        "Description-Content-Type: text/markdown\n"
        "\n" + readme
    )


def build(binary: str, tag: str, out: str) -> str:
    ver = version()
    exe = "snarlik.exe" if binary.endswith(".exe") else "snarlik"
    dist_info = f"snarlik-{ver}.dist-info"
    files = []  # (name in the wheel, bytes, executable)
    pkg = os.path.join(ROOT, "python", "snarlik")
    for name in sorted(os.listdir(pkg)):
        if name.endswith(".py") or name == "py.typed":
            with open(os.path.join(pkg, name), "rb") as f:
                files.append((f"snarlik/{name}", f.read(), False))
    with open(binary, "rb") as f:
        files.append((f"snarlik-{ver}.data/scripts/{exe}", f.read(), True))
    with open(os.path.join(ROOT, "LICENSE"), "rb") as f:
        files.append((f"{dist_info}/licenses/LICENSE", f.read(), False))
    files.append((f"{dist_info}/METADATA", metadata(ver).encode(), False))
    wheel = f"Wheel-Version: 1.0\nGenerator: snarlik build_wheel.py\nRoot-Is-Purelib: false\n"
    wheel += "".join(f"Tag: py3-none-{t}\n" for t in tag.split("."))
    files.append((f"{dist_info}/WHEEL", wheel.encode(), False))

    record = []
    for name, data, _ in files:
        digest = base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=").decode()
        record.append(f"{name},sha256={digest},{len(data)}\n")
    record.append(f"{dist_info}/RECORD,,\n")

    os.makedirs(out, exist_ok=True)
    path = os.path.join(out, f"snarlik-{ver}-py3-none-{tag}.whl")
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        for name, data, executable in files + [(f"{dist_info}/RECORD", "".join(record).encode(), False)]:
            info = zipfile.ZipInfo(name, date_time=(2020, 1, 1, 0, 0, 0))
            info.external_attr = (0o100755 if executable else 0o100644) << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            z.writestr(info, data)
    return path


if __name__ == "__main__":
    if len(sys.argv) != 4:
        sys.exit(__doc__)
    print(build(*sys.argv[1:]))
