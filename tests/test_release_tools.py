#!/usr/bin/env python3
"""tools/compare-build-info.py と tools/make-release-notes.py を検査する。

    python3 -I tests/test_release_tools.py
"""

import copy
import json
import os
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
INFO = {"dsm_version": "7.4", "platform": "geminilake", "kernel_release": "4.4.302+",
        "compiler": "x86_64-pc-linux-gnu-gcc (GCC) 12.2.0", "px4_drv": {"commit": "a" * 40},
        "artifacts": {"px4_drv.ko": {"vermagic": "4.4.302+ SMP mod_unload ", "sha256": "b" * 64}}}


def run(args):
    return subprocess.run([sys.executable, "-I"] + args, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          universal_newlines=True)


def main():
    results = []

    def check(name, ok):
        results.append(ok)
        print("%s - %s" % ("ok  " if ok else "FAIL", name))

    with tempfile.TemporaryDirectory() as tmp:
        a = os.path.join(tmp, "a.json")
        b = os.path.join(tmp, "b.json")
        json.dump(INFO, open(a, "w"))
        cases = [
            ("identical", INFO, 0, "SHA-256 identical"),
            ("other sha256 only", {**INFO, "artifacts": {"px4_drv.ko": {**INFO["artifacts"]["px4_drv.ko"], "sha256": "c" * 64}}},
             0, "differs"),
            ("other vermagic", {**INFO, "artifacts": {"px4_drv.ko": {**INFO["artifacts"]["px4_drv.ko"], "vermagic": "4.4.180+ SMP "}}},
             1, "MISMATCH"),
            ("other kernel", {**INFO, "kernel_release": "4.4.180+"}, 1, "MISMATCH"),
            ("other px4_drv commit", {**INFO, "px4_drv": {"commit": "0" * 40}}, 1, "MISMATCH"),
            ("missing compiler", {k: v for k, v in INFO.items() if k != "compiler"}, 1, "compiler: missing"),
            ("empty kernel", {**INFO, "kernel_release": ""}, 1, "kernel_release: missing"),
        ]
        for name, other, code, text in cases:
            json.dump(other, open(b, "w"))
            p = run([os.path.join(ROOT, "tools", "compare-build-info.py"), a, b])
            check("compare: " + name, p.returncode == code and text in p.stdout)
        # 両方に同じ項目が無くても一致とはしない（vermagic だけの JSON 同士）
        only_vermagic = {"artifacts": {"px4_drv.ko": {"vermagic": INFO["artifacts"]["px4_drv.ko"]["vermagic"]}}}
        json.dump(only_vermagic, open(a, "w"))
        json.dump(only_vermagic, open(b, "w"))
        p = run([os.path.join(ROOT, "tools", "compare-build-info.py"), a, b])
        check("compare: both missing the same keys", p.returncode == 1 and "dsm_version: missing" in p.stdout)
        json.dump(INFO, open(a, "w"))

        dist = os.path.join(tmp, "dist")
        os.makedirs(dist)
        for dsm, ok in (("7.3", True), ("7.4", False)):
            info = copy.deepcopy(INFO)
            info["dsm_version"] = dsm
            json.dump(info, open(os.path.join(dist, "build-info-dsm%s-geminilake.json" % dsm), "w"))
            json.dump({"ok": ok}, open(os.path.join(dist, "module-check-dsm%s-geminilake.json" % dsm), "w"))
        p = run([os.path.join(ROOT, "tools", "make-release-notes.py"), dist, "v1.2.3", "owner/repo"])
        out = p.stdout
        check("notes: rows for each target", p.returncode == 0 and "`px4_drv-dsm7.3-geminilake.ko`" in out
              and "`px4_drv-dsm7.4-geminilake.ko`" in out)
        check("notes: CI result and real-device status", "| 7.3 | 合格" in out and "| 7.4 | 不合格" in out and "未確認" in out)
        check("notes: placeholders replaced", "@" not in out.replace("@v", "") and "px4_drv-synology-v1.2.3-source.tar.gz" in out
              and "owner/repo" in out)
        empty = os.path.join(tmp, "empty")
        os.makedirs(empty)
        p = run([os.path.join(ROOT, "tools", "make-release-notes.py"), empty, "v1", "o/r"])
        check("notes: fails without build info", p.returncode != 0)

    print("\n%d passed, %d failed" % (sum(results), len(results) - sum(results)))
    return 0 if all(results) else 1


if __name__ == "__main__":
    sys.exit(main())
