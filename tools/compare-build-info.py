#!/usr/bin/env python3
"""配布する .ko の build-info.json と、ソース一式から再ビルドした build-info.json を照合する。

    python3 -I tools/compare-build-info.py RELEASED.json REBUILT.json [--markdown FILE]

DSM バージョン・プラットフォーム・カーネルリリース・コンパイラ・px4_drv のコミット・vermagic が
一致しなければ終了コード 1。SHA-256 の一致（ビット単位で再現できたか）は結果として表示する。
"""

import argparse
import json
import sys

KEYS = ("dsm_version", "platform", "kernel_release", "compiler")


def compare(a, b):
    problems = []
    for key in KEYS:
        if a.get(key) != b.get(key):
            problems.append("%s: %r != %r" % (key, a.get(key), b.get(key)))
    if a.get("px4_drv", {}).get("commit") != b.get("px4_drv", {}).get("commit"):
        problems.append("px4_drv commit differs")
    ka = a.get("artifacts", {}).get("px4_drv.ko", {})
    kb = b.get("artifacts", {}).get("px4_drv.ko", {})
    if not ka.get("vermagic") or ka.get("vermagic") != kb.get("vermagic"):
        problems.append("vermagic: %r != %r" % (ka.get("vermagic"), kb.get("vermagic")))
    identical = bool(ka.get("sha256")) and ka.get("sha256") == kb.get("sha256")
    return problems, identical, ka.get("vermagic")


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("released")
    ap.add_argument("rebuilt")
    ap.add_argument("--markdown")
    args = ap.parse_args(argv)
    a = json.load(open(args.released))
    b = json.load(open(args.rebuilt))
    problems, identical, vermagic = compare(a, b)
    line = "DSM %s / %s: %s; SHA-256 %s" % (
        a.get("dsm_version"), a.get("platform"),
        "vermagic matches (%r)" % vermagic if not problems else "MISMATCH: " + "; ".join(problems),
        "identical" if identical else "differs (not bit-for-bit reproducible)")
    print(line)
    if args.markdown:
        with open(args.markdown, "a", encoding="utf-8") as f:
            f.write("- %s %s\n" % ("✅" if not problems else "❌", line))
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
