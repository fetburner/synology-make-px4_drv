#!/usr/bin/env python3
"""tools/ts-check.py の集計を合成した TS で検査する。

    python3 -I tests/test_ts_check.py
"""

import importlib.util
import os
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location("ts_check", os.path.join(ROOT, "tools", "ts-check.py"))
ts_check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ts_check)


def packet(pid, cc, pcr_seconds=None, tei=False, discontinuity=False):
    b1 = (0x80 if tei else 0) | ((pid >> 8) & 0x1F)
    if pcr_seconds is None and not discontinuity:
        return bytes([0x47, b1, pid & 0xFF, 0x10 | cc]) + b"\xff" * 184
    af = bytearray([7, (0x80 if discontinuity else 0) | (0x10 if pcr_seconds is not None else 0)])
    if pcr_seconds is not None:
        base = int(pcr_seconds * 90000)
        af += bytes([(base >> 25) & 0xFF, (base >> 17) & 0xFF, (base >> 9) & 0xFF, (base >> 1) & 0xFF,
                     ((base & 1) << 7) | 0x7E, 0])
    else:
        af += b"\xff" * 6
    return bytes([0x47, b1, pid & 0xFF, 0x30 | cc]) + bytes(af) + b"\xff" * (184 - len(af))


def stream(seconds=20, errors_at=(), tei_at=(), garbage_at=None):
    out = bytearray()
    cc = {0x100: 0, 0x111: 0}
    for t in range(seconds * 10):
        sec = t / 10
        out += packet(0x100, cc[0x100], pcr_seconds=sec)
        cc[0x100] = (cc[0x100] + 1) & 0xF
        if t in errors_at:
            cc[0x111] = (cc[0x111] + 3) & 0xF
        out += packet(0x111, cc[0x111], tei=t in tei_at)
        cc[0x111] = (cc[0x111] + 1) & 0xF
        out += packet(0x1FFF, 0)
        if garbage_at == t:
            out += b"\x00" * 50
    return bytes(out)


def run(name, data, expect):
    with tempfile.NamedTemporaryFile(suffix=".ts", delete=False) as f:
        f.write(data)
        path = f.name
    try:
        r = ts_check.analyze(path, 10.0)
    finally:
        os.unlink(path)
    got = {"head_cc": r["head"]["cc_errors"], "steady_cc": r["steady"]["cc_errors"],
           "head_tei": r["head"]["tei"], "steady_tei": r["steady"]["tei"], "sync_losses": r["sync_losses"]}
    ok = all(got[k] == v for k, v in expect.items())
    print("%s - %s %s" % ("ok  " if ok else "FAIL", name, "" if ok else "got %s expected %s" % (got, expect)))
    return ok


def main():
    results = [
        run("clean", stream(), {"head_cc": 0, "steady_cc": 0, "head_tei": 0, "steady_tei": 0, "sync_losses": 0}),
        run("drop-head", stream(errors_at=(5,)), {"head_cc": 1, "steady_cc": 0}),
        run("drop-steady", stream(errors_at=(150, 160)), {"head_cc": 0, "steady_cc": 2}),
        run("tei", stream(tei_at=(3, 120)), {"head_tei": 1, "steady_tei": 1, "head_cc": 0, "steady_cc": 0}),
        run("sync-loss", stream(garbage_at=130), {"sync_losses": 1, "steady_cc": 0}),
        run("duplicate-allowed", stream()[:188 * 3] + stream()[188:188 * 2] + stream()[188 * 3:],
            {"head_cc": 0}),
    ]
    print("\n%d passed, %d failed" % (sum(results), len(results) - sum(results)))
    return 0 if all(results) else 1


if __name__ == "__main__":
    sys.exit(main())
