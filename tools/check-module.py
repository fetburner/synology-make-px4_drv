#!/usr/bin/env python3
"""px4_drv.ko がビルド対象のカーネルに合っているかを、ターゲットの情報と照合して検査する。

    python3 -I tools/check-module.py --ko out/px4_drv.ko --target out/target \
        --dsm 7.4 --build-info out/build-info.json --json out/module-check.json

--target には、ビルドに使ったカーネルビルドツリーから取り出した次のファイルを置く。
    kernel.release   必須。include/config/kernel.release
    .config          必須。カーネル設定（アーキテクチャと vermagic の要素を決める）
    Module.symvers   任意（--require-symvers を指定すると必須）。あれば未解決シンボルが
                     すべてカーネルの公開シンボルにあるか確かめる

検査項目
    - .ko があり、最小サイズ以上である
    - ELF の種類（再配置可能）、クラス、エンディアン、マシンが .config のアーキテクチャと一致する
    - モジュール名（.modinfo の name、無ければ struct module）が px4_drv で、.modinfo に license と vermagic があり、vermagic が .config と kernel.release から
      組み立てた値と一致する
    - シンボルテーブルがあり、未解決の GLOBAL シンボルが 1 つ以上ある（カーネルモジュールは必ず
      カーネルのシンボルを参照するため、無ければ壊れているか strip されていて照合もできない）
    - build-info.json の DSM バージョン・カーネルリリース・vermagic・SHA-256 が一致する
    - Module.symvers があれば、未解決の GLOBAL シンボルがすべて含まれる（weak はカーネルが
      未解決を許すので、含まれなくても失敗にせず記録だけする）
    - CONFIG_MODVERSIONS=y なら __versions セクションがある（有無だけを見る。CRC は照合しない）

vermagic を組み立てられるのは x86_64 だけ。32 ビット x86・arm・arm64 はアーキテクチャ固有の
要素（MODULE_ARCH_VERMAGIC）を再現していないので、正しいモジュールでも一致しないことがある。
x86_64 でも CONFIG_GCC_PLUGIN_RANDSTRUCT が有効なカーネルでは一致しない（vermagic に付く
RANDSTRUCT_PLUGIN_<ハッシュ> のハッシュは生成ヘッダーにあり、.config からは分からない）。

どれか 1 つでも失敗すれば終了コード 1。結果は --json に機械可読な形で書き出す。
外部ライブラリは使わない。
"""

import argparse
import hashlib
import json
import os
import struct
import sys

MIN_SIZE = 16 * 1024

EM = {3: "x86", 62: "x86_64", 40: "arm", 183: "aarch64"}
ET_REL = 1


class ElfError(Exception):
    pass


def read_elf(data):
    """ELF の基本情報、セクション、.modinfo、未解決シンボル（GLOBAL と weak）を返す。"""
    if len(data) < 64 or data[:4] != b"\x7fELF":
        raise ElfError("not an ELF file")
    ei_class, ei_data = data[4], data[5]
    if ei_class not in (1, 2) or ei_data not in (1, 2):
        raise ElfError("unknown ELF class or data encoding")
    end = "<" if ei_data == 1 else ">"
    is64 = ei_class == 2
    if is64:
        (e_type, e_machine, _ver, _entry, _phoff, e_shoff, _flags, _ehsize,
         _phentsize, _phnum, e_shentsize, e_shnum, e_shstrndx) = struct.unpack_from(end + "HHIQQQIHHHHHH", data, 16)
    else:
        (e_type, e_machine, _ver, _entry, _phoff, e_shoff, _flags, _ehsize,
         _phentsize, _phnum, e_shentsize, e_shnum, e_shstrndx) = struct.unpack_from(end + "HHIIIIIHHHHHH", data, 16)
    if e_shoff == 0 or e_shnum == 0 or e_shoff + e_shnum * e_shentsize > len(data):
        raise ElfError("no or truncated section header table")

    sections = []
    for i in range(e_shnum):
        off = e_shoff + i * e_shentsize
        if is64:
            name, typ, _fl, _addr, offset, size, link, _info, _align, entsize = struct.unpack_from(end + "IIQQQQIIQQ", data, off)
        else:
            name, typ, _fl, _addr, offset, size, link, _info, _align, entsize = struct.unpack_from(end + "IIIIIIIIII", data, off)
        sections.append({"name_off": name, "type": typ, "offset": offset, "size": size, "link": link, "entsize": entsize})
    if e_shstrndx >= len(sections):
        raise ElfError("invalid section name table index")

    def blob(sec):
        if sec["type"] == 8:  # SHT_NOBITS
            return b""
        if sec["offset"] + sec["size"] > len(data):
            raise ElfError("section exceeds file size")
        return data[sec["offset"]:sec["offset"] + sec["size"]]

    shstr = blob(sections[e_shstrndx])

    def cstr(table, off):
        e = table.find(b"\0", off)
        return table[off:e if e >= 0 else len(table)].decode("utf-8", "replace")

    for sec in sections:
        sec["name"] = cstr(shstr, sec["name_off"])
    by_name = {s["name"]: s for s in sections}

    modinfo = {}
    if ".modinfo" in by_name:
        for item in blob(by_name[".modinfo"]).split(b"\0"):
            if b"=" in item:
                k, v = item.split(b"=", 1)
                modinfo.setdefault(k.decode("utf-8", "replace"), v.decode("utf-8", "replace"))

    # 4.x のカーネルでは .modinfo に name= が無く、モジュール名は struct module
    # （.gnu.linkonce.this_module）の name フィールドにだけ入る
    this_module = blob(by_name[".gnu.linkonce.this_module"]) if ".gnu.linkonce.this_module" in by_name else b""

    undefined, weak_undefined = set(), set()
    symtab = next((s for s in sections if s["type"] == 2), None)  # SHT_SYMTAB
    if symtab is not None:
        strtab = blob(sections[symtab["link"]])
        st = blob(symtab)
        size = 24 if is64 else 16
        for i in range(1, len(st) // size):
            off = i * size
            if is64:
                st_name, st_info, _other, st_shndx, _value, _size = struct.unpack_from(end + "IBBHQQ", st, off)
            else:
                st_name, _value, _size, st_info, _other, st_shndx = struct.unpack_from(end + "IIIBBH", st, off)
            bind = st_info >> 4
            if st_shndx == 0 and st_name != 0 and bind in (1, 2):  # SHN_UNDEF, GLOBAL/WEAK
                name = cstr(strtab, st_name)
                if name and not name.startswith("__this_module"):
                    (undefined if bind == 1 else weak_undefined).add(name)

    return {
        "class": 64 if is64 else 32,
        "endian": "little" if ei_data == 1 else "big",
        "type": e_type,
        "machine": EM.get(e_machine, "unknown(%d)" % e_machine),
        "sections": set(by_name),
        "modinfo": modinfo,
        "this_module": this_module,
        "has_symtab": symtab is not None,
        "undefined": undefined,
        "weak_undefined": weak_undefined,
    }


def read_config(path):
    cfg = {}
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            line = line.strip()
            if line.startswith("CONFIG_") and "=" in line:
                k, v = line.split("=", 1)
                cfg[k] = v.strip('"')
    return cfg


def expected_arch(cfg):
    if cfg.get("CONFIG_X86_64") == "y":
        return {"machine": "x86_64", "class": 64, "endian": "little"}
    if cfg.get("CONFIG_X86_32") == "y" or cfg.get("CONFIG_X86") == "y":
        return {"machine": "x86", "class": 32, "endian": "little"}
    if cfg.get("CONFIG_ARM64") == "y":
        return {"machine": "aarch64", "class": 64,
                "endian": "big" if cfg.get("CONFIG_CPU_BIG_ENDIAN") == "y" else "little"}
    if cfg.get("CONFIG_ARM") == "y":
        return {"machine": "arm", "class": 32,
                "endian": "big" if cfg.get("CONFIG_CPU_BIG_ENDIAN") == "y" else "little"}
    return None


def expected_vermagic(release, cfg):
    """include/linux/vermagic.h と同じ規則で vermagic を組み立てる。

    アーキテクチャ固有の MODULE_ARCH_VERMAGIC は付けない。x86_64 では空になる
    （Linux 4.4 の arch/x86/include/asm/module.h）が、ほかのアーキテクチャには対応していない。
    """
    v = release + " "
    if cfg.get("CONFIG_SMP") == "y":
        v += "SMP "
    if cfg.get("CONFIG_PREEMPT") == "y":
        v += "preempt "
    elif cfg.get("CONFIG_PREEMPT_RT") == "y":
        v += "preempt_rt "
    if cfg.get("CONFIG_MODULE_UNLOAD") == "y":
        v += "mod_unload "
    if cfg.get("CONFIG_MODVERSIONS") == "y":
        v += "modversions "
    return v


def read_symvers(path):
    syms = set()
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            parts = line.split()
            if len(parts) >= 2:
                syms.add(parts[1])
    return syms


def write_markdown(path, title, result, release):
    lines = []
    if title:
        lines += ["### " + title, ""]
    lines += [
        "| 項目 | 結果 |",
        "| --- | --- |",
        "| CI での検査 | %s |" % ("PASS" if result["ok"] else "FAIL"),
        "| 実機での確認 | 未確認（CI の検査ではロード可否や受信品質は確認できません） |",
        "| カーネル | %s |" % (release or "?"),
        "| vermagic | `%s` |" % result.get("vermagic", "?"),
        "| px4_drv | `%s` |" % (result.get("px4_drv_commit") or "?"),
        "",
    ]
    lines += ["- %s %s: %s" % ("✅" if c["ok"] else "❌", c["check"], c["detail"]) for c in result["checks"]]
    with open(path, "a", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n\n")


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--ko", required=True)
    ap.add_argument("--target", required=True, help="kernel.release, .config, Module.symvers を置いたディレクトリ")
    ap.add_argument("--require-symvers", action="store_true", help="Module.symvers が無ければ失敗にする")
    ap.add_argument("--dsm", help="期待する DSM バージョン（build-info.json と照合）")
    ap.add_argument("--build-info", help="build-info.json")
    ap.add_argument("--json", help="結果を書き出す JSON")
    ap.add_argument("--min-size", type=int, default=MIN_SIZE)
    ap.add_argument("--markdown", help="結果の表を Markdown で追記するファイル（GitHub Actions の $GITHUB_STEP_SUMMARY など）")
    ap.add_argument("--title", default="", help="--markdown の見出し")
    args = ap.parse_args(argv)

    checks = []

    def check(name, ok, detail=""):
        checks.append({"check": name, "ok": bool(ok), "detail": detail})
        print("%s %s%s" % ("ok  " if ok else "FAIL", name, (": " + detail) if detail else ""))
        return ok

    target = {}
    result = {"ko": args.ko, "target": target, "checks": checks}

    rel_path = os.path.join(args.target, "kernel.release")
    cfg_path = os.path.join(args.target, ".config")
    symvers_path = os.path.join(args.target, "Module.symvers")

    release = open(rel_path).read().strip() if os.path.isfile(rel_path) else ""
    check("target kernel.release", release, release)
    cfg = read_config(cfg_path) if os.path.isfile(cfg_path) else {}
    check("target .config", cfg, "%d options" % len(cfg) if cfg else "missing")
    target.update({"kernel_release": release, "config_present": bool(cfg),
                   "symvers_present": os.path.isfile(symvers_path)})
    if args.require_symvers:
        check("Module.symvers", os.path.isfile(symvers_path),
              "present" if os.path.isfile(symvers_path) else "missing")

    data = b""
    if check("module exists", os.path.isfile(args.ko), args.ko):
        data = open(args.ko, "rb").read()
    check("module size", len(data) >= args.min_size, "%d bytes (minimum %d)" % (len(data), args.min_size))
    sha = hashlib.sha256(data).hexdigest() if data else ""
    result["sha256"] = sha

    elf = None
    try:
        elf = read_elf(data) if data else None
    except ElfError as e:
        check("ELF header", False, str(e))
    if elf:
        check("ELF type", elf["type"] == ET_REL, "relocatable" if elf["type"] == ET_REL else "type %d" % elf["type"])
        arch = expected_arch(cfg) if cfg else None
        got = "%s %d-bit %s-endian" % (elf["machine"], elf["class"], elf["endian"])
        if arch:
            want = "%s %d-bit %s-endian" % (arch["machine"], arch["class"], arch["endian"])
            check("ELF architecture", got == want, "%s (target %s)" % (got, want))
            target["architecture"] = want
        else:
            check("ELF architecture", False, "%s (target architecture unknown)" % got)
        mi = elf["modinfo"]
        if "name" in mi:
            check("module name", mi["name"] == "px4_drv", "modinfo name=%s" % mi["name"])
        else:
            check("module name", b"\0px4_drv\0" in b"\0" + elf["this_module"],
                  "struct module in .gnu.linkonce.this_module" if elf["this_module"] else "no name in modinfo or struct module")
        check("modinfo license", "license" in mi, mi.get("license", "missing"))
        vm = mi.get("vermagic", "")
        result["vermagic"] = vm
        if release and cfg:
            want_vm = expected_vermagic(release, cfg)
            target["expected_vermagic"] = want_vm
            check("vermagic", vm == want_vm, "%r (target %r)" % (vm, want_vm))
        else:
            check("vermagic", False, "%r (target information missing)" % vm)
        if cfg.get("CONFIG_MODVERSIONS") == "y":
            check("__versions section", "__versions" in elf["sections"], "CONFIG_MODVERSIONS=y")
        symbols_ok = check("symbol table", elf["has_symtab"] and elf["undefined"],
                           "%d undefined global symbols" % len(elf["undefined"]) if elf["has_symtab"] else "no .symtab")
        # 照合する対象が無いときは、照合の項目も JSON のキーも出さない（合格と読めてしまうため）
        if symbols_ok and os.path.isfile(symvers_path):
            exported = read_symvers(symvers_path)
            missing = sorted(elf["undefined"] - exported)
            missing_weak = sorted(elf["weak_undefined"] - exported)
            detail = "%d undefined, missing: %s" % (len(elf["undefined"]), ", ".join(missing[:20]) or "none")
            if missing_weak:
                detail += " (missing weak, allowed: %s)" % ", ".join(missing_weak[:20])
            check("undefined symbols exported by target kernel", not missing, detail)
            result["undefined_symbols"] = len(elf["undefined"])
            result["missing_symbols"] = missing
            result["missing_weak_symbols"] = missing_weak

    if args.build_info:
        try:
            info = json.load(open(args.build_info))
        except (OSError, ValueError) as e:
            check("build-info.json", False, str(e))
            info = None
        if info is not None:
            commit = info.get("px4_drv", {}).get("commit") if isinstance(info.get("px4_drv"), dict) else None
            if commit:
                result["px4_drv_commit"] = commit
            if args.dsm:
                check("build-info dsm_version", info.get("dsm_version") == args.dsm,
                      "%s (expected %s)" % (info.get("dsm_version"), args.dsm))
                check("build-info ksrc", str(info.get("ksrc", "")).endswith("/DSM-%s/build" % args.dsm), info.get("ksrc", ""))
            check("build-info kernel_release", info.get("kernel_release") == release,
                  "%s (target %s)" % (info.get("kernel_release"), release))
            ko_info = info.get("artifacts", {}).get("px4_drv.ko", {})
            check("build-info vermagic", ko_info.get("vermagic") == result.get("vermagic"), ko_info.get("vermagic", ""))
            check("build-info sha256", ko_info.get("sha256") == sha, ko_info.get("sha256", ""))

    result["ok"] = all(c["ok"] for c in checks)
    if args.markdown:
        write_markdown(args.markdown, args.title, result, release)
    if args.json:
        # ビルドが失敗して出力先が無くても、FAIL の結果を書き出せるようにする
        os.makedirs(os.path.dirname(args.json) or ".", exist_ok=True)
        with open(args.json, "w") as f:
            json.dump(result, f, indent=2, ensure_ascii=False)
            f.write("\n")
    print("RESULT: %s" % ("PASS" if result["ok"] else "FAIL"))
    return 0 if result["ok"] else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
