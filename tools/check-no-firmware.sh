#!/bin/bash
#
# 配布物や公開 CI artifact にするディレクトリに、再配布許諾を確認できていない
# ファイル（PLEX のドライバ ZIP・.sys、抽出済みファームウェア）が混入していないか検査する。
#
#   tools/check-no-firmware.sh DIR...
#
# 次のいずれかに当たるファイルがあれば一覧を表示して非ゼロで終了する。
#   - 名前が *.sys・*.zip・*.bin（大文字小文字を問わない）
#   - 内容が既知のファームウェアと同じ（上流 etc/it930x-firmware.bin を含む）
#   - Windows の実行形式（先頭が "MZ"）
#   - シンボリックリンク（リンク先の内容を検査できないため）

set -Eeuo pipefail

# 上流 tsukumijima/px4_drv の etc/it930x-firmware.bin（3b3c5bedf0eefd87885e1c511ede20057f86130a 時点）
KNOWN_FIRMWARE_SHA256=(
	5213a5a38872661277a2cc1b2dfdfe88faf06f41205f460f3b51857f0568b484
)
# 追加で禁止する SHA-256（空白区切り。利用者が抽出したファームウェアなど）
read -r -a extra <<< "${EXTRA_FORBIDDEN_SHA256:-}"
KNOWN_FIRMWARE_SHA256+=("${extra[@]}")
readonly KNOWN_FIRMWARE_SHA256

[ $# -gt 0 ] || { echo "usage: $0 DIR..." >&2; exit 2; }

found=0
while IFS= read -r -d '' f; do
	reason=""
	if [ -L "${f}" ]; then
		reason="symbolic link"
	fi
	case "${f,,}" in
		*.sys|*.zip|*.bin) [ -n "${reason}" ] || reason="forbidden file type" ;;
	esac
	if [ -z "${reason}" ]; then
		sum="$(sha256sum -- "${f}" | cut -d' ' -f1)"
		for k in "${KNOWN_FIRMWARE_SHA256[@]}"; do
			[ "${sum}" = "${k}" ] && reason="known firmware content"
		done
	fi
	if [ -z "${reason}" ] && [ "$(head -c 2 -- "${f}")" = "MZ" ]; then
		reason="Windows executable"
	fi
	if [ -n "${reason}" ]; then
		echo "NOT ALLOWED (${reason}): ${f}" >&2
		found=1
	fi
done < <(find "$@" \( -type f -o -type l \) -print0)

if [ "${found}" -ne 0 ]; then
	exit 1
fi
echo "OK: no firmware, PLEX driver or archive in: $*"
