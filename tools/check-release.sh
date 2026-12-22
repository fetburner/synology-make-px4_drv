#!/bin/bash
#
# Release に載せるディレクトリを公開前に検査する。1 つでも問題があれば非ゼロで終了する。
#
#   tools/check-release.sh [--without-modules] DIST_DIR
#
# DIST_DIR に置くもの
#   px4_drv-dsm<DSM>-<PLATFORM>.ko と build-info-dsm<DSM>-<PLATFORM>.json（対で必要）
#   module-check-dsm<DSM>-<PLATFORM>.json（任意）
#   px4_drv-synology-*-source.tar.gz（ちょうど 1 つ）
#   SHA256SUMS（自身以外のすべてのファイル）
#
# --without-modules は、.ko を公開しない PR 用の検査。.ko が無いこと（あれば失敗）と、
# build-info とソース一式の対応だけを確かめる（.ko と build-info の照合はビルド時の check-module.py が行う）。

set -Eeuo pipefail

without_modules=0
if [ "${1:-}" = "--without-modules" ]; then without_modules=1; shift; fi
[ $# -eq 1 ] || { sed -n '3,14p' "$0" >&2; exit 2; }
dist="$1"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
errors=0
fail() { echo "FAIL: $*" >&2; errors=$((errors + 1)); }
pass() { echo "ok  : $*"; }

[ -d "${dist}" ] || { echo "not a directory: ${dist}" >&2; exit 2; }
work="$(mktemp -d)"
trap 'rm -rf -- "${work}"' EXIT

json_get() { python3 -I -c 'import json,sys
v=json.load(open(sys.argv[1]))
for k in sys.argv[2:]:
    v=v.get(k, {}) if isinstance(v, dict) else {}
print(v if isinstance(v, str) else "")' "$@"; }

# 余計なファイルがないこと
while IFS= read -r -d '' f; do
	b="$(basename -- "${f}")"
	case "${b}" in
		px4_drv-dsm*-*.ko|build-info-dsm*-*.json|module-check-dsm*-*.json|px4_drv-synology-*-source.tar.gz|SHA256SUMS) ;;
		*) fail "unexpected file in release: ${b}" ;;
	esac
done < <(find "${dist}" -mindepth 1 -maxdepth 1 -print0)
if [ -n "$(find "${dist}" -mindepth 2 -print -quit)" ]; then fail "release must not contain subdirectories"; fi

# ソース一式
mapfile -t bundles < <(find "${dist}" -maxdepth 1 -name 'px4_drv-synology-*-source.tar.gz' | sort)
if [ "${#bundles[@]}" -ne 1 ]; then
	fail "expected exactly one source bundle, found ${#bundles[@]}"
	src=""
else
	pass "source bundle $(basename -- "${bundles[0]}")"
	tar -xzf "${bundles[0]}" -C "${work}"
	mapfile -t tops < <(find "${work}" -mindepth 1 -maxdepth 1)
	if [ "${#tops[@]}" -ne 1 ] || [ ! -d "${tops[0]}" ]; then
		fail "source bundle must contain one top-level directory"
		src=""
	else
		src="${tops[0]}"
	fi
fi

upstream_commit=""
repo_commit=""
if [ -n "${src}" ]; then
	for p in COPYING LICENSE.MIT NOTICE.md BUILD.md \
		px4_drv/UPSTREAM_COMMIT px4_drv/LICENSE px4_drv/driver/Makefile px4_drv/driver/Kbuild \
		px4_drv/fwtool/fwtool.c px4_drv/fwtool/fwinfo.tsv px4_drv/etc/99-px4video.rules \
		synology-make-px4_drv/REPOSITORY_COMMIT synology-make-px4_drv/LICENSE synology-make-px4_drv/README.md \
		synology-make-px4_drv/syno_make_px4_drv.sh synology-make-px4_drv/Dockerfile \
		synology-make-px4_drv/toolkit/fetch-toolkit.sh synology-make-px4_drv/toolkit/SHA256SUMS; do
		if [ -s "${src}/${p}" ]; then pass "bundle has ${p}"; else fail "bundle is missing ${p}"; fi
	done
	if compgen -G "${src}/px4_drv/driver/*.c" > /dev/null && compgen -G "${src}/px4_drv/include/*.h" > /dev/null; then
		pass "bundle has driver sources and headers"
	else
		fail "bundle is missing driver sources or headers"
	fi
	if grep -q 'GNU GENERAL PUBLIC LICENSE' "${src}/COPYING" 2>/dev/null && grep -q 'Version 2, June 1991' "${src}/COPYING"; then
		pass "COPYING is the GPLv2 text"
	else
		fail "COPYING is not the GPLv2 text"
	fi
	upstream_commit="$(tr -d '[:space:]' < "${src}/px4_drv/UPSTREAM_COMMIT" 2>/dev/null || true)"
	repo_commit="$(tr -d '[:space:]' < "${src}/synology-make-px4_drv/REPOSITORY_COMMIT" 2>/dev/null || true)"
	# 再配布の許諾を確認できていないもの・配布しないものが入っていないこと
	if bash "${here}/check-no-firmware.sh" "${src}" > "${work}.nofw.log" 2>&1; then
		pass "bundle has no firmware or PLEX files"
	else
		cat "${work}.nofw.log" >&2
		fail "bundle contains files that must not be distributed"
	fi
	if [ -n "$(find "${src}" \( -iname '*.txz' -o -iname '*.tar' -o -path '*/winusb/*' \) -print -quit)" ]; then
		fail "bundle contains toolkit archives, image tarballs or Windows-only files"
	fi
fi

# build-info とソース一式の対応（.ko の有無によらず確かめる）
mapfile -t infos < <(find "${dist}" -maxdepth 1 -name 'build-info-dsm*-*.json' | sort)
[ "${#infos[@]}" -gt 0 ] || fail "no build-info in release"
for info in "${infos[@]}"; do
	target="$(basename -- "${info}" .json)"; target="${target#build-info-}"
	dsm="${target#dsm}"; dsm="${dsm%%-*}"; platform="${target#*-}"
	[ "$(json_get "${info}" dsm_version)" = "${dsm}" ] || fail "build-info-${target}: dsm_version differs"
	[ "$(json_get "${info}" platform)" = "${platform}" ] || fail "build-info-${target}: platform differs"
	[ "$(json_get "${info}" px4_drv commit)" = "${upstream_commit}" ] || fail "build-info-${target}: px4_drv commit differs from the source bundle"
	[ "$(json_get "${info}" repository_sha)" = "${repo_commit}" ] || fail "build-info-${target}: repository commit differs from the source bundle"
	if [ -n "${src}" ] && [ ! -s "${src}/build-info/build-info-${target}.json" ]; then
		fail "build-info-${target} is not in the source bundle"
	fi
	if [ "${without_modules}" -eq 0 ] && [ ! -s "${dist}/px4_drv-${target}.ko" ]; then
		fail "build-info-${target} has no px4_drv-${target}.ko"
	fi
done

# .ko と build-info の対応
mapfile -t kos < <(find "${dist}" -maxdepth 1 -name 'px4_drv-dsm*-*.ko' | sort)
if [ "${without_modules}" -eq 1 ]; then
	[ "${#kos[@]}" -eq 0 ] || fail "--without-modules: the directory must not contain .ko files"
	kos=()
else
	[ "${#kos[@]}" -gt 0 ] || fail "no px4_drv .ko in release"
fi
for ko in "${kos[@]}"; do
	b="$(basename -- "${ko}" .ko)"
	target="${b#px4_drv-}"
	info="${dist}/build-info-${target}.json"
	if [ ! -s "${info}" ]; then fail "${b}.ko has no build-info-${target}.json"; continue; fi
	dsm="${target#dsm}"; dsm="${dsm%%-*}"; platform="${target#*-}"
	[ "$(json_get "${info}" dsm_version)" = "${dsm}" ] || fail "${b}: build-info dsm_version differs"
	[ "$(json_get "${info}" platform)" = "${platform}" ] || fail "${b}: build-info platform differs"
	[ "$(json_get "${info}" artifacts px4_drv.ko sha256)" = "$(sha256sum -- "${ko}" | cut -d' ' -f1)" ] \
		|| fail "${b}: SHA-256 differs from build-info"
	vm="$(tr '\0' '\n' < "${ko}" | sed -n 's/^vermagic=//p')"; vm="${vm%%$'\n'*}"
	[ -n "${vm}" ] && [ "$(json_get "${info}" artifacts px4_drv.ko vermagic)" = "${vm}" ] \
		|| fail "${b}: vermagic differs from build-info"
	pass "${b}.ko matches its build-info"
done

# チェックサム
if [ ! -s "${dist}/SHA256SUMS" ]; then
	fail "SHA256SUMS is missing"
else
	listed="$(awk '{sub(/^\*/, "", $2); print $2}' "${dist}/SHA256SUMS" | sort)"
	actual="$(find "${dist}" -maxdepth 1 -type f ! -name SHA256SUMS -printf '%f\n' | sort)"
	[ "${listed}" = "${actual}" ] || fail "SHA256SUMS does not list exactly the release files"
	if (cd "${dist}" && sha256sum --quiet -c SHA256SUMS); then pass "SHA256SUMS matches"; else fail "SHA256SUMS does not match"; fi
fi

# 配布物そのもの
if bash "${here}/check-no-firmware.sh" "${dist}" > "${work}.dist.log" 2>&1; then
	pass "release has no firmware or PLEX files"
else
	cat "${work}.dist.log" >&2
	fail "release contains files that must not be distributed"
fi
rm -f -- "${work}.nofw.log" "${work}.dist.log"

if [ "${errors}" -ne 0 ]; then
	echo "RELEASE CHECK FAILED (${errors} problems)" >&2
	exit 1
fi
echo "RELEASE CHECK PASSED"
