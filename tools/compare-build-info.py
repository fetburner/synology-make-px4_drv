#!/usr/bin/env python3
"""配布する .ko の build-info.json と、ソース一式から再ビルドした build-info.json を照合する。

    python3 -I tools/compare-build-info.py RELEASED.json REBUILT.json [--markdown FILE]

DSM バージョン・プラットフォーム・カーネルリリース・コンパイラ・px4_drv のコミット・vermagic が
一致しなければ（どちらかに無い場合も）終了コード 1。SHA-256 の一致（ビット単位で再現できたか）は結果として表示する。
"""

import argparse
import json
import sys

KEYS = ("dsm_version", "platform", "kernel_release", "compiler")


def _get(d, *path):
    for k in path:
        d = d.get(k) if isinstance(d, dict) else None
    return d


def compare(a, b):
    """照合する項目は、両方にあって空でなく、一致していなければならない（無い項目は不一致とする）。"""
    problems = []
    for path in [(k,) for k in KEYS] + [("px4_drv", "commit"), ("artifacts", "px4_drv.ko", "vermagic")]:
        va, vb = _get(a, *path), _get(b, *path)
        name = ".".join(path)
        if va in (None, "") or vb in (None, ""):
            problems.append("%s: missing (%r, %r)" % (name, va, vb))
        elif va != vb:
            problems.append("%s: %r != %r" % (name, va, vb))
    sa, sb = _get(a, "artifacts", "px4_drv.ko", "sha256"), _get(b, "artifacts", "px4_drv.ko", "sha256")
    identical = bool(sa) and sa == sb
    return problems, identical, _get(a, "artifacts", "px4_drv.ko", "vermagic")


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
