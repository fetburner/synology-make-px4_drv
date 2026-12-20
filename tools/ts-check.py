#!/usr/bin/env python3
"""録画した MPEG-2 TS のパケットロスを、選局直後と定常時に分けて数える。

    python3 -I tools/ts-check.py [--head-seconds 10] [--json result.json] FILE.ts...

数えるもの
    - continuity_counter の不連続（PID ごと。PID 0x1FFF は除く。重複 1 回と discontinuity_indicator は許容）
    - transport_error_indicator が立ったパケット
    - 同期バイト 0x47 の喪失（再同期までに読み飛ばしたバイト数も記録）

時刻は最初に見つかった PCR を持つ PID の PCR で測り、先頭 --head-seconds 秒を「選局直後」、
それ以降を「定常時」として集計する。PCR より前のパケットは選局直後に含める。
外部ライブラリは使わない。
"""

import argparse
import json
import sys

PKT = 188
PCR_HZ = 27_000_000
PCR_WRAP = (1 << 33) * 300


def analyze(path, head_seconds):
    last_cc = {}
    dup_seen = {}
    pcr_pid = None
    first_pcr = None
    last_pcr = None
    elapsed_base = 0
    now = 0.0
    stats = {"file": path, "packets": 0, "duration_seconds": 0.0, "head_seconds": head_seconds,
             "head": {"cc_errors": 0, "tei": 0, "packets": 0},
             "steady": {"cc_errors": 0, "tei": 0, "packets": 0},
             "sync_losses": 0, "skipped_bytes": 0, "cc_errors_by_pid": {}}

    with open(path, "rb") as f:
        buf = b""
        while True:
            chunk = f.read(PKT * 4096)
            if not chunk:
                break
            buf += chunk
            i = 0
            n = len(buf)
            while i + PKT <= n:
                if buf[i] != 0x47 or (i + PKT < n and buf[i + PKT] != 0x47):
                    j = buf.find(b"\x47", i + 1)
                    while j != -1 and j + PKT < n and buf[j + PKT] != 0x47:
                        j = buf.find(b"\x47", j + 1)
                    stats["sync_losses"] += 1
                    if j == -1 or j + PKT > n:
                        stats["skipped_bytes"] += n - i
                        i = n
                        break
                    stats["skipped_bytes"] += j - i
                    i = j
                    continue
                p = buf[i:i + PKT]
                i += PKT
                stats["packets"] += 1
                tei = p[1] & 0x80
                pid = ((p[1] & 0x1F) << 8) | p[2]
                afc = (p[3] >> 4) & 0x3
                cc = p[3] & 0x0F
                discontinuity = False
                if afc in (2, 3) and p[4] > 0:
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
                            stats["cc_errors_by_pid"][pid] = stats["cc_errors_by_pid"].get(pid, 0) + 1
                        dup_seen[pid] = True
                        continue
                    if cc != (prev + 1) & 0x0F:
                        part["cc_errors"] += 1
                        stats["cc_errors_by_pid"][pid] = stats["cc_errors_by_pid"].get(pid, 0) + 1
                dup_seen[pid] = False
                last_cc[pid] = cc
            buf = buf[i:]
        if buf:
            stats["skipped_bytes"] += len(buf)
    stats["duration_seconds"] = round(now, 3)
    stats["pcr_pid"] = pcr_pid
    stats["cc_errors_by_pid"] = {"0x%04x" % k: v for k, v in sorted(stats["cc_errors_by_pid"].items())}
    return stats


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("files", nargs="+")
    ap.add_argument("--head-seconds", type=float, default=10.0)
    ap.add_argument("--json")
    args = ap.parse_args(argv)
    results = [analyze(f, args.head_seconds) for f in args.files]
    print("file\tseconds\thead_cc\thead_tei\tsteady_cc\tsteady_tei\tsync_losses")
    for r in results:
        print("%s\t%.1f\t%d\t%d\t%d\t%d\t%d" % (r["file"], r["duration_seconds"], r["head"]["cc_errors"], r["head"]["tei"],
                                               r["steady"]["cc_errors"], r["steady"]["tei"], r["sync_losses"]))
    if args.json:
        with open(args.json, "w") as f:
            json.dump(results, f, indent=2)
            f.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
