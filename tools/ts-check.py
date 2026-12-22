#!/usr/bin/env python3
"""録画した MPEG-2 TS のパケットロスを、選局直後と定常時に分けて数える。

    python3 -I tools/ts-check.py [--head-seconds 10] [--expect-seconds 60] [--json result.json] FILE.ts...

数えるもの
    - continuity_counter の不連続（PID ごと。PID 0x1FFF は除く。重複 1 回と discontinuity_indicator は許容）
    - transport_error_indicator が立ったパケット
    - 同期バイト 0x47 の喪失（再同期までに読み飛ばしたバイト数も記録）

時刻は最初に見つかった PCR を持つ PID の PCR で測り、先頭 --head-seconds 秒を「選局直後」、
それ以降を「定常時」として集計する。PCR より前のパケットは選局直後に含める。
transport_error_indicator が立ったパケットの PCR は時刻に使わない。
最後に全ファイルの合計（TOTAL）を出す。パケットや PCR が無いファイル、--expect-seconds より
大幅に短いファイルがあれば警告を出し、終了コード 1 で終える。
外部ライブラリは使わない。
"""

import argparse
import json
import sys

PKT = 188
PCR_HZ = 27_000_000
PCR_WRAP = (1 << 33) * 300


def _bump(stats, key, pid):
    stats[key][pid] = stats[key].get(pid, 0) + 1


def analyze(path, head_seconds, expect_seconds=None):
    last_cc = {}
    dup_seen = {}
    pcr_pid = None
    first_pcr = None
    last_pcr = None
    elapsed_base = 0
    now = 0.0
    stats = {"file": path, "packets": 0, "duration_seconds": 0.0, "head_seconds": head_seconds,
             "head": {"cc_errors": 0, "tei": 0, "sync_losses": 0, "packets": 0},
             "steady": {"cc_errors": 0, "tei": 0, "sync_losses": 0, "packets": 0},
             "sync_losses": 0, "skipped_bytes": 0, "cc_errors_by_pid": {}, "warnings": []}

    # synced: 直前のパケットの終わりが次のパケットの先頭として信用できる状態。
    # 同期が取れている間は先頭の 0x47 だけを確かめ、次のパケットが壊れていても手前の正常なパケットは捨てない。
    # 同期を取り直すときだけ、続くパケットの同期バイトも 0x47 であることを確かめる。
    synced = False
    in_loss = False
    with open(path, "rb") as f:
        buf = b""
        eof = False
        while not eof:
            chunk = f.read(PKT * 4096)
            eof = not chunk
            buf += chunk
            i = 0
            n = len(buf)
            while i + PKT <= n:
                accept = False
                if buf[i] == 0x47:
                    if synced:
                        accept = True
                    elif i + PKT < n:
                        accept = buf[i + PKT] == 0x47
                    elif eof:
                        accept = True
                    else:
                        break  # 確かめるには続きが要る
                if not accept:
                    if not in_loss:
                        # 1 回の同期喪失として数え、そのときの区分に入れる
                        stats["sync_losses"] += 1
                        stats["head" if now < head_seconds else "steady"]["sync_losses"] += 1
                        in_loss = True
                    synced = False
                    j = buf.find(b"\x47", i + 1)
                    if j == -1:
                        stats["skipped_bytes"] += n - i
                        i = n
                        break
                    stats["skipped_bytes"] += j - i
                    i = j
                    continue
                synced = True
                in_loss = False
                p = buf[i:i + PKT]
                i += PKT
                stats["packets"] += 1
                tei = p[1] & 0x80
                pid = ((p[1] & 0x1F) << 8) | p[2]
                afc = (p[3] >> 4) & 0x3
                cc = p[3] & 0x0F
                discontinuity = False
                # 伝送エラーのあるパケットは PCR も壊れている可能性があるので、時刻には使わない
                if not tei and afc in (2, 3) and p[4] > 0:
                    flags = p[5]
                    discontinuity = bool(flags & 0x80)
                    if flags & 0x10 and p[4] >= 7:  # PCR
                        base = (p[6] << 25) | (p[7] << 17) | (p[8] << 9) | (p[9] << 1) | (p[10] >> 7)
                        ext = ((p[10] & 1) << 8) | p[11]
                        pcr = base * 300 + ext
                        if pcr_pid is None:
                            pcr_pid = pid
                        if pid == pcr_pid:
                            if first_pcr is None:
                                first_pcr = pcr
                            elif pcr < last_pcr and last_pcr - pcr > PCR_WRAP // 2:
                                elapsed_base += PCR_WRAP
                            last_pcr = pcr
                            now = (elapsed_base + pcr - first_pcr) / PCR_HZ
                part = stats["head"] if now < head_seconds else stats["steady"]
                part["packets"] += 1
                if tei:
                    # 誤りのあるパケットの CC は信用できないので、この PID の追跡をやり直す
                    part["tei"] += 1
                    last_cc.pop(pid, None)
                    continue
                if pid == 0x1FFF or afc in (0, 2):
                    continue
                prev = last_cc.get(pid)
                if prev is not None and not discontinuity:
                    if cc == prev:
                        if dup_seen.get(pid):
                            part["cc_errors"] += 1
                            _bump(stats, "cc_errors_by_pid", pid)
                        dup_seen[pid] = True
                        continue
                    if cc != (prev + 1) & 0x0F:
                        part["cc_errors"] += 1
                        _bump(stats, "cc_errors_by_pid", pid)
                dup_seen[pid] = False
                last_cc[pid] = cc
            buf = buf[i:]
        if buf:
            # ファイル末尾の、パケットに満たない端数
            stats["skipped_bytes"] += len(buf)
    stats["duration_seconds"] = round(now, 3)
    stats["pcr_pid"] = pcr_pid
    stats["cc_errors_by_pid"] = {"0x%04x" % k: v for k, v in sorted(stats["cc_errors_by_pid"].items())}
    # 録画の失敗を「エラー 0 件」と取り違えないよう、中身が足りないファイルは警告する
    if stats["packets"] == 0:
        stats["warnings"].append("no TS packets")
    elif pcr_pid is None:
        stats["warnings"].append("no PCR found; head/steady split and duration are unknown")
    if expect_seconds and stats["packets"] and stats["duration_seconds"] + max(5.0, expect_seconds * 0.1) < expect_seconds:
        stats["warnings"].append("duration %.1f s is much shorter than the expected %.1f s"
                                 % (stats["duration_seconds"], expect_seconds))
    return stats


COLUMNS = ("packets", "seconds", "head_cc", "head_tei", "head_sync", "steady_cc", "steady_tei", "steady_sync")


def row(r):
    return {"packets": r["packets"], "seconds": r["duration_seconds"],
            "head_cc": r["head"]["cc_errors"], "head_tei": r["head"]["tei"], "head_sync": r["head"]["sync_losses"],
            "steady_cc": r["steady"]["cc_errors"], "steady_tei": r["steady"]["tei"],
            "steady_sync": r["steady"]["sync_losses"]}


def totals(results):
    t = dict.fromkeys(COLUMNS, 0)
    for r in results:
        for k, v in row(r).items():
            t[k] += v
    t["seconds"] = round(t["seconds"], 3)
    return t


def fmt(name, values):
    return "\t".join([name, str(values["packets"]), "%.1f" % values["seconds"]]
                     + [str(values[k]) for k in COLUMNS[2:]])


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("files", nargs="+")
    ap.add_argument("--head-seconds", type=float, default=10.0)
    ap.add_argument("--expect-seconds", type=float,
                    help="1 回の録画の秒数。これより大幅に短いファイルを警告する")
    ap.add_argument("--json")
    args = ap.parse_args(argv)
    results = [analyze(f, args.head_seconds, args.expect_seconds) for f in args.files]
    print("\t".join(("file",) + COLUMNS))
    for r in results:
        print(fmt(r["file"], row(r)))
    total = totals(results)
    print(fmt("TOTAL", total))
    warned = [r for r in results if r["warnings"]]
    for r in warned:
        for w in r["warnings"]:
            print("warning: %s: %s" % (r["file"], w), file=sys.stderr)
    if args.json:
        with open(args.json, "w") as f:
            json.dump({"files": results, "total": total}, f, indent=2)
            f.write("\n")
    # 警告のあるファイルが 1 つでもあれば、集計を信用できないので非ゼロで終える
    return 1 if warned else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
