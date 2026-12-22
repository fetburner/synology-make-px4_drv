#!/bin/bash
#
# Synology 公式 Toolkit を取得し、SHA-256 を照合して展開する。
#   fetch-toolkit.sh DSM_VER PLATFORM SHA256SUMS DEST
#   fetch-toolkit.sh --download-only DSM_VER PLATFORM SHA256SUMS CACHE_DIR
#
# 通常モード: 取得したファイルを SHA256SUMS と照合してから DEST に展開する。
#   TOOLKIT_CACHE_DIR を指定すると、<TOOLKIT_CACHE_DIR>/<ファイル名> があればダウンロードせずに使う。
#   キャッシュのファイルも取得したファイルと同じ照合を受け、一致しなければ再取得せずに失敗する。
# --download-only: 取得と照合だけを行い、照合を通ったファイルを CACHE_DIR に置く（展開しない）。
#   CI のランナー上で Docker の外から使い、キャッシュを作るためのモード。
#
# 照合の結果は TOOLKIT_RECORD（既定 /tmp/toolkit-files.sha256、通常モードのみ）に書き出す。
# 1 ファイル 1 行で、次の形式にする（syno_make_px4_drv.sh が build-info.json に記録する）。
#   <sha256>  <ファイル名>  verified     SHA256SUMS と一致した
#   <sha256>  <ファイル名>  unverified   SHA256SUMS に載っていない（TOOLKIT_ALLOW_UNPINNED=1 のときだけ受け入れる）
#
# 環境変数:
#   TOOLKIT_BASE_URL         取得元（既定: Synology の配布サーバー）
#   TOOLKIT_ALLOW_UNPINNED   1 にすると SHA256SUMS に無いファイルも受け入れる（ハッシュの採取用）
#   TOOLKIT_CACHE_DIR        通常モードで使うキャッシュのディレクトリ
#   TOOLKIT_RETRIES          ダウンロードを失敗したときの再試行回数（既定 5）
#   TOOLKIT_RETRY_DELAY      再試行までの待ち時間（秒、既定 15）
#   TOOLKIT_STALL_TIMEOUT    転送が止まった（1 KiB/s 未満が続いた）とみなすまでの秒数（既定 60）。
#                            止まった接続は curl が終了コード 28 で打ち切り、再試行する。全体の時間制限はない

set -Eeuo pipefail

usage() {
	echo "usage: $0 DSM_VER PLATFORM SHA256SUMS DEST" >&2
	echo "       $0 --download-only DSM_VER PLATFORM SHA256SUMS CACHE_DIR" >&2
	exit 1
}

DOWNLOAD_ONLY=0
if [ "${1:-}" = "--download-only" ]; then
	DOWNLOAD_ONLY=1
	shift
fi
[ "$#" -eq 4 ] || usage

readonly DSM_VER="$1" PLATFORM="$2" SUMS="$3"
readonly BASE_URL="${TOOLKIT_BASE_URL:-https://global.synologydownload.com/download/ToolChain/toolkit}"
readonly ALLOW_UNPINNED="${TOOLKIT_ALLOW_UNPINNED:-0}"
readonly RECORD="${TOOLKIT_RECORD:-/tmp/toolkit-files.sha256}"
readonly RETRIES="${TOOLKIT_RETRIES:-5}"
readonly RETRY_DELAY="${TOOLKIT_RETRY_DELAY:-15}"
readonly STALL_TIMEOUT="${TOOLKIT_STALL_TIMEOUT:-60}"
if [ "${DOWNLOAD_ONLY}" = 1 ]; then
	readonly DEST=""
	readonly CACHE_DIR="$4"
else
	readonly DEST="$4"
	readonly CACHE_DIR="${TOOLKIT_CACHE_DIR:-}"
fi

die() {
	echo "$*" >&2
	exit 1
}

[[ "${DSM_VER}" =~ ^[0-9]+\.[0-9]+$ ]] || die "invalid DSM_VER: ${DSM_VER}"
[[ "${PLATFORM}" =~ ^[a-z0-9]+$ ]] || die "invalid PLATFORM: ${PLATFORM}"
[[ "${RETRIES}" =~ ^[0-9]+$ ]] || die "invalid TOOLKIT_RETRIES: ${RETRIES}"
[[ "${RETRY_DELAY}" =~ ^[0-9]+$ ]] || die "invalid TOOLKIT_RETRY_DELAY: ${RETRY_DELAY}"
[[ "${STALL_TIMEOUT}" =~ ^[0-9]+$ ]] && [ "${STALL_TIMEOUT}" -gt 0 ] || die "invalid TOOLKIT_STALL_TIMEOUT: ${STALL_TIMEOUT}"
[ -r "${SUMS}" ] || die "SHA256SUMS not found: ${SUMS}"

files=(
	"base/base_env-${DSM_VER}.txz"
	"${PLATFORM}/ds.${PLATFORM}-${DSM_VER}.env.txz"
	"${PLATFORM}/ds.${PLATFORM}-${DSM_VER}.dev.txz"
)

# SHA256SUMS で name に当たる行（"<sha256>  name" または "<sha256> *name"）の SHA-256 を列挙する
entries_for() {
	awk -v n="$1" '$2 == n || $2 == "*" n { print $1 }' "${SUMS}"
}

# 同じファイルが複数行あると、どの値で照合したのか曖昧になるため、取得の前に止める
for f in "${files[@]}"; do
	name="${f##*/}"
	count="$(entries_for "${name}" | wc -l)"
	[ "${count}" -le 1 ] || die "duplicate entry for ${name} in ${SUMS} (${count} lines)"
done

# curl の失敗を見て再試行する。
# - 404（file:// では終了コード 37）は存在しない組み合わせなので、すぐに失敗する
# - 接続断・5xx・タイムアウト・転送の停止（--speed-limit/--speed-time、終了コード 28）などは、取得済みの部分から再開（-C -）して再試行する。
#   サーバーが Range に対応しないなどで再開できないとき（終了コード 33）は、最初からやり直す
# 取得した内容は呼び出し側が SHA-256 を照合する。
download() {
	local url="$1" dest="$2" attempt=0 rc code
	while :; do
		rc=0
		code="$(curl -fsSL --connect-timeout 30 --speed-limit 1024 --speed-time "${STALL_TIMEOUT}" -C - -o "${dest}" -w '%{http_code}' "${url}")" || rc=$?
		[ "${rc}" -ne 0 ] || return 0
		if [ "${rc}" -eq 37 ] || [ "${code}" = 404 ]; then
			rm -f -- "${dest}"
			die "toolkit file not found: ${url} (check DSM_VER/PLATFORM)"
		fi
		[ "${rc}" -ne 33 ] || rm -f -- "${dest}"
		attempt=$((attempt + 1))
		[ "${attempt}" -le "${RETRIES}" ] || die "download failed after ${RETRIES} retries (curl exit ${rc}, HTTP ${code}): ${url}"
		echo "download failed (curl exit ${rc}, HTTP ${code}); retry ${attempt}/${RETRIES} in ${RETRY_DELAY}s" >&2
		sleep "${RETRY_DELAY}"
	done
}

work="$(mktemp -d)"
trap 'rm -rf -- "${work}"' EXIT
if [ "${DOWNLOAD_ONLY}" = 1 ]; then
	mkdir -p -- "${CACHE_DIR}"
else
	mkdir -p -- "${DEST}"
	: > "${RECORD}"
fi
unpinned=0

for f in "${files[@]}"; do
	name="${f##*/}"
	part=""
	if [ -n "${CACHE_DIR}" ] && [ -e "${CACHE_DIR}/${name}" ]; then
		src="${CACHE_DIR}/${name}"
		echo "using cached ${src}" >&2
	else
		if [ "${DOWNLOAD_ONLY}" = 1 ]; then
			# 照合を通るまでは正規のファイル名にしない（中断した取得は次回 -C - で続きから行う）
			src="${CACHE_DIR}/${name}.part"
			part="${src}"
		else
			src="${work}/${name}"
		fi
		echo "downloading ${DSM_VER}/${f}" >&2
		download "${BASE_URL}/${DSM_VER}/${f}" "${src}"
	fi
	actual="$(sha256sum "${src}" | cut -d' ' -f1)"
	expected="$(entries_for "${name}")"
	if [ -z "${expected}" ]; then
		echo "NOT PINNED: ${actual}  ${name}" >&2
		unpinned=1
		status=unverified
	elif [ "${actual}" != "${expected}" ]; then
		[ -z "${part}" ] || rm -f -- "${part}"
		die "SHA-256 mismatch for ${name}: expected ${expected}, got ${actual}"
	else
		echo "SHA-256 OK: ${name}" >&2
		status=verified
	fi
	# 載っていないファイルは、許可されていなければ展開もキャッシュへの登録もしない（ハッシュだけ表示する）
	if [ "${status}" = unverified ] && [ "${ALLOW_UNPINNED}" != 1 ]; then
		[ -z "${part}" ] || rm -f -- "${part}"
		continue
	fi
	if [ "${DOWNLOAD_ONLY}" = 1 ]; then
		[ -z "${part}" ] || mv -f -- "${part}" "${CACHE_DIR}/${name}"
	else
		echo "${actual}  ${name}  ${status}" >> "${RECORD}"
		tar -xJf "${src}" -C "${DEST}"
	fi
	rm -f -- "${work}/${name}"
done

if [ "${unpinned}" -ne 0 ] && [ "${ALLOW_UNPINNED}" != 1 ]; then
	die "Some toolkit files are not listed in SHA256SUMS. Add the lines above, or build with TOOLKIT_ALLOW_UNPINNED=1 to only record them."
fi
