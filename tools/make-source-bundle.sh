#!/bin/bash
#
# 配布する px4_drv.ko に対応するソース一式（GPLv2 第3条）を 1 つの tar.gz にまとめる。
#
#   tools/make-source-bundle.sh OUTPUT.tar.gz PX4DRV_REF [BUILD_INFO.json ...]
#
# 含めるもの
#   px4_drv/                 上流 px4_drv の PX4DRV_REF 時点のドライバソース・ヘッダ・fwtool・LICENSE・README・udev ルール
#                            （変更していない。UPSTREAM_COMMIT にコミットを記録）
#   synology-make-px4_drv/   このリポジトリのビルド・インストール用スクリプトと設定一式（REPOSITORY_COMMIT に記録）
#   build-info/              各 .ko のビルド情報
#   COPYING                  GPLv2 全文（上流の LICENSE）
#   LICENSE.MIT              このリポジトリの MIT ライセンス
#   NOTICE.md, BUILD.md      著作権・変更内容の表示と、再ビルドの手順
# 含めないもの
#   ファームウェア（上流 etc/it930x-firmware.bin を含む）、PLEX のドライバ、Synology Toolkit、
#   上流の Windows 向けファイル（winusb/ など .ko のビルドに使わないもの）

set -Eeuo pipefail

[ $# -ge 2 ] || { sed -n '3,6p' "$0" >&2; exit 2; }
out="$1" ref="$2"
shift 2
[[ "${ref}" =~ ^[0-9a-f]{40}$ ]] || { echo "PX4DRV_REF must be a 40-character commit SHA" >&2; exit 2; }

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PX4DRV_REPO="${PX4DRV_REPO:-tsukumijima/px4_drv}"
PX4DRV_URL="${PX4DRV_URL:-https://github.com/${PX4DRV_REPO}.git}"
RELEASE_NAME="${RELEASE_NAME:-dev}"
[[ "${RELEASE_NAME}" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid RELEASE_NAME" >&2; exit 2; }
# 再現できるよう、アーカイブ内の時刻はこのリポジトリのコミット時刻にそろえる
SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-$(git -C "${REPO_DIR}" log -1 --format=%ct)}"

# 上流から取り出すもの（.ko のビルドとファームウェア抽出・導入に使うもの）
readonly PX4DRV_PATHS=(driver include fwtool LICENSE README.md etc/99-px4video.rules)

if [ -n "$(git -C "${REPO_DIR}" status --porcelain --untracked-files=no)" ]; then
	echo "the repository has uncommitted changes; the bundle must match a commit" >&2
	exit 1
fi
repo_commit="$(git -C "${REPO_DIR}" rev-parse HEAD)"

work="$(mktemp -d)"
trap 'rm -rf -- "${work}"' EXIT
name="px4_drv-synology-${RELEASE_NAME}-source"
stage="${work}/${name}"
mkdir -p "${stage}/px4_drv" "${stage}/synology-make-px4_drv" "${stage}/build-info"

git init -q "${work}/upstream"
git -C "${work}/upstream" fetch -q --depth 1 "${PX4DRV_URL}" "${ref}"
[ "$(git -C "${work}/upstream" rev-parse FETCH_HEAD)" = "${ref}" ] || { echo "fetched commit differs" >&2; exit 1; }
git -C "${work}/upstream" archive FETCH_HEAD -- "${PX4DRV_PATHS[@]}" | tar -x -C "${stage}/px4_drv"
echo "${ref}" > "${stage}/px4_drv/UPSTREAM_COMMIT"

git -C "${REPO_DIR}" archive HEAD | tar -x -C "${stage}/synology-make-px4_drv"
echo "${repo_commit}" > "${stage}/synology-make-px4_drv/REPOSITORY_COMMIT"

cp -- "${stage}/px4_drv/LICENSE" "${stage}/COPYING"
cp -- "${REPO_DIR}/LICENSE" "${stage}/LICENSE.MIT"
for f in "$@"; do
	cp -- "${f}" "${stage}/build-info/$(basename -- "${f}")"
done

render() {
	sed -e "s/@RELEASE@/${RELEASE_NAME}/g" -e "s/@PX4DRV_REF@/${ref}/g" \
		-e "s/@REPO_COMMIT@/${repo_commit}/g" -e "s#@PX4DRV_REPO@#${PX4DRV_REPO}#g" "$1"
}
render "${REPO_DIR}/docs/release/NOTICE.md.in" > "${stage}/NOTICE.md"
render "${REPO_DIR}/docs/release/BUILD.md.in" > "${stage}/BUILD.md"

mkdir -p -- "$(dirname -- "${out}")"
tar --sort=name --mtime="@${SOURCE_DATE_EPOCH}" --owner=0 --group=0 --numeric-owner \
	--format=gnu -C "${work}" -cf - "${name}" | gzip -n -9 > "${out}"
echo "wrote ${out} (px4_drv ${ref}, repository ${repo_commit})"
