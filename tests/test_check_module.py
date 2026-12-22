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
             name="px4_drv", versions=False, pad=20000, this_module_name=None,
             weak_undefined=(), e_type=1, license="GPL v2", symtab_present=True):
    """64 ビット・リトルエンディアンの再配置可能 ELF を組み立てる。

    name を None にすると .modinfo に name= を入れない（4.x のカーネルと同じ）。
    this_module_name を指定すると .gnu.linkonce.this_module にその名前を入れる。
    license を None にすると license= を入れず、symtab_present を False にすると .symtab を省く。
    """
    modinfo = ("vermagic=%s\0" % vermagic).encode()
    if license is not None:
        modinfo += ("license=%s\0" % license).encode()
    if name is not None:
        modinfo += ("name=%s\0" % name).encode()
    strtab = b"\0"
    syms = [struct.pack("<IBBHQQ", 0, 0, 0, 0, 0, 0)]
    for bind, names_in_bind in ((1, undefined), (2, weak_undefined)):  # GLOBAL, WEAK
        for s in names_in_bind:
            off = len(strtab)
            strtab += s.encode() + b"\0"
            syms.append(struct.pack("<IBBHQQ", off, (bind << 4), 0, 0, 0, 0))  # UNDEF
    symtab = b"".join(syms)
    names = [".modinfo"] + ([".symtab"] if symtab_present else []) + [".strtab", ".text"] + (["__versions"] if versions else []) \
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
    hdr = ident + struct.pack("<HHIQQQIHHHHHH", e_type, machine, 1, 0, 0, shoff, 0, 64, 0, 0, 64, len(sh), idx[".shstrtab"])
    data[:64] = hdr
    return bytes(data)


def run_case(tmp, name, ko=None, release="4.4.302+", config=CONFIG, symvers=SYMVERS,
             dsm="7.4", info_overrides=None, info_vermagic=VERMAGIC, info_text=None,
             ko_missing=False, require_symvers=False, expect_fail=(), present=(), absent=()):
    """expect_fail は FAIL になるべき検査項目。空なら全項目が通ることを期待する。

    present と absent は、結果の checks に含まれるべき項目と含まれてはいけない項目。
    absent にシンボル照合の項目を指定した場合は、照合結果の JSON のキーが無いことも確かめる。
    """
    d = os.path.join(tmp, name)
    target = os.path.join(d, "target")
    os.makedirs(target)
    ko_bytes = make_elf() if ko is None else ko
    ko_path = os.path.join(d, "px4_drv.ko")
    if not ko_missing:
        with open(ko_path, "wb") as f:
            f.write(ko_bytes)
    if release is not None:
        open(os.path.join(target, "kernel.release"), "w").write(release + "\n")
    if config is not None:
        open(os.path.join(target, ".config"), "w").write(config)
    if symvers is not None:
        open(os.path.join(target, "Module.symvers"), "w").write(symvers)
    info = {"dsm_version": "7.4", "ksrc": "/x/DSM-7.4/build", "kernel_release": "4.4.302+",
            "px4_drv": {"commit": PX4DRV_COMMIT},
            "artifacts": {"px4_drv.ko": {"vermagic": info_vermagic, "sha256": hashlib.sha256(ko_bytes).hexdigest()}}}
    for k, v in (info_overrides or {}).items():
        info[k] = v
    info_path = os.path.join(d, "build-info.json")
    open(info_path, "w").write(json.dumps(info) if info_text is None else info_text)
    out_json = os.path.join(d, "result.json")
    md = os.path.join(d, "summary.md")
    p = subprocess.run([sys.executable, "-I", CHECK, "--ko", ko_path, "--target", target, "--dsm", dsm,
                        "--build-info", info_path, "--json", out_json, "--markdown", md, "--title", name]
                       + (["--require-symvers"] if require_symvers else []),
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True)
    result = json.load(open(out_json)) if os.path.exists(out_json) else None
    failed = {c["check"] for c in result["checks"] if not c["ok"]} if result else None
    listed = {c["check"] for c in result["checks"]} if result else set()
    keys = {"undefined_symbols", "missing_symbols", "missing_weak_symbols"}
    summary = open(md, encoding="utf-8").read() if os.path.exists(md) else ""
    passed = (p.returncode == (1 if expect_fail else 0) and failed == set(expect_fail)
              and result["ok"] == (not expect_fail)
              and set(present) <= listed and not set(absent) & listed
              and not (SYMBOLS in absent and keys & set(result))
              and not (SYMBOLS in present and keys - set(result))
              and ("| CI での検査 | %s |" % ("FAIL" if expect_fail else "PASS")) in summary
              and "実機での確認 | 未確認" in summary
              and (info_text is not None or ("| px4_drv | `%s` |" % PX4DRV_COMMIT) in summary))
    print("%s - %s (exit %d, expected %s)" % ("ok  " if passed else "FAIL", name, p.returncode,
                                              "fail" if expect_fail else "pass"))
    if not passed:
        print("expected failed checks: %s, got: %s" % (sorted(expect_fail), failed and sorted(failed)))
        print("expected present: %s, absent: %s, listed: %s" % (sorted(present), sorted(absent), sorted(listed)))
        print(p.stdout)
    return passed


SYMBOLS = "undefined symbols exported by target kernel"
PX4DRV_COMMIT = "3b3c5bedf0eefd87885e1c511ede20057f86130a"
MODVERSIONS_CONFIG = CONFIG.replace("# CONFIG_MODVERSIONS is not set", "CONFIG_MODVERSIONS=y")


def ko_info(ko, vermagic=VERMAGIC, sha256=None):
    return {"artifacts": {"px4_drv.ko": {"vermagic": vermagic, "sha256": sha256 or hashlib.sha256(ko).hexdigest()}}}


def main():
    results = []
    with tempfile.TemporaryDirectory() as tmp:
        def case(name, **kwargs):
            results.append(run_case(tmp, name, **kwargs))

        case("matching-target", present={"symbol table", SYMBOLS})
        case("matching-target-require-symvers", require_symvers=True)
        # x86_64 では CPU の種類を選んでも vermagic に要素は増えない
        for cpu in ("MATOM", "MCORE2", "MK8"):
            case("x86_64-%s" % cpu.lower(), config=CONFIG + "CONFIG_%s=y\n" % cpu)
        case("no-symvers", symvers=None, absent={SYMBOLS})
        case("no-symvers-required", symvers=None, require_symvers=True, expect_fail={"Module.symvers"})
        case("wrong-arch", ko=make_elf(machine=183), expect_fail={"ELF architecture"})
        case("not-relocatable", ko=make_elf(e_type=2), expect_fail={"ELF type"})
        case("no-license", ko=make_elf(license=None), expect_fail={"modinfo license"})
        case("other-kernel-release", release="4.4.180+", info_overrides={"kernel_release": "4.4.180+"},
             expect_fail={"vermagic"})
        case("vermagic-config-differs", config=MODVERSIONS_CONFIG,
             expect_fail={"vermagic", "__versions section"})
        case("modversions-with-versions", ko=make_elf(vermagic=VERMAGIC + "modversions ", versions=True),
             config=MODVERSIONS_CONFIG, info_vermagic=VERMAGIC + "modversions ")
        case("modversions-without-versions", ko=make_elf(vermagic=VERMAGIC + "modversions "),
             config=MODVERSIONS_CONFIG, info_vermagic=VERMAGIC + "modversions ",
             expect_fail={"__versions section"})
        case("missing-symbol", ko=make_elf(undefined=("printk", "usb_register_driver", "new_api")),
             expect_fail={SYMBOLS})
        case("missing-weak-symbol", ko=make_elf(weak_undefined=("optional_api",)))
        case("no-symtab", ko=make_elf(symtab_present=False), expect_fail={"symbol table"}, absent={SYMBOLS})
        case("no-symtab-without-symvers", ko=make_elf(symtab_present=False), symvers=None,
             expect_fail={"symbol table"})
        case("no-undefined-symbols", ko=make_elf(undefined=()), expect_fail={"symbol table"}, absent={SYMBOLS})
        case("only-weak-undefined-symbols", ko=make_elf(undefined=(), weak_undefined=("printk",)),
             expect_fail={"symbol table"}, absent={SYMBOLS})
        case("wrong-dsm", dsm="7.3", expect_fail={"build-info dsm_version", "build-info ksrc"})
        case("build-info-dsm-version", info_overrides={"dsm_version": "7.3"},
             expect_fail={"build-info dsm_version"})
        case("build-info-ksrc", info_overrides={"ksrc": "/x/DSM-7.3/build"}, expect_fail={"build-info ksrc"})
        case("build-info-kernel-release", info_overrides={"kernel_release": "4.4.180+"},
             expect_fail={"build-info kernel_release"})
        case("build-info-vermagic", info_vermagic="4.4.180+ SMP mod_unload ",
             expect_fail={"build-info vermagic"})
        case("build-info-sha", info_overrides=ko_info(b"", sha256="0" * 64), expect_fail={"build-info sha256"})
        case("build-info-broken", info_text="{", expect_fail={"build-info.json"})
        case("wrong-name", ko=make_elf(name="other"), expect_fail={"module name"})
        case("name-in-struct-module", ko=make_elf(name=None, this_module_name="px4_drv"))
        case("wrong-name-in-struct-module", ko=make_elf(name=None, this_module_name="other"),
             expect_fail={"module name"})
        case("no-name", ko=make_elf(name=None), expect_fail={"module name"})
        case("too-small", ko=make_elf(pad=10), expect_fail={"module size"})
        case("not-elf", ko=b"x" * 40000, expect_fail={"ELF header", "build-info vermagic"})
        case("missing-ko", ko_missing=True,
             expect_fail={"module exists", "module size", "build-info vermagic", "build-info sha256"})
        case("no-config", config=None, expect_fail={"target .config", "ELF architecture", "vermagic"})
        case("no-release", release=None,
             expect_fail={"target kernel.release", "vermagic", "build-info kernel_release"})
        # ビルドが失敗して .ko も対象の情報も出力先も無いときも、FAIL の表と結果を書き出す
        d = os.path.join(tmp, "nothing-built")
        os.makedirs(d)
        md = os.path.join(d, "summary.md")
        out_json = os.path.join(d, "out", "module-check.json")
        p = subprocess.run([sys.executable, "-I", CHECK, "--ko", os.path.join(d, "out", "px4_drv.ko"),
                            "--target", os.path.join(d, "target"), "--require-symvers", "--dsm", "7.4",
                            "--build-info", os.path.join(d, "out", "build-info.json"), "--json", out_json,
                            "--markdown", md, "--title", "nothing-built"],
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True)
        summary = open(md, encoding="utf-8").read() if os.path.exists(md) else ""
        ok = (p.returncode == 1 and os.path.exists(out_json) and json.load(open(out_json))["ok"] is False
              and "| CI での検査 | FAIL |" in summary and "Traceback" not in p.stdout)
        print("%s - nothing-built (exit %d)" % ("ok  " if ok else "FAIL", p.returncode))
        if not ok:
            print(p.stdout)
        results.append(ok)
    passed = sum(results)
    print("\n%d passed, %d failed" % (passed, len(results) - passed))
    return 0 if passed == len(results) else 1


if __name__ == "__main__":
    sys.exit(main())
