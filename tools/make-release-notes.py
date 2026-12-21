#!/usr/bin/env python3
"""docs/release/RELEASE_NOTES.md.in と配布ディレクトリの build-info・module-check からリリースノートを作る。

    python3 -I tools/make-release-notes.py DIST_DIR TAG REPOSITORY > release-notes.md
"""

import glob
import json
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TEMPLATE = os.path.join(ROOT, "docs", "release", "RELEASE_NOTES.md.in")
MODELS = {"geminilake": "DS920+ など"}


def main(argv):
    if len(argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    dist, tag, repo = argv
    rows, status = [], []
    for f in sorted(glob.glob(os.path.join(dist, "build-info-*.json"))):
        info = json.load(open(f))
        target = "dsm%s-%s" % (info["dsm_version"], info["platform"])
        check_path = os.path.join(dist, "module-check-%s.json" % target)
        check = json.load(open(check_path)) if os.path.exists(check_path) else {"ok": False}
        vermagic = info["artifacts"]["px4_drv.ko"]["vermagic"].strip()
        rows.append("| `px4_drv-%s.ko` | %s | %s | %s |" % (target, info["dsm_version"], info["platform"],
                                                          MODELS.get(info["platform"], "")))
        status.append("| %s | %s（vermagic `%s`） | 未確認 |" % (info["dsm_version"], "合格" if check["ok"] else "不合格", vermagic))
    if not rows:
        print("no build-info-*.json in %s" % dist, file=sys.stderr)
        return 1
    text = open(TEMPLATE, encoding="utf-8").read()
    text = (text.replace("@TARGET_ROWS@", "\n".join(rows)).replace("@STATUS_ROWS@", "\n".join(status))
            .replace("@TAG@", tag).replace("@REPOSITORY@", repo))
    sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
