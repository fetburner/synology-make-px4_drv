#!/bin/bash
#
# syno_make_px4_drv.sh の成功判定と失敗の伝播を、実行モードごとに検査する。
#
# 実際のツールチェインやネットワークは使わず、make・chroot をモックに置き換える。
# px4_drv のソースはローカルの git リポジトリから取得する。
# PLEX の実データや抽出済みファームウェアは使わない（ダミーのバイト列のみ）。
#
# 使い方: bash tests/test_syno_make_px4_drv.sh

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO_ROOT
readonly SCRIPT="${REPO_ROOT}/syno_make_px4_drv.sh"
readonly KREL="4.4.302+"

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf -- "${TMP_ROOT}"' EXIT
readonly FX="${TMP_ROOT}/fixtures"

PASS=0
FAIL=0
FAKE_SHA=""
NO_FWTOOL_SHA=""
SUM_A="$(printf 'a%.0s' $(seq 64))"
SUM_B="$(printf 'b%.0s' $(seq 64))"

# ---------------------------------------------------------------------------
# フィクスチャとモック
# ---------------------------------------------------------------------------

make_fixtures() {
	local src="${FX}/px4_drv.git"
	mkdir -p "${src}"/{driver,include,fwtool,etc}
	echo "obj-m := px4_drv.o" > "${src}/driver/Kbuild"
	echo "/* dummy */" > "${src}/include/dummy.h"
	echo "dummy" > "${src}/fwtool/fwinfo.tsv"
	printf 'dummy-firmware' > "${src}/etc/it930x-firmware.bin"
	git -C "${src}" init -q
	git -C "${src}" add -A
	git -C "${src}" -c user.name=test -c user.email=test@example.com commit -qm fixture
	FAKE_SHA="$(git -C "${src}" rev-parse HEAD)"
	git -C "${src}" rm -rq fwtool
	git -C "${src}" -c user.name=test -c user.email=test@example.com commit -qm "no fwtool"
	NO_FWTOOL_SHA="$(git -C "${src}" rev-parse HEAD)"

	python3 -I - "${FX}" <<'PY'
import os, sys, zipfile
fx = sys.argv[1]
def mk(name, members):
    with zipfile.ZipFile(os.path.join(fx, name), "w") as z:
        for m in members:
            z.writestr(m, b"dummy driver bytes")
mk("plex.zip", ["pxw3u4_BDA_ver1x64/PXW3U4.sys", "pxw3u4_BDA_ver1x64/readme.txt"])
mk("plex-two.zip", ["x64/PXW3U4.sys", "x86/PXW3U4.sys"])
mk("plex-none.zip", ["readme.txt"])
# ワイルドカードとして解釈されると一致するものがなくなるよう、身代わりは入れない
mk("plex-bracket.zip", ["x64[1]/PXW3U4.sys"])
PY
	printf 'dummy driver bytes' > "${FX}/PXW3U4.sys"
	printf 'not a driver' > "${FX}/driver.exe"
}

make_mocks() {
	local bin="${TMP_ROOT}/bin"
	mkdir -p "${bin}"

	# ホスト側の make は fwtool のビルドだけ
	cat > "${bin}/make" <<'SH'
#!/bin/bash
[ "$1" = "-C" ] || exit 2
[ "${MOCK_FAIL:-}" = "make-fwtool" ] && exit 2
cat > "$2/fwtool" <<'FW'
#!/bin/bash
echo "fwtool for px4 drivers" >&2
[ -s "$1" ] || { echo "Failed to load driver file." >&2; exit 1; }
case "${MOCK_FAIL:-}" in
	fwtool-exit) echo "Unknown driver file." >&2; exit 1 ;;
	fwtool-crc) echo "Driver description: PX-W3U4 BDA Ver.1.4 64bit" >&2
	            echo "Incorrect CRC32 checksum!" >&2; exit 0 ;;
	fwtool-desc) echo "Driver description: PX-Q3PE4 BDA Ver.1.4 64bit" >&2
	             printf 'dummy-firmware' > "$2"; echo "OK." >&2; exit 0 ;;
esac
echo "Driver description: PX-W3U4 BDA Ver.1.4 64bit" >&2
printf 'dummy-firmware' > "$2"
echo "OK." >&2
FW
chmod 755 "$2/fwtool"
SH

	# chroot ROOT CMD...: カーネルモジュールのビルドとコンパイラの版を模擬する
	cat > "${bin}/chroot" <<'SH'
#!/bin/bash
root="$1"; shift
touch "${MOCK_CHROOT_MARKER}"
case "$*" in
	*gcc\ --version) echo "x86_64-pc-linux-gnu-gcc (GCC) 12.2.0"; exit 0 ;;
	*make*)
		[ "${MOCK_FAIL:-}" = "make-ko" ] && { echo "make: *** [modules] Error 2" >&2; exit 2; }
		[ "${MOCK_FAIL:-}" = "make-ko-silent" ] && exit 0
		vm="${MOCK_VERMAGIC:-4.4.302+ SMP mod_unload }"
		printf '\x7fELF\0\0license=GPL v2\0vermagic=%s\0name=px4_drv\0' "${vm}" \
			> "${root}/usr/local/src/driver/px4_drv.ko"
		exit 0 ;;
esac
exit 99
SH
	chmod 755 "${bin}"/*
}

# 1 ケース分のサンドボックスを作り、スクリプトを実行する
#   $1: ケース名。以降は env に渡す追加の KEY=VALUE（後に書いたものが優先）
#   STALE=1 なら前回の成果物を置いておく
run_case() {
	local name="$1"; shift
	CASE_DIR="${TMP_ROOT}/case-${name}"
	mkdir -p "${CASE_DIR}/root/ksrc/include/config" "${CASE_DIR}/root/usr/local/src"
	echo "${KREL}" > "${CASE_DIR}/root/ksrc/include/config/kernel.release"
	OUT="${CASE_DIR}/root/toolkit/results_file/px4_drv"
	mkdir -p "${OUT}"
	if [ "${STALE:-0}" = 1 ]; then
		echo stale-ko > "${OUT}/px4_drv.ko"
		echo stale-fw > "${OUT}/it930x-firmware.bin"
		echo '{"stale":true}' > "${OUT}/build-info.json"
		echo '{"stale":true}' > "${OUT}/firmware-info.json"
	fi
	printf '%s  %s  verified\n' "${SUM_A}" base_env-7.2.txz "${SUM_B}" ds.geminilake-7.2.dev.txz > "${CASE_DIR}/toolkit-files.sha256"
	(cd -- "${RUN_CWD:-${PWD}}" && env -i HOME="${CASE_DIR}" PATH="${TMP_ROOT}/bin:/usr/local/bin:/usr/bin:/bin" \
		BUILD_ENV_ROOT="${CASE_DIR}/root" KSRC=/ksrc DSM_VER=7.2 DSM_PLATFORM=geminilake \
		TOOLKIT_IMAGE=test/toolkit@sha256:abc TOOLKIT_FILES="${CASE_DIR}/toolkit-files.sha256" BASE_IMAGE=test/base@sha256:def REPO_SHA=feedface \
		PX4DRV_REF="${FAKE_SHA}" PX4DRV_URL="file://${FX}/px4_drv.git" \
		PLEX_DRIVER="${FX}/plex.zip" FIRMWARE_OVERWRITE=1 \
		MOCK_CHROOT_MARKER="${CASE_DIR}/chroot-called" \
		"$@" bash "${SCRIPT}" > "${CASE_DIR}/log" 2>&1)
	STATUS=$?
}

ok() { PASS=$((PASS + 1)); echo "ok   - $1"; }
ng() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; sed 's/^/       | /' "${CASE_DIR}/log" | tail -n 15; }

no_leftovers() {
	! compgen -G "${OUT}/.stage.*" > /dev/null \
		&& ! compgen -G "${CASE_DIR}/root/toolkit/work.*" > /dev/null \
		&& [ ! -e "${CASE_DIR}/root/usr/local/src/driver" ]
}

stale_untouched() {
	[ "$(cat "${OUT}/px4_drv.ko")" = stale-ko ] \
		&& [ "$(cat "${OUT}/it930x-firmware.bin")" = stale-fw ] \
		&& [ "$(cat "${OUT}/build-info.json")" = '{"stale":true}' ] \
		&& [ "$(cat "${OUT}/firmware-info.json")" = '{"stale":true}' ]
}

# 失敗すべきケース: 非ゼロ終了、完了表示なし、前回の出力は不変、一時物なし
expect_failure() {
	local name="$1"; shift
	STALE=1 run_case "${name}" "$@"
	if [ "${STATUS}" -ne 0 ] && ! grep -q 'completed builds' "${CASE_DIR}/log" \
		&& stale_untouched && no_leftovers; then
		ok "${name}: fails (exit ${STATUS}) and keeps previous output untouched"
	else
		ng "${name}: expected failure with previous output untouched (exit ${STATUS})"
	fi
}

# build-info.json / firmware-info.json の中身を検査する
#   $1: 検査するもの（module, firmware）
check_info() {
	python3 -I - "$1" "${OUT}" "${FAKE_SHA}" "${SUM_A}" "${SUM_B}" <<'PY'
import hashlib, json, os, sys
what, out, sha, sum_a, sum_b = sys.argv[1:6]
def h(name):
    return hashlib.sha256(open(os.path.join(out, name), "rb").read()).hexdigest()
if what == "module":
    info = json.load(open(os.path.join(out, "build-info.json")))
    assert info["dsm_version"] == "7.2"
    assert info["platform"] == "geminilake"
    assert info["toolkit_image"] == "test/toolkit@sha256:abc"
    assert info["base_image"] == "test/base@sha256:def"
    assert info["toolkit_files"] == [
        {"name": "base_env-7.2.txz", "sha256": sum_a, "verified": True},
        {"name": "ds.geminilake-7.2.dev.txz", "sha256": sum_b, "verified": True},
    ]
    assert info["toolkit_verified"] is True
    assert info["kernel_release"] == "4.4.302+"
    assert info["compiler"].startswith("x86_64-pc-linux-gnu-gcc")
    assert info["repository_sha"] == "feedface"
    assert info["px4_drv"]["commit"] == sha
    assert len(info["px4_drv"]["tree"]) == 40
    assert info["px4_drv"]["source"] in ("git", "directory")
    assert info["artifacts"]["px4_drv.ko"]["vermagic"].startswith("4.4.302+ SMP")
    assert info["artifacts"]["px4_drv.ko"]["sha256"] == h("px4_drv.ko")
    assert "it930x-firmware.bin" not in info["artifacts"]
else:
    info = json.load(open(os.path.join(out, "firmware-info.json")))
    assert info["px4_drv"]["commit"] == sha
    assert info["source"]["driver_description"] == "PX-W3U4 BDA Ver.1.4 64bit"
    assert len(info["source"]["sha256"]) == 64
    assert info["artifacts"]["it930x-firmware.bin"]["sha256"] == h("it930x-firmware.bin")
    assert info["artifacts"]["it930x-firmware.bin"]["matches_upstream_etc"] is True
PY
}

# ---------------------------------------------------------------------------
# テストケース
# ---------------------------------------------------------------------------

make_fixtures
make_mocks

# all: 4 つの成果物が揃う
STALE=1 run_case all-success
if [ "${STATUS}" -eq 0 ] && grep -q 'completed builds' "${CASE_DIR}/log" \
	&& [ "$(cat "${OUT}/it930x-firmware.bin")" = dummy-firmware ] \
	&& check_info module && check_info firmware && no_leftovers; then
	ok "all-success: px4_drv.ko, firmware and both info files are produced"
else
	ng "all-success: expected all artifacts (exit ${STATUS})"
fi

# module: PLEX ドライバも fwtool も使わず、ファームウェアには触れない
STALE=1 run_case module-success BUILD_MODE=module PLEX_DRIVER= MOCK_FAIL=make-fwtool
if [ "${STATUS}" -eq 0 ] && check_info module \
	&& [ "$(cat "${OUT}/it930x-firmware.bin")" = stale-fw ] \
	&& [ "$(cat "${OUT}/firmware-info.json")" = '{"stale":true}' ] \
	&& ! grep -q 'fwtool' "${CASE_DIR}/log" && no_leftovers; then
	ok "module-success: builds px4_drv.ko without the PLEX driver or fwtool"
else
	ng "module-success: expected module-only build (exit ${STATUS})"
fi

# firmware: Synology の環境（BUILD_ENV_ROOT・KSRC・DSM_VER・chroot）を使わない
run_case firmware-success BUILD_MODE=firmware DSM_VER= KSRC=/does-not-exist \
	BUILD_ENV_ROOT="${TMP_ROOT}/no-build-env" OUTPUT_DIR="${TMP_ROOT}/case-firmware-success/fw-out"
OUT="${CASE_DIR}/fw-out"
if [ "${STATUS}" -eq 0 ] && check_info firmware && [ ! -e "${OUT}/px4_drv.ko" ] \
	&& [ ! -e "${CASE_DIR}/chroot-called" ] && [ ! -e "${TMP_ROOT}/no-build-env" ]; then
	ok "firmware-success: extracts firmware without the Synology build environment"
else
	ng "firmware-success: expected firmware-only extraction (exit ${STATUS})"
fi

# firmware: .sys を直接指定できる
run_case firmware-sys BUILD_MODE=firmware PLEX_DRIVER="${FX}/PXW3U4.sys"
if [ "${STATUS}" -eq 0 ] && check_info firmware; then
	ok "firmware-sys: accepts a .sys file"
else
	ng "firmware-sys: expected success with a .sys file (exit ${STATUS})"
fi

# firmware: ZIP に .sys が複数ある場合は PLEX_ZIP_MEMBER で選べる
run_case firmware-member BUILD_MODE=firmware PLEX_DRIVER="${FX}/plex-two.zip" PLEX_ZIP_MEMBER=x64/PXW3U4.sys
if [ "${STATUS}" -eq 0 ] && grep -q '"member": "x64/PXW3U4.sys"' "${OUT}/firmware-info.json"; then
	ok "firmware-member: PLEX_ZIP_MEMBER selects the .sys"
else
	ng "firmware-member: expected success with PLEX_ZIP_MEMBER (exit ${STATUS})"
fi

# firmware: PLEX_DRIVER・OUTPUT_DIR・TMPDIR を相対パスで指定しても、別ディレクトリで動く fwtool が成果物を書ける
REL="${TMP_ROOT}/rel-cwd"
mkdir -p "${REL}/tmp"
cp "${FX}/plex.zip" "${REL}/plex.zip"
RUN_CWD="${REL}" run_case firmware-relative BUILD_MODE=firmware PLEX_DRIVER=plex.zip \
	OUTPUT_DIR=out/fw TMPDIR=tmp BUILD_ENV_ROOT="${TMP_ROOT}/no-build-env"
OUT="${REL}/out/fw"
if [ "${STATUS}" -eq 0 ] && check_info firmware && [ -s "${OUT}/it930x-firmware.bin" ] \
	&& ! compgen -G "${OUT}/.stage.*" > /dev/null && ! compgen -G "${REL}/tmp/*" > /dev/null; then
	ok "firmware-relative: relative PLEX_DRIVER, OUTPUT_DIR and TMPDIR work"
else
	ng "firmware-relative: expected success with relative paths (exit ${STATUS})"
fi

# firmware: CDPATH が設定されていても、相対パスは実行時のディレクトリ基準で解決する
CDP="${TMP_ROOT}/cdp"
mkdir -p "${CDP}/out/fw" "${CDP}/tmp" "${TMP_ROOT}/cdp-cwd/tmp"
cp "${FX}/plex.zip" "${TMP_ROOT}/cdp-cwd/plex.zip"
RUN_CWD="${TMP_ROOT}/cdp-cwd" run_case firmware-cdpath BUILD_MODE=firmware PLEX_DRIVER=plex.zip \
	OUTPUT_DIR=out/fw TMPDIR=tmp BUILD_ENV_ROOT="${TMP_ROOT}/no-build-env" CDPATH="${CDP}"
OUT="${TMP_ROOT}/cdp-cwd/out/fw"
if [ "${STATUS}" -eq 0 ] && check_info firmware && [ -s "${OUT}/it930x-firmware.bin" ] \
	&& [ -z "$(find "${CDP}" -type f)" ]; then
	ok "firmware-cdpath: relative paths ignore CDPATH"
else
	ng "firmware-cdpath: expected artifacts under the cwd and nothing under CDPATH (exit ${STATUS})"
fi

# firmware: メンバー名の [ ] * ? をワイルドカードとして扱わない
run_case firmware-bracket BUILD_MODE=firmware PLEX_DRIVER="${FX}/plex-bracket.zip" PLEX_ZIP_MEMBER='x64[1]/PXW3U4.sys'
if [ "${STATUS}" -eq 0 ] && check_info firmware && grep -qF '"member": "x64[1]/PXW3U4.sys"' "${OUT}/firmware-info.json"; then
	ok "firmware-bracket: zip member names are matched literally"
else
	ng "firmware-bracket: expected success with a bracketed member name (exit ${STATUS})"
fi

# コンテナ外（PX4DRV_BUILD_PATH がない）で OUTPUT_DIR 未指定なら、何も作らずに失敗する
run_case no-output-dir BUILD_MODE=firmware PX4DRV_BUILD_PATH="${TMP_ROOT}/no-such-toolkit"
if [ "${STATUS}" -ne 0 ] && grep -q 'OUTPUT_DIR is not set' "${CASE_DIR}/log" \
	&& [ ! -e "${TMP_ROOT}/no-such-toolkit" ]; then
	ok "no-output-dir: refuses to create the default output outside the container"
else
	ng "no-output-dir: expected failure without OUTPUT_DIR outside the container (exit ${STATUS})"
fi

# BUILD_MODE 省略時: PLEX_DRIVER があれば all、なければ module
STALE=1 run_case default-module PLEX_DRIVER= MOCK_FAIL=make-fwtool
if [ "${STATUS}" -eq 0 ] && check_info module && grep -q 'build mode: module' "${CASE_DIR}/log" \
	&& [ "$(cat "${OUT}/it930x-firmware.bin")" = stale-fw ]; then
	ok "default-module: unset BUILD_MODE without PLEX_DRIVER builds only the module"
else
	ng "default-module: expected module-only build (exit ${STATUS})"
fi
run_case default-all
if [ "${STATUS}" -eq 0 ] && grep -q 'build mode: all' "${CASE_DIR}/log" && check_info module && check_info firmware; then
	ok "default-all: unset BUILD_MODE with PLEX_DRIVER builds everything"
else
	ng "default-all: expected all (exit ${STATUS})"
fi

# モジュールだけなら fwtool/ がなくてもよい
run_case module-no-fwtool-dir BUILD_MODE=module PLEX_DRIVER= PX4DRV_REF="${NO_FWTOOL_SHA}"
if [ "${STATUS}" -eq 0 ] && [ -s "${OUT}/px4_drv.ko" ] && grep -q "${NO_FWTOOL_SHA}" "${OUT}/build-info.json"; then
	ok "module-no-fwtool-dir: module mode does not require fwtool/"
else
	ng "module-no-fwtool-dir: expected success without fwtool/ (exit ${STATUS})"
fi

# 既存のファームウェア: 同じ内容なら成功、異なる内容は FIRMWARE_OVERWRITE=1 なしでは上書きしない
mkdir -p "${TMP_ROOT}/case-firmware-same/root/toolkit/results_file/px4_drv"
printf 'dummy-firmware' > "${TMP_ROOT}/case-firmware-same/root/toolkit/results_file/px4_drv/it930x-firmware.bin"
run_case firmware-same BUILD_MODE=firmware FIRMWARE_OVERWRITE=0
if [ "${STATUS}" -eq 0 ] && check_info firmware; then
	ok "firmware-same: an identical existing firmware is accepted"
else
	ng "firmware-same: expected success with an identical existing firmware (exit ${STATUS})"
fi

# 配布したソース一式（UPSTREAM_COMMIT 付きのディレクトリ）から再ビルドできる
srcdir="${TMP_ROOT}/srcdir"
git -C "${FX}/px4_drv.git" archive "${FAKE_SHA}" | (mkdir -p "${srcdir}" && tar -x -C "${srcdir}")
echo "${FAKE_SHA}" > "${srcdir}/UPSTREAM_COMMIT"
run_case module-from-dir BUILD_MODE=module PX4DRV_SRC_DIR="${srcdir}" PX4DRV_URL="file://${FX}/does-not-exist.git"
if [ "${STATUS}" -eq 0 ] && check_info module && grep -q '"source": "directory"' "${OUT}/build-info.json"; then
	ok "module-from-dir: builds from a source directory without fetching"
else
	ng "module-from-dir: expected success from PX4DRV_SRC_DIR (exit ${STATUS})"
fi

# Toolkit の記録: 未検証のファイルがあれば toolkit_verified は false、各ファイルの verified に反映される
printf '%s  %s  verified\n%s  %s  unverified\n' "${SUM_A}" base_env-7.2.txz "${SUM_B}" ds.geminilake-7.2.dev.txz > "${TMP_ROOT}/unverified.sha256"
run_case toolkit-unverified BUILD_MODE=module PLEX_DRIVER= TOOLKIT_FILES="${TMP_ROOT}/unverified.sha256"
if [ "${STATUS}" -eq 0 ] && python3 -I - "${OUT}/build-info.json" <<'PY'
import json, sys
info = json.load(open(sys.argv[1]))
assert info["toolkit_verified"] is False
assert [f["verified"] for f in info["toolkit_files"]] == [True, False], info["toolkit_files"]
PY
then
	ok "toolkit-unverified: an unverified file is recorded and toolkit_verified is false"
else
	ng "toolkit-unverified: expected verified=false in build-info.json (exit ${STATUS})"
fi

# TOOLKIT_FILES なし（従来の Dockerfile）: toolkit_verified は null、toolkit_files は空
run_case toolkit-legacy BUILD_MODE=module PLEX_DRIVER= TOOLKIT_FILES=
if [ "${STATUS}" -eq 0 ] && python3 -I - "${OUT}/build-info.json" <<'PY'
import json, sys
info = json.load(open(sys.argv[1]))
assert info["toolkit_verified"] is None
assert info["toolkit_files"] == []
PY
then
	ok "toolkit-legacy: without TOOLKIT_FILES, toolkit_verified is null and toolkit_files is empty"
else
	ng "toolkit-legacy: expected toolkit_verified null (exit ${STATUS})"
fi

# 記録の形式が不正ならビルドを止める
bad_record() {
	printf '%s\n' "$2" > "${TMP_ROOT}/$1.sha256"
	expect_failure "$1" BUILD_MODE=module PLEX_DRIVER= TOOLKIT_FILES="${TMP_ROOT}/$1.sha256"
	grep -q "$3" "${CASE_DIR}/log" || ng "$1: expected '$3' in the log"
}
bad_record toolkit-bad-sha     "aaaa  base_env-7.2.txz  verified" 'malformed SHA-256'
bad_record toolkit-upper-sha   "${SUM_A^^}  base_env-7.2.txz  verified" 'malformed SHA-256'
bad_record toolkit-no-status   "${SUM_A}  base_env-7.2.txz" 'malformed status'
bad_record toolkit-bad-status  "${SUM_A}  base_env-7.2.txz  ok" 'malformed status'
bad_record toolkit-extra-field "${SUM_A}  base_env-7.2.txz  verified  x" 'extra fields'
bad_record toolkit-bad-name    "${SUM_A}  a\"b.txz  verified" 'malformed file name'
bad_record toolkit-empty-list  "" 'no toolkit files listed'

# 失敗の伝播（共通）
expect_failure bad-mode          BUILD_MODE=everything
expect_failure ref-not-sha       PX4DRV_REF=develop
expect_failure fetch-driver      PX4DRV_URL="file://${FX}/does-not-exist.git"
expect_failure unknown-commit    PX4DRV_REF=0123456789abcdef0123456789abcdef01234567
expect_failure source-incomplete BUILD_MODE=firmware PX4DRV_REF="${NO_FWTOOL_SHA}"
expect_failure srcdir-wrong-ref  PX4DRV_SRC_DIR="${TMP_ROOT}/srcdir" PX4DRV_REF="${NO_FWTOOL_SHA}"
expect_failure srcdir-missing    PX4DRV_SRC_DIR="${TMP_ROOT}/does-not-exist"

# 失敗の伝播（ファームウェア）
expect_failure no-plex-driver    BUILD_MODE=all PLEX_DRIVER=
expect_failure plex-missing      PLEX_DRIVER="${FX}/does-not-exist.zip"
expect_failure plex-not-driver   PLEX_DRIVER="${FX}/driver.exe"
expect_failure plex-sha          PLEX_DRIVER_SHA256=0000000000000000000000000000000000000000000000000000000000000000
expect_failure plex-no-sys       PLEX_DRIVER="${FX}/plex-none.zip"
expect_failure plex-two-sys      PLEX_DRIVER="${FX}/plex-two.zip"
expect_failure plex-member       PLEX_ZIP_MEMBER=other/OTHER.sys
expect_failure build-fwtool      MOCK_FAIL=make-fwtool
expect_failure fwtool-exit       MOCK_FAIL=fwtool-exit
expect_failure fwtool-crc        MOCK_FAIL=fwtool-crc
expect_failure fwtool-desc       MOCK_FAIL=fwtool-desc PLEX_DRIVER_DESCRIPTION=PX-W3U4
expect_failure fw-no-overwrite   FIRMWARE_OVERWRITE=0
expect_failure fw-firmware-mode  BUILD_MODE=firmware FIRMWARE_OVERWRITE=0
expect_failure fw-bad-overwrite  FIRMWARE_OVERWRITE=yes

# 失敗の伝播（モジュール）。all でもモジュールの失敗でファームウェアを置かない
expect_failure make-ko           MOCK_FAIL=make-ko
expect_failure make-ko-missing   MOCK_FAIL=make-ko-silent
expect_failure vermagic-mismatch MOCK_VERMAGIC="4.4.180+ SMP mod_unload "
expect_failure no-ksrc           KSRC=/does-not-exist
expect_failure no-dsm-ver        DSM_VER=
expect_failure no-toolkit-files  TOOLKIT_FILES=/does-not-exist
expect_failure module-make-ko    BUILD_MODE=module MOCK_FAIL=make-ko

echo
echo "${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
