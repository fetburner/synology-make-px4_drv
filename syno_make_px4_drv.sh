#!/bin/bash
#
# Synology DSM 向けに px4_drv.ko をビルドする。利用者が用意した PLEX 公式ドライバから
# ファームウェア（it930x-firmware.bin）を抽出することもできる。
#
#   BUILD_MODE=module    px4_drv.ko と build-info.json を作る（PLEX ドライバ不要）
#   BUILD_MODE=firmware  it930x-firmware.bin と firmware-info.json を作る（Synology の環境不要）
#   BUILD_MODE=all       両方を作る（両方が成功した場合だけ成功）
#
# BUILD_MODE を省略すると、PLEX_DRIVER が指定されていれば all、なければ module になる
# （PLEX ドライバなしの docker run が従来どおり動くようにするため）。
#
# すべての入力は環境変数で指定でき、既定値は再現可能な値に固定している。
# 途中のどの段階で失敗しても非ゼロで終了する。成果物は一時ディレクトリで生成し、
# そのモードの成果物がすべて揃って検査に通った場合だけ出力先へ置く。

set -Eeuo pipefail

# 相対パスを cd && pwd で絶対パスにするため、CDPATH で別のディレクトリに解決されたり
# cd が標準出力に表示したりしないようにする
unset CDPATH

# ---------------------------------------------------------------------------
# 入力（環境変数で上書き可能）
# ---------------------------------------------------------------------------

# 省略時は PLEX_DRIVER の有無で決める。all を明示して PLEX_DRIVER がなければ失敗する
if [ -z "${BUILD_MODE:-}" ]; then
	if [ -n "${PLEX_DRIVER:-}" ]; then BUILD_MODE=all; else BUILD_MODE=module; fi
fi
case "${BUILD_MODE}" in
	all) BUILD_MODULE=1; BUILD_FIRMWARE=1 ;;
	module) BUILD_MODULE=1; BUILD_FIRMWARE=0 ;;
	firmware) BUILD_MODULE=0; BUILD_FIRMWARE=1 ;;
	*) echo "BUILD_MODE must be all, module or firmware: '${BUILD_MODE}'" >&2; exit 1 ;;
esac

# 既定のドライバ: tsukumijima/px4_drv v0.7.2 (develop, 2026-12-07)
# ソースは git でコミット SHA を指定して取得する。git がオブジェクトのハッシュを検査するため、
# 取得した内容はこの SHA に一致する（GitHub の自動生成 tarball はバイト列が安定しない）。
readonly DEFAULT_PX4DRV_REF="3b3c5bedf0eefd87885e1c511ede20057f86130a"

PX4DRV_REPO="${PX4DRV_REPO:-tsukumijima/px4_drv}"
PX4DRV_URL="${PX4DRV_URL:-https://github.com/${PX4DRV_REPO}.git}"
PX4DRV_REF="${PX4DRV_REF:-${DEFAULT_PX4DRV_REF}}"
# 配布したソース一式から再ビルドするときは、取得の代わりにこのディレクトリのソースを使う。
# ディレクトリの UPSTREAM_COMMIT に書かれたコミットが PX4DRV_REF と一致する必要がある。
PX4DRV_SRC_DIR="${PX4DRV_SRC_DIR:-}"

# ファームウェアの抽出元。PLEX 公式サイトから利用条件に従って入手したドライバの
# ZIP または .sys を利用者が指定する（このリポジトリは取得も配布もしない）。
PLEX_DRIVER="${PLEX_DRIVER:-}"
# ZIP に .sys が複数あるときに使うものを指定する（例: pxw3u4_BDA_ver1x64/PXW3U4.sys）
PLEX_ZIP_MEMBER="${PLEX_ZIP_MEMBER:-}"
PLEX_DRIVER_SHA256="${PLEX_DRIVER_SHA256:-}"
# 指定すると、fwtool が照合したドライバ名がこの文字列で始まることを要求する（例: PX-W3U4）
PLEX_DRIVER_DESCRIPTION="${PLEX_DRIVER_DESCRIPTION:-}"
# 1 にすると、出力先に内容の異なる it930x-firmware.bin があっても上書きする
FIRMWARE_OVERWRITE="${FIRMWARE_OVERWRITE:-0}"

BUILD_ENV_ROOT="${BUILD_ENV_ROOT:-/build_env}"
PX4DRV_BUILD_PATH="${PX4DRV_BUILD_PATH:-${BUILD_ENV_ROOT}/toolkit}"
# 利用者が OUTPUT_DIR を指定したか（コンテナ外で既定の出力先を作らないために使う）
OUTPUT_DIR_GIVEN="${OUTPUT_DIR:+1}"
OUTPUT_DIR="${OUTPUT_DIR:-${PX4DRV_BUILD_PATH}/results_file/px4_drv}"

if [ "${BUILD_MODULE}" = 1 ]; then
	DSM_VER="${DSM_VER:?DSM_VER is not set}"
fi
DSM_VER="${DSM_VER:-}"
DSM_PLATFORM="${DSM_PLATFORM:-unknown}"
TOOLKIT_IMAGE="${TOOLKIT_IMAGE:-unknown}"
BASE_IMAGE="${BASE_IMAGE:-unknown}"
# Toolkit の取得元ファイルの記録（任意）。fetch-toolkit.sh が書き出す、1 行 1 ファイルの
#   "<sha256>  <name>  verified"    SHA256SUMS と一致した
#   "<sha256>  <name>  unverified"  SHA256SUMS に載っていなかった（TOOLKIT_ALLOW_UNPINNED=1 のビルド）
# 形式に合わない行があれば失敗する。未指定（従来の Dockerfile）なら build-info.json では null / [] にする。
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
	if [ "${BUILD_MODULE}" = 1 ]; then
		rm -rf -- "${BUILD_ENV_ROOT}${CHROOT_SRC_DIR}/driver" "${BUILD_ENV_ROOT}${CHROOT_SRC_DIR}/include"
	fi
}

trap on_error ERR
trap cleanup EXIT

step() {
	STEP="$1"
	echo "--------------------------------------------------"
	echo "${STEP}"
	echo "--------------------------------------------------"
}

sha256_of() {
	local out
	if command -v sha256sum > /dev/null; then
		out="$(sha256sum -- "$1")"
	else
		out="$(shasum -a 256 -- "$1")"
	fi
	printf '%s' "${out%% *}"
}

verify_sha256() {
	# $1: file, $2: expected (empty = record only), $3: label
	local actual
	actual="$(sha256_of "$1")"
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

step "check inputs (mode: ${BUILD_MODE})"
log "build mode: ${BUILD_MODE}"
[[ "${PX4DRV_REF}" =~ ^[0-9a-f]{40}$ ]] || die "PX4DRV_REF must be a full 40-character commit SHA: '${PX4DRV_REF}'"
if [ "${BUILD_MODULE}" = 1 ]; then
	[ -d "${BUILD_ENV_ROOT}" ] || die "build environment not found: ${BUILD_ENV_ROOT}"
	[ -d "${BUILD_ENV_ROOT}${KSRC}" ] || die "kernel build tree not found: ${BUILD_ENV_ROOT}${KSRC}"
fi
if [ "${BUILD_FIRMWARE}" = 1 ]; then
	[ -n "${PLEX_DRIVER}" ] || die "PLEX_DRIVER is not set. Download the driver from PLEX's official site and set PLEX_DRIVER to the .zip or .sys, or use BUILD_MODE=module to build only px4_drv.ko"
	[ -f "${PLEX_DRIVER}" ] && [ -s "${PLEX_DRIVER}" ] || die "PLEX driver not found or empty: ${PLEX_DRIVER}"
	case "${PLEX_DRIVER}" in
		*.zip|*.ZIP|*.sys|*.SYS) ;;
		*) die "PLEX_DRIVER must be a .zip or .sys file: ${PLEX_DRIVER}" ;;
	esac
	[ "${FIRMWARE_OVERWRITE}" = 0 ] || [ "${FIRMWARE_OVERWRITE}" = 1 ] || die "FIRMWARE_OVERWRITE must be 0 or 1"
fi
# コンテナ外で既定の出力先（/build_env/...）をホストに作ってしまわないようにする
if [ -z "${OUTPUT_DIR_GIVEN}" ] && [ ! -d "${PX4DRV_BUILD_PATH}" ]; then
	die "OUTPUT_DIR is not set and ${PX4DRV_BUILD_PATH} does not exist; set OUTPUT_DIR to the directory for the artifacts"
fi
mkdir -p -- "${OUTPUT_DIR}"
# fwtool などを別のディレクトリで実行するため、パスはすべて絶対パスにする
OUTPUT_DIR="$(cd -- "${OUTPUT_DIR}" && pwd)"
if [ "${BUILD_FIRMWARE}" = 1 ]; then
	PLEX_DRIVER="$(cd -- "$(dirname -- "${PLEX_DRIVER}")" && pwd)/$(basename -- "${PLEX_DRIVER}")"
fi
if [ -d "${PX4DRV_BUILD_PATH}" ]; then
	WORK_DIR="$(mktemp -d "${PX4DRV_BUILD_PATH}/work.XXXXXX")"
else
	WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/syno_make_px4_drv.XXXXXX")"
fi
WORK_DIR="$(cd -- "${WORK_DIR}" && pwd)"
# 出力先と同じファイルシステム上に作り、最後の mv を rename で済ませる
STAGE_DIR="$(mktemp -d "${OUTPUT_DIR}/.stage.XXXXXX")"

if [ -n "${PX4DRV_SRC_DIR}" ]; then
	step "use px4_drv source in ${PX4DRV_SRC_DIR}"
	[ -s "${PX4DRV_SRC_DIR}/UPSTREAM_COMMIT" ] || die "UPSTREAM_COMMIT not found in ${PX4DRV_SRC_DIR}"
	px4drv_commit="$(tr -d '[:space:]' < "${PX4DRV_SRC_DIR}/UPSTREAM_COMMIT")"
	[ "${px4drv_commit}" = "${PX4DRV_REF}" ] || die "source directory is ${px4drv_commit}, expected ${PX4DRV_REF}"
	mkdir -p -- "${WORK_DIR}/px4_drv"
	cp -R -- "${PX4DRV_SRC_DIR}/." "${WORK_DIR}/px4_drv/"
	# ディレクトリの内容を git のツリー SHA で記録する（上流のツリーの一部なので値は異なる）
	git -C "${WORK_DIR}/px4_drv" init -q
	git -C "${WORK_DIR}/px4_drv" add -A
	px4drv_tree="$(git -C "${WORK_DIR}/px4_drv" write-tree)"
	px4drv_source="directory"
else
	step "fetch px4_drv ${PX4DRV_REPO}@${PX4DRV_REF}"
	git init -q "${WORK_DIR}/px4_drv"
	git -C "${WORK_DIR}/px4_drv" fetch -q --depth 1 "${PX4DRV_URL}" "${PX4DRV_REF}"
	git -C "${WORK_DIR}/px4_drv" -c advice.detachedHead=false checkout -q FETCH_HEAD
	px4drv_commit="$(git -C "${WORK_DIR}/px4_drv" rev-parse HEAD)"
	[ "${px4drv_commit}" = "${PX4DRV_REF}" ] || die "fetched commit ${px4drv_commit} differs from ${PX4DRV_REF}"
	px4drv_tree="$(git -C "${WORK_DIR}/px4_drv" rev-parse 'HEAD^{tree}')"
	px4drv_source="git"
fi
required_dirs=(driver include)
[ "${BUILD_FIRMWARE}" = 1 ] && required_dirs+=(fwtool)
for d in "${required_dirs[@]}"; do
	[ -d "${WORK_DIR}/px4_drv/${d}" ] || die "px4_drv source is missing '${d}/'"
done

px4drv_json() {
	cat <<EOF
  "px4_drv": {
    "repository": "$(json_escape "${PX4DRV_REPO}")",
    "commit": "${px4drv_commit}",
    "tree": "${px4drv_tree}",
    "source": "${px4drv_source}"
  },
EOF
}

extract_firmware() {
	local c plex_sys plex_driver_sha256 plex_member="" plex_description fw_sha256 fw_matches_upstream=""

	step "build fwtool"
	make -C "${WORK_DIR}/px4_drv/fwtool"

	step "read PLEX driver"
	plex_driver_sha256="$(verify_sha256 "${PLEX_DRIVER}" "${PLEX_DRIVER_SHA256}" "PLEX driver")"
	mkdir -p -- "${WORK_DIR}/plex"
	case "${PLEX_DRIVER}" in
		*.zip|*.ZIP)
			plex_member="${PLEX_ZIP_MEMBER}"
			if [ -z "${plex_member}" ]; then
				local members
				members="$(unzip -Z1 "${PLEX_DRIVER}" | grep -i '\.sys$' || true)"
				[ -n "${members}" ] || die "no .sys file in ${PLEX_DRIVER}"
				[ "$(printf '%s\n' "${members}" | wc -l)" -eq 1 ] \
					|| die "several .sys files in ${PLEX_DRIVER}; set PLEX_ZIP_MEMBER to one of:"$'\n'"${members}"
				plex_member="${members}"
			fi
			# unzip はメンバー名をワイルドカードとして解釈するため、文字どおりに照合させる
			local pattern="${plex_member}"
			pattern="${pattern//\\/\\\\}"
			for c in '[' ']' '*' '?'; do pattern="${pattern//"${c}"/\\"${c}"}"; done
			unzip -oj "${PLEX_DRIVER}" "${pattern}" -d "${WORK_DIR}/plex"
			plex_sys="${WORK_DIR}/plex/$(basename -- "${plex_member}")"
			[ -s "${plex_sys}" ] || die "PLEX driver file not found in archive: ${plex_member}"
			;;
		*)
			plex_sys="${WORK_DIR}/plex/driver.sys"
			cp -- "${PLEX_DRIVER}" "${plex_sys}"
			;;
	esac

	step "extract firmware"
	# fwtool はサイズと CRC32 で既知のドライバか照合するが、ファームウェア部の CRC32
	# 不一致でも終了コード 0 を返すことがあるため、出力と "OK." の表示も確認する。
	(cd "${WORK_DIR}/px4_drv/fwtool" && ./fwtool "${plex_sys}" "${STAGE_DIR}/it930x-firmware.bin") \
		2> "${WORK_DIR}/fwtool.log" || { cat "${WORK_DIR}/fwtool.log" >&2; die "fwtool failed"; }
	cat "${WORK_DIR}/fwtool.log" >&2
	grep -qx 'OK\.' "${WORK_DIR}/fwtool.log" || die "fwtool did not report success"
	plex_description="$(sed -n 's/^Driver description: //p' "${WORK_DIR}/fwtool.log")"
	plex_description="${plex_description%%$'\n'*}"
	[ -n "${plex_description}" ] || die "fwtool did not report the driver description"
	case "${plex_description}" in
		"${PLEX_DRIVER_DESCRIPTION}"*) ;;
		*) die "unexpected driver description: '${plex_description}' (expected '${PLEX_DRIVER_DESCRIPTION}...')" ;;
	esac
	[ -s "${STAGE_DIR}/it930x-firmware.bin" ] || die "firmware was not generated"

	fw_sha256="$(sha256_of "${STAGE_DIR}/it930x-firmware.bin")"
	if [ -f "${WORK_DIR}/px4_drv/etc/it930x-firmware.bin" ] \
		&& [ "$(sha256_of "${WORK_DIR}/px4_drv/etc/it930x-firmware.bin")" = "${fw_sha256}" ]; then
		fw_matches_upstream=yes
	fi

	if [ -e "${OUTPUT_DIR}/it930x-firmware.bin" ] && [ "${FIRMWARE_OVERWRITE}" != 1 ] \
		&& [ "$(sha256_of "${OUTPUT_DIR}/it930x-firmware.bin")" != "${fw_sha256}" ]; then
		die "${OUTPUT_DIR}/it930x-firmware.bin already exists with different content; move it away or set FIRMWARE_OVERWRITE=1"
	fi

	cat > "${STAGE_DIR}/firmware-info.json" <<EOF
{
  "schema": 1,
  "built_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "repository_sha": "$(json_escape "${REPO_SHA}")",
$(px4drv_json)
  "source": {
    "file": "$(json_escape "$(basename -- "${PLEX_DRIVER}")")",
    "member": "$(json_escape "${plex_member}")",
    "sha256": "${plex_driver_sha256}",
    "sha256_pinned": $(json_bool "${PLEX_DRIVER_SHA256}"),
    "driver_description": "$(json_escape "${plex_description}")"
  },
  "artifacts": {
    "it930x-firmware.bin": {
      "sha256": "${fw_sha256}",
      "matches_upstream_etc": $(json_bool "${fw_matches_upstream}")
    }
  }
}
EOF
}

build_module() {
	local kernel_release="" compiler_version vermagic ko_sha256 toolkit_files_json="[]" toolkit_verified_json=null sep="" sum name status extra verified all_verified=true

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

	ko_sha256="$(sha256_of "${STAGE_DIR}/px4_drv.ko")"

	if [ -n "${TOOLKIT_FILES}" ]; then
		[ -s "${TOOLKIT_FILES}" ] || die "toolkit file list not found: ${TOOLKIT_FILES}"
		toolkit_files_json="["
		while read -r sum name status extra || [ -n "${sum}" ]; do
			[ -n "${sum}" ] || continue
			[[ "${sum}" =~ ^[0-9a-f]{64}$ ]] || die "malformed SHA-256 in ${TOOLKIT_FILES}: '${sum}'"
			[[ "${name}" =~ ^[A-Za-z0-9._+-]+$ ]] || die "malformed file name in ${TOOLKIT_FILES}: '${name}'"
			[ -z "${extra}" ] || die "unexpected extra fields in ${TOOLKIT_FILES}: '${name}'"
			case "${status}" in
				verified) verified=true ;;
				unverified) verified=false; all_verified=false ;;
				*) die "malformed status for ${name} in ${TOOLKIT_FILES} (expected verified or unverified): '${status}'" ;;
			esac
			toolkit_files_json+="${sep}{\"name\": \"${name}\", \"sha256\": \"${sum}\", \"verified\": ${verified}}"
			sep=", "
		done < "${TOOLKIT_FILES}"
		[ -n "${sep}" ] || die "no toolkit files listed in ${TOOLKIT_FILES}"
		toolkit_files_json+="]"
		toolkit_verified_json="${all_verified}"
	fi

	cat > "${STAGE_DIR}/build-info.json" <<EOF
{
  "schema": 1,
  "built_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "dsm_version": "$(json_escape "${DSM_VER}")",
  "platform": "$(json_escape "${DSM_PLATFORM}")",
  "toolkit_image": "$(json_escape "${TOOLKIT_IMAGE}")",
  "toolkit_files": ${toolkit_files_json},
  "toolkit_verified": ${toolkit_verified_json},
  "base_image": "$(json_escape "${BASE_IMAGE}")",
  "kernel_release": "$(json_escape "${kernel_release}")",
  "ksrc": "$(json_escape "${KSRC}")",
  "compiler": "$(json_escape "${compiler_version}")",
  "repository_sha": "$(json_escape "${REPO_SHA}")",
$(px4drv_json)
  "artifacts": {
    "px4_drv.ko": {
      "sha256": "${ko_sha256}",
      "vermagic": "$(json_escape "${vermagic}")"
    }
  }
}
EOF
}

artifacts=()
if [ "${BUILD_FIRMWARE}" = 1 ]; then
	extract_firmware
	artifacts+=(it930x-firmware.bin firmware-info.json)
fi
if [ "${BUILD_MODULE}" = 1 ]; then
	build_module
	artifacts+=(px4_drv.ko build-info.json)
fi

step "install artifacts"
for f in "${artifacts[@]}"; do
	[ -s "${STAGE_DIR}/${f}" ] || die "artifact is missing: ${f}"
done
# 古い情報ファイルを先に消し、新しい成果物と古い情報の組み合わせが残らないようにする
for f in "${artifacts[@]}"; do
	case "${f}" in *.json) rm -f -- "${OUTPUT_DIR:?}/${f}" ;; esac
done
for f in "${artifacts[@]}"; do
	case "${f}" in *.json) ;; *) mv -f -- "${STAGE_DIR}/${f}" "${OUTPUT_DIR}/${f}" ;; esac
done
for f in "${artifacts[@]}"; do
	case "${f}" in *.json) mv -f -- "${STAGE_DIR}/${f}" "${OUTPUT_DIR}/${f}" ;; esac
done

STEP="done"
echo "=================================================="
echo "completed builds (mode: ${BUILD_MODE})."
for f in "${artifacts[@]}"; do
	echo " - ${OUTPUT_DIR}/${f}"
done
echo "=================================================="
