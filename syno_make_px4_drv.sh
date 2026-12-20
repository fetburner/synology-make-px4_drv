#!/bin/bash
#
# Synology DSM 向けに px4_drv.ko をビルドし、PX-W3U4 用ファームウェアを抽出する。
#
# すべての入力は環境変数で指定でき、既定値は再現可能な値に固定している。
# 途中のどの段階で失敗しても非ゼロで終了し、成果物は一時ディレクトリで生成して
# px4_drv.ko と it930x-firmware.bin の両方が揃い、検査に通った場合だけ出力先へ置く。

set -Eeuo pipefail

# ---------------------------------------------------------------------------
# 入力（環境変数で上書き可能）
# ---------------------------------------------------------------------------

# 既定のドライバ: tsukumijima/px4_drv v0.7.2 (develop, 2026-12-07)
readonly DEFAULT_PX4DRV_REF="3b3c5bedf0eefd87885e1c511ede20057f86130a"
readonly DEFAULT_PX4DRV_SHA256="bed0a592eb3a63e0454e66e8f0ae81a568cca800a893f61cc8161c26dd9e6219"

PX4DRV_REPO="${PX4DRV_REPO:-tsukumijima/px4_drv}"
PX4DRV_REF="${PX4DRV_REF:-${DEFAULT_PX4DRV_REF}}"
if [ -z "${PX4DRV_SHA256+x}" ]; then
	if [ "${PX4DRV_REPO}" = "tsukumijima/px4_drv" ] && [ "${PX4DRV_REF}" = "${DEFAULT_PX4DRV_REF}" ]; then
		PX4DRV_SHA256="${DEFAULT_PX4DRV_SHA256}"
	else
		PX4DRV_SHA256=""
	fi
fi

PLEX_ZIP_URL="${PLEX_ZIP_URL:-http://plex-net.co.jp/plex/pxw3u4/pxw3u4_BDA_ver1x64.zip}"
PLEX_ZIP_MEMBER="${PLEX_ZIP_MEMBER:-pxw3u4_BDA_ver1x64/PXW3U4.sys}"
PLEX_ZIP_SHA256="${PLEX_ZIP_SHA256:-}"
# fwtool が照合した driver description がこの文字列で始まることを要求する
PLEX_DRIVER_DESCRIPTION="${PLEX_DRIVER_DESCRIPTION:-PX-W3U4 BDA}"

BUILD_ENV_ROOT="${BUILD_ENV_ROOT:-/build_env}"
PX4DRV_BUILD_PATH="${PX4DRV_BUILD_PATH:-${BUILD_ENV_ROOT}/toolkit}"
OUTPUT_DIR="${OUTPUT_DIR:-${PX4DRV_BUILD_PATH}/results_file/px4_drv}"

DSM_VER="${DSM_VER:?DSM_VER is not set}"
DSM_PLATFORM="${DSM_PLATFORM:-unknown}"
TOOLKIT_IMAGE="${TOOLKIT_IMAGE:-unknown}"
BASE_IMAGE="${BASE_IMAGE:-unknown}"
# Toolkit の取得元ファイルと SHA-256（"<sha256>  <name>" 形式、任意）
TOOLKIT_FILES="${TOOLKIT_FILES:-}"
REPO_SHA="${REPO_SHA:-unknown}"

export CROSS_COMPILE="${CROSS_COMPILE:-/usr/local/x86_64-pc-linux-gnu/bin/x86_64-pc-linux-gnu-}"
export ARCH="${ARCH:-x86_64}"
export KSRC="${KSRC:-/usr/local/x86_64-pc-linux-gnu/x86_64-pc-linux-gnu/sys-root/usr/lib/modules/DSM-${DSM_VER}/build}"

readonly CHROOT_SRC_DIR="/usr/local/src"

# ---------------------------------------------------------------------------
# 共通処理
# ---------------------------------------------------------------------------

STEP="init"
WORK_DIR=""
STAGE_DIR=""

log() {
	echo "[syno_make_px4_drv] $*" >&2
}

die() {
	log "ERROR: $*"
	exit 1
}

on_error() {
	local status=$?
	log "FAILED at step '${STEP}' (exit ${status})"
	exit "${status}"
}

cleanup() {
	if [ -n "${WORK_DIR}" ] && [ -d "${WORK_DIR}" ]; then
		rm -rf -- "${WORK_DIR}"
	fi
	if [ -n "${STAGE_DIR}" ] && [ -d "${STAGE_DIR}" ]; then
		rm -rf -- "${STAGE_DIR}"
	fi
	rm -rf -- "${BUILD_ENV_ROOT}${CHROOT_SRC_DIR}/driver" "${BUILD_ENV_ROOT}${CHROOT_SRC_DIR}/include"
}

trap on_error ERR
trap cleanup EXIT

step() {
	STEP="$1"
	echo "--------------------------------------------------"
	echo "${STEP}"
	echo "--------------------------------------------------"
}

verify_sha256() {
	# $1: file, $2: expected (empty = record only), $3: label
	local actual
	actual="$(sha256sum -- "$1" | cut -d' ' -f1)"
	if [ -z "$2" ]; then
		log "WARNING: no expected SHA-256 for $3; got ${actual}"
	elif [ "${actual}" != "$2" ]; then
		die "SHA-256 mismatch for $3: expected $2, got ${actual}"
	else
		log "SHA-256 OK for $3"
	fi
	printf '%s' "${actual}"
}

json_escape() {
	local s="$1"
	s="${s//\\/\\\\}"
	s="${s//\"/\\\"}"
	s="${s//$'\n'/ }"
	s="${s//$'\t'/ }"
	printf '%s' "${s}"
}

json_bool() {
	if [ -n "$1" ]; then echo true; else echo false; fi
}

# ---------------------------------------------------------------------------
# ビルド
# ---------------------------------------------------------------------------

step "check inputs"
[[ "${PX4DRV_REF}" =~ ^[0-9a-f]{40}$ ]] || die "PX4DRV_REF must be a full 40-character commit SHA: '${PX4DRV_REF}'"
[ -d "${BUILD_ENV_ROOT}" ] || die "build environment not found: ${BUILD_ENV_ROOT}"
[ -d "${BUILD_ENV_ROOT}${KSRC}" ] || die "kernel build tree not found: ${BUILD_ENV_ROOT}${KSRC}"
mkdir -p -- "${PX4DRV_BUILD_PATH}" "${OUTPUT_DIR}"
WORK_DIR="$(mktemp -d "${PX4DRV_BUILD_PATH}/work.XXXXXX")"
# 出力先と同じファイルシステム上に作り、最後の mv を rename で済ませる
STAGE_DIR="$(mktemp -d "${OUTPUT_DIR}/.stage.XXXXXX")"

step "download px4_drv ${PX4DRV_REPO}@${PX4DRV_REF}"
curl -fsSL --retry 3 -o "${WORK_DIR}/px4_drv.tar.gz" \
	"https://github.com/${PX4DRV_REPO}/archive/${PX4DRV_REF}.tar.gz"
px4drv_tarball_sha256="$(verify_sha256 "${WORK_DIR}/px4_drv.tar.gz" "${PX4DRV_SHA256}" "px4_drv source tarball")"

step "extract px4_drv"
mkdir -p -- "${WORK_DIR}/px4_drv"
tar -xzf "${WORK_DIR}/px4_drv.tar.gz" -C "${WORK_DIR}/px4_drv" --strip-components=1
for d in driver include fwtool; do
	[ -d "${WORK_DIR}/px4_drv/${d}" ] || die "px4_drv source is missing '${d}/'"
done

step "build fwtool"
make -C "${WORK_DIR}/px4_drv/fwtool"

step "download PLEX driver"
curl -fsSL --retry 3 -o "${WORK_DIR}/plex.zip" "${PLEX_ZIP_URL}"
plex_zip_sha256="$(verify_sha256 "${WORK_DIR}/plex.zip" "${PLEX_ZIP_SHA256}" "PLEX driver archive")"
unzip -oj "${WORK_DIR}/plex.zip" "${PLEX_ZIP_MEMBER}" -d "${WORK_DIR}/plex"
plex_sys="${WORK_DIR}/plex/$(basename -- "${PLEX_ZIP_MEMBER}")"
[ -s "${plex_sys}" ] || die "PLEX driver file not found in archive: ${PLEX_ZIP_MEMBER}"

step "extract firmware"
# fwtool はサイズと CRC32 で既知のドライバか照合するが、ファームウェア部の CRC32
# 不一致でも終了コード 0 を返すことがあるため、出力と "OK." の表示も確認する。
(cd "${WORK_DIR}/px4_drv/fwtool" && ./fwtool "${plex_sys}" "${STAGE_DIR}/it930x-firmware.bin") \
	2> "${WORK_DIR}/fwtool.log" || { cat "${WORK_DIR}/fwtool.log" >&2; die "fwtool failed"; }
cat "${WORK_DIR}/fwtool.log" >&2
grep -qx 'OK\.' "${WORK_DIR}/fwtool.log" || die "fwtool did not report success"
plex_description="$(sed -n 's/^Driver description: //p' "${WORK_DIR}/fwtool.log")"
plex_description="${plex_description%%$'\n'*}"
case "${plex_description}" in
	"${PLEX_DRIVER_DESCRIPTION}"*) ;;
	*) die "unexpected driver description: '${plex_description}'" ;;
esac
[ -s "${STAGE_DIR}/it930x-firmware.bin" ] || die "firmware was not generated"

step "build px4_drv.ko for DSM ${DSM_VER} (${DSM_PLATFORM})"
rm -rf -- "${BUILD_ENV_ROOT}${CHROOT_SRC_DIR}/driver" "${BUILD_ENV_ROOT}${CHROOT_SRC_DIR}/include"
mkdir -p -- "${BUILD_ENV_ROOT}${CHROOT_SRC_DIR}"
cp -R -- "${WORK_DIR}/px4_drv/driver" "${WORK_DIR}/px4_drv/include" "${BUILD_ENV_ROOT}${CHROOT_SRC_DIR}/"
# Makefile を書き換えず、カーネルビルドツリーは KDIR で渡す（${KSRC} は chroot 内で展開する）
# shellcheck disable=SC2016
chroot "${BUILD_ENV_ROOT}" /bin/bash -c 'set -e; cd /usr/local/src/driver; make KDIR="${KSRC}"'
[ -s "${BUILD_ENV_ROOT}${CHROOT_SRC_DIR}/driver/px4_drv.ko" ] || die "px4_drv.ko was not generated"
cp -- "${BUILD_ENV_ROOT}${CHROOT_SRC_DIR}/driver/px4_drv.ko" "${STAGE_DIR}/px4_drv.ko"

step "collect build information"
kernel_release=""
if [ -f "${BUILD_ENV_ROOT}${KSRC}/include/config/kernel.release" ]; then
	kernel_release="$(< "${BUILD_ENV_ROOT}${KSRC}/include/config/kernel.release")"
elif [ -f "${BUILD_ENV_ROOT}${KSRC}/include/generated/utsrelease.h" ]; then
	kernel_release="$(sed -n 's/^#define UTS_RELEASE "\(.*\)"$/\1/p' "${BUILD_ENV_ROOT}${KSRC}/include/generated/utsrelease.h")"
fi
kernel_release="${kernel_release%%$'\n'*}"
[ -n "${kernel_release}" ] || die "could not determine kernel release from ${KSRC}"

compiler_version="$(chroot "${BUILD_ENV_ROOT}" "${CROSS_COMPILE}gcc" --version)"
compiler_version="${compiler_version%%$'\n'*}"
[ -n "${compiler_version}" ] || die "could not determine compiler version"

# .modinfo は NUL 区切りの key=value 列
vermagic="$(tr '\0' '\n' < "${STAGE_DIR}/px4_drv.ko" | sed -n 's/^vermagic=//p')"
vermagic="${vermagic%%$'\n'*}"
[ -n "${vermagic}" ] || die "vermagic not found in px4_drv.ko"
case "${vermagic}" in
	"${kernel_release} "*|"${kernel_release}") ;;
	*) die "vermagic '${vermagic}' does not match kernel release '${kernel_release}'" ;;
esac

ko_sha256="$(sha256sum -- "${STAGE_DIR}/px4_drv.ko" | cut -d' ' -f1)"
fw_sha256="$(sha256sum -- "${STAGE_DIR}/it930x-firmware.bin" | cut -d' ' -f1)"
fw_matches_upstream=""
if [ -f "${WORK_DIR}/px4_drv/etc/it930x-firmware.bin" ] \
	&& [ "$(sha256sum -- "${WORK_DIR}/px4_drv/etc/it930x-firmware.bin" | cut -d' ' -f1)" = "${fw_sha256}" ]; then
	fw_matches_upstream=yes
fi

toolkit_files_json="[]"
if [ -n "${TOOLKIT_FILES}" ]; then
	[ -s "${TOOLKIT_FILES}" ] || die "toolkit file list not found: ${TOOLKIT_FILES}"
	toolkit_files_json="["
	sep=""
	while read -r sum name; do
		[ -n "${sum}" ] || continue
		toolkit_files_json+="${sep}{\"name\": \"$(json_escape "${name}")\", \"sha256\": \"$(json_escape "${sum}")\"}"
		sep=", "
	done < "${TOOLKIT_FILES}"
	toolkit_files_json+="]"
fi

cat > "${STAGE_DIR}/build-info.json" <<EOF
{
  "schema": 1,
  "built_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "dsm_version": "$(json_escape "${DSM_VER}")",
  "platform": "$(json_escape "${DSM_PLATFORM}")",
  "toolkit_image": "$(json_escape "${TOOLKIT_IMAGE}")",
  "toolkit_files": ${toolkit_files_json},
  "base_image": "$(json_escape "${BASE_IMAGE}")",
  "kernel_release": "$(json_escape "${kernel_release}")",
  "ksrc": "$(json_escape "${KSRC}")",
  "compiler": "$(json_escape "${compiler_version}")",
  "repository_sha": "$(json_escape "${REPO_SHA}")",
  "px4_drv": {
    "repository": "$(json_escape "${PX4DRV_REPO}")",
    "commit": "${PX4DRV_REF}",
    "tarball_sha256": "${px4drv_tarball_sha256}",
    "tarball_sha256_pinned": $(json_bool "${PX4DRV_SHA256}")
  },
  "firmware_source": {
    "url": "$(json_escape "${PLEX_ZIP_URL}")",
    "member": "$(json_escape "${PLEX_ZIP_MEMBER}")",
    "archive_sha256": "${plex_zip_sha256}",
    "archive_sha256_pinned": $(json_bool "${PLEX_ZIP_SHA256}"),
    "driver_description": "$(json_escape "${plex_description}")"
  },
  "artifacts": {
    "px4_drv.ko": {
      "sha256": "${ko_sha256}",
      "vermagic": "$(json_escape "${vermagic}")"
    },
    "it930x-firmware.bin": {
      "sha256": "${fw_sha256}",
      "matches_upstream_etc": $(json_bool "${fw_matches_upstream}")
    }
  }
}
EOF

step "install artifacts"
for f in px4_drv.ko it930x-firmware.bin build-info.json; do
	[ -s "${STAGE_DIR}/${f}" ] || die "artifact is missing: ${f}"
done
# 古い build-info.json を先に消し、新しい .ko と古い情報の組み合わせが残らないようにする
rm -f -- "${OUTPUT_DIR}/build-info.json"
mv -f -- "${STAGE_DIR}/px4_drv.ko" "${OUTPUT_DIR}/px4_drv.ko"
mv -f -- "${STAGE_DIR}/it930x-firmware.bin" "${OUTPUT_DIR}/it930x-firmware.bin"
mv -f -- "${STAGE_DIR}/build-info.json" "${OUTPUT_DIR}/build-info.json"

STEP="done"
echo "=================================================="
echo "completed builds."
echo " - ${OUTPUT_DIR}/px4_drv.ko"
echo " - ${OUTPUT_DIR}/it930x-firmware.bin"
echo " - ${OUTPUT_DIR}/build-info.json"
echo "=================================================="
