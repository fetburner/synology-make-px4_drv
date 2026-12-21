#!/bin/bash
#
# Synology 公式 Toolkit を取得し、SHA-256 を照合して展開する。
#   fetch-toolkit.sh DSM_VER PLATFORM SHA256SUMS DEST
# 照合に使ったファイル名と SHA-256 は /tmp/toolkit-files.sha256 に書き出す。

set -Eeuo pipefail

readonly DSM_VER="$1" PLATFORM="$2" SUMS="$3" DEST="$4"
readonly BASE_URL="${TOOLKIT_BASE_URL:-https://global.synologydownload.com/download/ToolChain/toolkit}"
readonly ALLOW_UNPINNED="${TOOLKIT_ALLOW_UNPINNED:-0}"
readonly RECORD=/tmp/toolkit-files.sha256

[[ "${DSM_VER}" =~ ^[0-9]+\.[0-9]+$ ]] || { echo "invalid DSM_VER: ${DSM_VER}" >&2; exit 1; }
[[ "${PLATFORM}" =~ ^[a-z0-9]+$ ]] || { echo "invalid PLATFORM: ${PLATFORM}" >&2; exit 1; }

files=(
	"base/base_env-${DSM_VER}.txz"
	"${PLATFORM}/ds.${PLATFORM}-${DSM_VER}.env.txz"
	"${PLATFORM}/ds.${PLATFORM}-${DSM_VER}.dev.txz"
)

work="$(mktemp -d)"
trap 'rm -rf -- "${work}"' EXIT
mkdir -p -- "${DEST}"
: > "${RECORD}"
missing=0

for f in "${files[@]}"; do
	name="${f##*/}"
	echo "downloading ${DSM_VER}/${f}" >&2
	# Synology の配布サーバーは転送の途中で接続を切ることがあるため、どのエラーでも再試行し、
	# 取得済みの部分から再開する（内容は下で SHA-256 を照合する）
	curl -fsSL --retry 5 --retry-all-errors --retry-delay 15 -C - -o "${work}/${name}" "${BASE_URL}/${DSM_VER}/${f}"
	actual="$(sha256sum "${work}/${name}" | cut -d' ' -f1)"
	expected="$(awk -v n="${name}" '$2 == n || $2 == "*" n { print $1 }' "${SUMS}")"
	echo "${actual}  ${name}" >> "${RECORD}"
	if [ -z "${expected}" ]; then
		echo "NOT PINNED: ${actual}  ${name}" >&2
		missing=1
	elif [ "${actual}" != "${expected}" ]; then
		echo "SHA-256 mismatch for ${name}: expected ${expected}, got ${actual}" >&2
		exit 1
	else
		echo "SHA-256 OK: ${name}" >&2
	fi
	tar -xJf "${work}/${name}" -C "${DEST}"
	rm -f -- "${work}/${name}"
done

if [ "${missing}" -ne 0 ] && [ "${ALLOW_UNPINNED}" != 1 ]; then
	echo "Some toolkit files are not listed in SHA256SUMS. Add the lines above, or build with TOOLKIT_ALLOW_UNPINNED=1 to only record them." >&2
	exit 1
fi
