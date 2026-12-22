#!/usr/bin/env python3
"""tools/ts-check.py の集計を合成した TS で検査する。

    python3 -I tests/test_ts_check.py
"""

import contextlib
import importlib.util
import io
import json
import os
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location("ts_check", os.path.join(ROOT, "tools", "ts-check.py"))
ts_check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ts_check)


def packet(pid, cc, pcr_seconds=None, tei=False, discontinuity=False, pcr_ticks=None):
    if pcr_ticks is not None:
        pcr_seconds = pcr_ticks / 90000
    b1 = (0x80 if tei else 0) | ((pid >> 8) & 0x1F)
    if pcr_seconds is None and not discontinuity:
        return bytes([0x47, b1, pid & 0xFF, 0x10 | cc]) + b"\xff" * 184
    af = bytearray([7, (0x80 if discontinuity else 0) | (0x10 if pcr_seconds is not None else 0)])
    if pcr_seconds is not None:
        base = int(round(pcr_seconds * 90000)) & ((1 << 33) - 1)
        af += bytes([(base >> 25) & 0xFF, (base >> 17) & 0xFF, (base >> 9) & 0xFF, (base >> 1) & 0xFF,
                     ((base & 1) << 7) | 0x7E, 0])
    else:
        af += b"\xff" * 6
    return bytes([0x47, b1, pid & 0xFF, 0x30 | cc]) + bytes(af) + b"\xff" * (184 - len(af))


def stream(seconds=20, errors_at=(), tei_at=(), garbage_at=None, garbage_after_data_at=None, bad_pcr_at=None):
    """0.1 秒ごとに PCR (PID 0x100)、データ (PID 0x111)、null の 3 パケットを並べる。

    errors_at の時刻（0.1 秒単位）でデータの CC を飛ばし、tei_at でデータに TEI を立てる。
    garbage_at は null の直後、garbage_after_data_at はデータの直後にゴミを入れる。
    bad_pcr_at では PCR パケットに TEI を立て、PCR を壊す（約 95,000 秒先）。
    """
    out = bytearray()
    cc = {0x100: 0, 0x111: 0}
    for t in range(seconds * 10):
        sec = t / 10
        if bad_pcr_at == t:
            out += packet(0x100, cc[0x100], pcr_seconds=95000.0, tei=True)
        else:
            out += packet(0x100, cc[0x100], pcr_seconds=sec)
        cc[0x100] = (cc[0x100] + 1) & 0xF
        if t in errors_at:
            cc[0x111] = (cc[0x111] + 3) & 0xF
        out += packet(0x111, cc[0x111], tei=t in tei_at)
        cc[0x111] = (cc[0x111] + 1) & 0xF
        if garbage_after_data_at == t:
            out += b"\x00" * 50
        out += packet(0x1FFF, 0)
        if garbage_at == t:
            out += b"\x00" * 50
    return bytes(out)


def write_ts(data):
    with tempfile.NamedTemporaryFile(suffix=".ts", delete=False) as f:
        f.write(data)
        return f.name


def run(name, data, expect, expect_seconds=None):
    path = write_ts(data)
    try:
        r = ts_check.analyze(path, 10.0, expect_seconds)
    finally:
        os.unlink(path)
    got = {"head_cc": r["head"]["cc_errors"], "steady_cc": r["steady"]["cc_errors"],
           "head_tei": r["head"]["tei"], "steady_tei": r["steady"]["tei"], "sync_losses": r["sync_losses"],
           "head_sync": r["head"]["sync_losses"], "steady_sync": r["steady"]["sync_losses"],
           "packets": r["packets"], "warnings": len(r["warnings"]), "seconds": r["duration_seconds"]}
    ok = all(got[k] == v for k, v in expect.items())
    print("%s - %s %s" % ("ok  " if ok else "FAIL", name, "" if ok else "got %s expected %s" % (got, expect)))
    return ok


def run_main(name, files, args, expect_status, expect_total=None):
    """main() を呼び、終了コードと JSON の合計を確かめる。"""
    paths = [write_ts(d) for d in files]
    out_json = write_ts(b"")
    try:
        with contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()) as err:
            status = ts_check.main(args + ["--json", out_json] + paths)
        result = json.load(open(out_json))
    finally:
        for p in paths + [out_json]:
            os.unlink(p)
    ok = status == expect_status and "TOTAL" in out.getvalue()
    if expect_total:
        ok = ok and all(result["total"][k] == v for k, v in expect_total.items())
    if expect_status:
        ok = ok and "warning:" in err.getvalue()
    print("%s - %s %s" % ("ok  " if ok else "FAIL", name,
                          "" if ok else "exit %d, total %s, stderr %r" % (status, result["total"], err.getvalue())))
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
        # 先頭に PID の化けた TEI パケット（PCR 付き）があっても、時刻は正しい PCR で測る
        run("tei-first-pcr", packet(0x0123, 0, pcr_seconds=0.0, tei=True) + stream(errors_at=(150, 160)),
            {"head_cc": 0, "steady_cc": 2, "head_tei": 1, "warnings": 0}),
        # 途中の TEI パケットの壊れた PCR で時刻が飛ばない
        run("tei-corrupt-pcr", stream(errors_at=(50,), bad_pcr_at=30),
            {"head_cc": 1, "steady_cc": 0, "head_tei": 1, "seconds": 19.9}),
        # データパケットの直後のゴミで、手前の正常なパケットを捨てない（CC エラーを水増ししない）
        run("garbage-after-data", stream(garbage_after_data_at=130),
            {"sync_losses": 1, "steady_sync": 1, "head_sync": 0, "steady_cc": 0, "packets": 600}),
        run("sync-loss-head", stream(garbage_at=30), {"head_sync": 1, "steady_sync": 0, "head_cc": 0}),
        run("sync-loss-at-start", b"\x00" * 30 + stream(), {"head_sync": 1, "packets": 600, "head_cc": 0}),
        # 録画の失敗を「エラー 0 件」と取り違えない
        run("empty-file", b"", {"packets": 0, "warnings": 1}),
        run("no-pcr", b"".join(packet(0x111, i & 0xF) for i in range(100)), {"packets": 100, "warnings": 1}),
        run("too-short", stream(seconds=20), {"warnings": 1}, expect_seconds=60),
        run("long-enough", stream(seconds=20), {"warnings": 0}, expect_seconds=20),
        run_main("main-total", [stream(errors_at=(5,)), stream(errors_at=(150,), tei_at=(160,))], [], 0,
                 {"packets": 1200, "head_cc": 1, "steady_cc": 1, "steady_tei": 1}),
        run_main("main-empty-fails", [stream(), b""], [], 1),
        run_main("main-short-fails", [stream(seconds=20)], ["--expect-seconds", "60"], 1),
    ]
    print("\n%d passed, %d failed" % (sum(results), len(results) - sum(results)))
    return 0 if all(results) else 1


if __name__ == "__main__":
    sys.exit(main())
