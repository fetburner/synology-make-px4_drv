#!/bin/bash
#
# syno_make_px4_drv.sh の成功判定と失敗の伝播を検査する。
#
# 実際のツールチェインやネットワークは使わず、curl・make・chroot をモックに置き換える。
# PLEX の実データや抽出済みファームウェアは使わない（ダミーのバイト列のみ）。
#
# 使い方: bash tests/test_syno_make_px4_drv.sh

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO_ROOT
readonly SCRIPT="${REPO_ROOT}/syno_make_px4_drv.sh"
readonly FAKE_SHA="0123456789abcdef0123456789abcdef01234567"
readonly KREL="4.4.302+"

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf -- "${TMP_ROOT}"' EXIT

PASS=0
FAIL=0

# ---------------------------------------------------------------------------
# フィクスチャとモック
# ---------------------------------------------------------------------------

make_fixtures() {
	local fx="${TMP_ROOT}/fixtures"
	mkdir -p "${fx}/src/px4_drv-${FAKE_SHA}"/{driver,include,fwtool,etc}
	echo "obj-m := px4_drv.o" > "${fx}/src/px4_drv-${FAKE_SHA}/driver/Kbuild"
	echo "/* dummy */" > "${fx}/src/px4_drv-${FAKE_SHA}/include/dummy.h"
	echo "dummy" > "${fx}/src/px4_drv-${FAKE_SHA}/fwtool/fwinfo.tsv"
	tar -czf "${fx}/px4_drv.tar.gz" -C "${fx}/src" "px4_drv-${FAKE_SHA}"
	printf 'not a tarball' > "${fx}/broken.tar.gz"
	python3 -I - "${fx}/plex.zip" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("pxw3u4_BDA_ver1x64/PXW3U4.sys", b"dummy driver bytes")
PY
	python3 -I - "${fx}/plex-wrong.zip" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("other/OTHER.sys", b"dummy")
PY
}

make_mocks() {
	local bin="${TMP_ROOT}/bin"
	mkdir -p "${bin}"

	cat > "${bin}/curl" <<'SH'
#!/bin/bash
out=""; url=""
while [ $# -gt 0 ]; do
	case "$1" in
		-o) out="$2"; shift 2 ;;
		--retry) shift 2 ;;
		-*) shift ;;
		*) url="$1"; shift ;;
	esac
done
case "${url}" in
	*.tar.gz) src="${MOCK_TARBALL}"; [ "${MOCK_FAIL:-}" = "curl-driver" ] && exit 22 ;;
	*.zip) src="${MOCK_ZIP}"; [ "${MOCK_FAIL:-}" = "curl-plex" ] && exit 22 ;;
	*) exit 22 ;;
esac
cp "${src}" "${out}"
SH

	# ホスト側の make は fwtool のビルドだけ
	cat > "${bin}/make" <<'SH'
#!/bin/bash
[ "$1" = "-C" ] || exit 2
[ "${MOCK_FAIL:-}" = "make-fwtool" ] && exit 2
cat > "$2/fwtool" <<'FW'
#!/bin/bash
echo "fwtool for px4 drivers" >&2
case "${MOCK_FAIL:-}" in
	fwtool-exit) echo "Unknown driver file." >&2; exit 1 ;;
	fwtool-crc) echo "Driver description: PX-W3U4 BDA Ver.1.4 64bit" >&2
	            echo "Incorrect CRC32 checksum!" >&2; exit 0 ;;
	fwtool-desc) echo "Driver description: PX-Q3PE4 BDA Ver.1.4 64bit" >&2
	             printf 'fw' > "$2"; echo "OK." >&2; exit 0 ;;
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
#   $1: ケース名。以降は env に渡す追加の KEY=VALUE
run_case() {
	local name="$1"; shift
	CASE_DIR="${TMP_ROOT}/case-${name}"
	mkdir -p "${CASE_DIR}/root/ksrc/include/config" "${CASE_DIR}/root/usr/local/src"
	echo "${KREL}" > "${CASE_DIR}/root/ksrc/include/config/kernel.release"
	OUT="${CASE_DIR}/root/toolkit/results_file/px4_drv"
	mkdir -p "${OUT}"
	if [ "${WITH_STALE:-0}" = 1 ]; then
		echo stale-ko > "${OUT}/px4_drv.ko"
		echo stale-fw > "${OUT}/it930x-firmware.bin"
		echo '{"stale":true}' > "${OUT}/build-info.json"
	fi
	printf '%s  %s\n' aaaa base_env-7.2.txz bbbb ds.geminilake-7.2.dev.txz > "${CASE_DIR}/toolkit-files.sha256"
	local tar_sha
	tar_sha="$(sha256sum "${TMP_ROOT}/fixtures/px4_drv.tar.gz" | cut -d' ' -f1)"
	env -i HOME="${CASE_DIR}" PATH="${TMP_ROOT}/bin:/usr/local/bin:/usr/bin:/bin" \
		BUILD_ENV_ROOT="${CASE_DIR}/root" KSRC=/ksrc DSM_VER=7.2 DSM_PLATFORM=geminilake \
		TOOLKIT_IMAGE=test/toolkit@sha256:abc TOOLKIT_FILES="${CASE_DIR}/toolkit-files.sha256" BASE_IMAGE=test/base@sha256:def REPO_SHA=feedface \
		PX4DRV_REF="${FAKE_SHA}" PX4DRV_SHA256="${tar_sha}" \
		MOCK_TARBALL="${TMP_ROOT}/fixtures/px4_drv.tar.gz" MOCK_ZIP="${TMP_ROOT}/fixtures/plex.zip" \
		"$@" bash "${SCRIPT}" > "${CASE_DIR}/log" 2>&1
	STATUS=$?
}

ok() { PASS=$((PASS + 1)); echo "ok   - $1"; }
ng() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; sed 's/^/       | /' "${CASE_DIR}/log" | tail -n 15; }

assert_no_leftovers() {
	if compgen -G "${OUT}/.stage.*" > /dev/null || compgen -G "${CASE_DIR}/root/toolkit/work.*" > /dev/null \
		|| [ -e "${CASE_DIR}/root/usr/local/src/driver" ]; then
		return 1
	fi
}

# 失敗すべきケース: 非ゼロ終了、完了表示なし、前回の出力は不変、一時物なし
expect_failure() {
	local name="$1"; shift
	WITH_STALE=1 run_case "${name}" "$@"
	if [ "${STATUS}" -ne 0 ] \
		&& ! grep -q 'completed builds' "${CASE_DIR}/log" \
		&& [ "$(cat "${OUT}/px4_drv.ko")" = stale-ko ] \
		&& [ "$(cat "${OUT}/it930x-firmware.bin")" = stale-fw ] \
		&& [ "$(cat "${OUT}/build-info.json")" = '{"stale":true}' ] \
		&& assert_no_leftovers; then
		ok "${name}: fails (exit ${STATUS}) and keeps previous output untouched"
	else
		ng "${name}: expected failure with previous output untouched (exit ${STATUS})"
	fi
}

# ---------------------------------------------------------------------------
# テストケース
# ---------------------------------------------------------------------------

make_fixtures
make_mocks

# 成功: 3 つの成果物が揃い、build-info.json に必要な項目がある
WITH_STALE=1 run_case success
if [ "${STATUS}" -eq 0 ] && grep -q 'completed builds' "${CASE_DIR}/log" \
	&& [ "$(cat "${OUT}/it930x-firmware.bin")" = dummy-firmware ] \
	&& python3 -I - "${OUT}" "${FAKE_SHA}" <<'PY' && assert_no_leftovers
import hashlib, json, os, sys
out, sha = sys.argv[1], sys.argv[2]
info = json.load(open(os.path.join(out, "build-info.json")))
def h(name):
    return hashlib.sha256(open(os.path.join(out, name), "rb").read()).hexdigest()
assert info["dsm_version"] == "7.2"
assert info["platform"] == "geminilake"
assert info["toolkit_image"] == "test/toolkit@sha256:abc"
assert info["base_image"] == "test/base@sha256:def"
assert info["toolkit_files"] == [{"name": "base_env-7.2.txz", "sha256": "aaaa"}, {"name": "ds.geminilake-7.2.dev.txz", "sha256": "bbbb"}]
assert info["kernel_release"] == "4.4.302+"
assert info["compiler"].startswith("x86_64-pc-linux-gnu-gcc")
assert info["repository_sha"] == "feedface"
assert info["px4_drv"]["commit"] == sha
assert info["px4_drv"]["tarball_sha256_pinned"] is True
assert info["firmware_source"]["archive_sha256_pinned"] is False
assert info["artifacts"]["px4_drv.ko"]["vermagic"].startswith("4.4.302+ SMP")
assert info["artifacts"]["px4_drv.ko"]["sha256"] == h("px4_drv.ko")
assert info["artifacts"]["it930x-firmware.bin"]["sha256"] == h("it930x-firmware.bin")
PY
then
	ok "success: artifacts and build-info.json are produced"
else
	ng "success: expected artifacts and valid build-info.json (exit ${STATUS})"
fi

# 失敗の伝播
expect_failure ref-not-sha       PX4DRV_REF=develop
expect_failure download-driver   MOCK_FAIL=curl-driver
expect_failure tarball-sha       PX4DRV_SHA256=0000000000000000000000000000000000000000000000000000000000000000
expect_failure tarball-broken    MOCK_TARBALL="${TMP_ROOT}/fixtures/broken.tar.gz" \
                                 PX4DRV_SHA256="$(sha256sum "${TMP_ROOT}/fixtures/broken.tar.gz" | cut -d' ' -f1)"
expect_failure build-fwtool      MOCK_FAIL=make-fwtool
expect_failure download-plex     MOCK_FAIL=curl-plex
expect_failure plex-sha          PLEX_ZIP_SHA256=0000000000000000000000000000000000000000000000000000000000000000
expect_failure plex-member       MOCK_ZIP="${TMP_ROOT}/fixtures/plex-wrong.zip"
expect_failure fwtool-exit       MOCK_FAIL=fwtool-exit
expect_failure fwtool-crc        MOCK_FAIL=fwtool-crc
expect_failure fwtool-desc       MOCK_FAIL=fwtool-desc
expect_failure make-ko           MOCK_FAIL=make-ko
expect_failure make-ko-missing   MOCK_FAIL=make-ko-silent
expect_failure vermagic-mismatch MOCK_VERMAGIC="4.4.180+ SMP mod_unload "
expect_failure no-ksrc           KSRC=/does-not-exist
expect_failure no-toolkit-files  TOOLKIT_FILES=/does-not-exist

echo
echo "${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
