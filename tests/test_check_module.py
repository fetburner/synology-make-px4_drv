#!/usr/bin/env python3
"""tools/check-module.py が対象の取り違えや欠落を検出することを、合成した ELF で検査する。

    python3 -I tests/test_check_module.py
"""

import hashlib
import json
import os
import struct
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CHECK = os.path.join(ROOT, "tools", "check-module.py")

VERMAGIC = "4.4.302+ SMP mod_unload "
CONFIG = "CONFIG_X86=y\nCONFIG_X86_64=y\nCONFIG_SMP=y\nCONFIG_MODULE_UNLOAD=y\n# CONFIG_MODVERSIONS is not set\n"
SYMVERS = "0x00000000\tprintk\tvmlinux\tEXPORT_SYMBOL\n0x00000000\tusb_register_driver\tvmlinux\tEXPORT_SYMBOL_GPL\n"


def make_elf(machine=62, vermagic=VERMAGIC, undefined=("printk", "usb_register_driver"),
             name="px4_drv", versions=False, pad=20000, this_module_name=None):
    """64 ビット・リトルエンディアンの再配置可能 ELF を組み立てる。

    name を None にすると .modinfo に name= を入れない（4.x のカーネルと同じ）。
    this_module_name を指定すると .gnu.linkonce.this_module にその名前を入れる。
    """
    modinfo = b"license=GPL v2\0" + ("vermagic=%s\0" % vermagic).encode()
    if name is not None:
        modinfo += ("name=%s\0" % name).encode()
    strtab = b"\0"
    syms = [struct.pack("<IBBHQQ", 0, 0, 0, 0, 0, 0)]
    for s in undefined:
        off = len(strtab)
        strtab += s.encode() + b"\0"
        syms.append(struct.pack("<IBBHQQ", off, (1 << 4), 0, 0, 0, 0))  # GLOBAL, UNDEF
    symtab = b"".join(syms)
    names = [".modinfo", ".symtab", ".strtab", ".text"] + (["__versions"] if versions else []) \
        + ([".gnu.linkonce.this_module"] if this_module_name is not None else []) + [".shstrtab"]
    shstr = b"\0"
    name_off = {}
    for n in names:
        name_off[n] = len(shstr)
        shstr += n.encode() + b"\0"
    bodies = {".modinfo": modinfo, ".symtab": symtab, ".strtab": strtab, ".text": b"\x90" * pad,
              "__versions": b"\0" * 64, ".shstrtab": shstr,
              ".gnu.linkonce.this_module": b"\0" * 24 + (this_module_name or "").encode().ljust(56, b"\0") + b"\0" * 64}
    types = {".modinfo": 1, ".symtab": 2, ".strtab": 3, ".text": 1, "__versions": 1, ".shstrtab": 3,
             ".gnu.linkonce.this_module": 1}

    data = bytearray(64)
    offsets = {}
    for n in names:
        offsets[n] = len(data)
        data += bodies[n]
    while len(data) % 8:
        data += b"\0"
    shoff = len(data)
    sh = [struct.pack("<IIQQQQIIQQ", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)]
    idx = {n: i + 1 for i, n in enumerate(names)}
    for n in names:
        link = idx[".strtab"] if n == ".symtab" else 0
        entsize = 24 if n == ".symtab" else 0
        sh.append(struct.pack("<IIQQQQIIQQ", name_off[n], types[n], 0, 0, offsets[n], len(bodies[n]), link, 1, 1, entsize))
    data += b"".join(sh)
    ident = b"\x7fELF" + bytes([2, 1, 1, 0]) + b"\0" * 8
    hdr = ident + struct.pack("<HHIQQQIHHHHHH", 1, machine, 1, 0, 0, shoff, 0, 64, 0, 0, 64, len(sh), idx[".shstrtab"])
    data[:64] = hdr
    return bytes(data)


def run_case(tmp, name, ko=None, release="4.4.302+", config=CONFIG, symvers=SYMVERS,
             dsm="7.4", info_overrides=None, info_vermagic=VERMAGIC, expect_ok=True):
    d = os.path.join(tmp, name)
    target = os.path.join(d, "target")
    os.makedirs(target)
    ko_bytes = make_elf() if ko is None else ko
    ko_path = os.path.join(d, "px4_drv.ko")
    with open(ko_path, "wb") as f:
        f.write(ko_bytes)
    if release is not None:
        open(os.path.join(target, "kernel.release"), "w").write(release + "\n")
    if config is not None:
        open(os.path.join(target, ".config"), "w").write(config)
    if symvers is not None:
        open(os.path.join(target, "Module.symvers"), "w").write(symvers)
    info = {"dsm_version": "7.4", "ksrc": "/x/DSM-7.4/build", "kernel_release": "4.4.302+",
            "artifacts": {"px4_drv.ko": {"vermagic": info_vermagic, "sha256": hashlib.sha256(ko_bytes).hexdigest()}}}
    for k, v in (info_overrides or {}).items():
        info[k] = v
    info_path = os.path.join(d, "build-info.json")
    json.dump(info, open(info_path, "w"))
    out_json = os.path.join(d, "result.json")
    md = os.path.join(d, "summary.md")
    p = subprocess.run([sys.executable, "-I", CHECK, "--ko", ko_path, "--target", target, "--dsm", dsm,
                        "--build-info", info_path, "--json", out_json, "--markdown", md, "--title", name],
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True)
    ok = p.returncode == 0
    result = json.load(open(out_json)) if os.path.exists(out_json) else None
    summary = open(md, encoding="utf-8").read() if os.path.exists(md) else ""
    passed = (ok == expect_ok and result is not None and result["ok"] == ok
              and ("| CI での検査 | %s |" % ("PASS" if ok else "FAIL")) in summary and "実機での確認 | 未確認" in summary)
    print("%s - %s (exit %d, expected %s)" % ("ok  " if passed else "FAIL", name, p.returncode,
                                              "pass" if expect_ok else "fail"))
    if not passed:
        print(p.stdout)
    return passed


def main():
    results = []
    with tempfile.TemporaryDirectory() as tmp:
        results.append(run_case(tmp, "matching-target"))
        results.append(run_case(tmp, "no-symvers", symvers=None))
        results.append(run_case(tmp, "wrong-arch", ko=make_elf(machine=183), expect_ok=False))
        results.append(run_case(tmp, "other-kernel-release", release="4.4.180+", expect_ok=False,
                                info_overrides={"kernel_release": "4.4.180+"}))
        results.append(run_case(tmp, "vermagic-config-differs", expect_ok=False,
                                config=CONFIG.replace("# CONFIG_MODVERSIONS is not set", "CONFIG_MODVERSIONS=y")))
        results.append(run_case(tmp, "modversions-with-versions", ko=make_elf(vermagic=VERMAGIC + "modversions ", versions=True),
                                config=CONFIG.replace("# CONFIG_MODVERSIONS is not set", "CONFIG_MODVERSIONS=y"),
                                info_vermagic=VERMAGIC + "modversions "))
        results.append(run_case(tmp, "modversions-without-versions", ko=make_elf(vermagic=VERMAGIC + "modversions "),
                                config=CONFIG.replace("# CONFIG_MODVERSIONS is not set", "CONFIG_MODVERSIONS=y"),
                                info_vermagic=VERMAGIC + "modversions ", expect_ok=False))
        results.append(run_case(tmp, "missing-symbol", ko=make_elf(undefined=("printk", "usb_register_driver", "new_api")),
                                expect_ok=False))
        results.append(run_case(tmp, "wrong-dsm", dsm="7.3", expect_ok=False))
        results.append(run_case(tmp, "build-info-sha", info_overrides={"artifacts": {"px4_drv.ko": {"vermagic": VERMAGIC, "sha256": "0" * 64}}},
                                expect_ok=False))
        results.append(run_case(tmp, "wrong-name", ko=make_elf(name="other"), expect_ok=False))
        results.append(run_case(tmp, "name-in-struct-module", ko=make_elf(name=None, this_module_name="px4_drv")))
        results.append(run_case(tmp, "wrong-name-in-struct-module", ko=make_elf(name=None, this_module_name="other"),
                                expect_ok=False))
        results.append(run_case(tmp, "no-name", ko=make_elf(name=None), expect_ok=False))
        results.append(run_case(tmp, "too-small", ko=make_elf(pad=10), expect_ok=False))
        results.append(run_case(tmp, "not-elf", ko=b"x" * 40000, expect_ok=False))
        results.append(run_case(tmp, "no-config", config=None, expect_ok=False))
        results.append(run_case(tmp, "no-release", release=None, expect_ok=False))
    passed = sum(results)
    print("\n%d passed, %d failed" % (passed, len(results) - passed))
    return 0 if passed == len(results) else 1


if __name__ == "__main__":
    sys.exit(main())
