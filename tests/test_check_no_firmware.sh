#!/bin/bash
#
# tools/check-no-firmware.sh が禁止対象を検出し、通常の成果物は通すことを検査する。

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO_ROOT
readonly CHECK="${REPO_ROOT}/tools/check-no-firmware.sh"
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf -- "${TMP_ROOT}"' EXIT

PASS=0
FAIL=0

# $1: ケース名, $2: 期待する結果（pass/fail）, $3: ファイル名, $4: 内容
check() {
	local dir="${TMP_ROOT}/$1"
	mkdir -p "${dir}/sub"
	printf '\x7fELF dummy' > "${dir}/px4_drv.ko"
	echo '{}' > "${dir}/build-info.json"
	[ -n "$3" ] && printf '%s' "$4" > "${dir}/sub/$3"
	if bash "${CHECK}" "${dir}" > "${dir}.log" 2>&1; then got=pass; else got=fail; fi
	if [ "${got}" = "$2" ]; then
		PASS=$((PASS + 1)); echo "ok   - $1"
	else
		FAIL=$((FAIL + 1)); echo "FAIL - $1 (expected $2, got ${got})"; cat "${dir}.log"
	fi
}

check clean          pass "" ""
check firmware-name  fail it930x-firmware.bin "x"
check sys            fail PXW3U4.SYS "x"
check zip            fail pxw3u4_BDA_ver1x64.zip "x"
check pe             fail driver.dat "MZ rest"
EXTRA_FORBIDDEN_SHA256="$(printf 'dummy-fw' | sha256sum | cut -d' ' -f1)" \
	check renamed-firmware fail data.dat "dummy-fw"
check other-content  pass data.dat "other"

# シンボリックリンクは内容を検査できないので拒否する
mkdir -p "${TMP_ROOT}/symlink"
echo '{}' > "${TMP_ROOT}/symlink/build-info.json"
ln -s build-info.json "${TMP_ROOT}/symlink/link.json"
if bash "${CHECK}" "${TMP_ROOT}/symlink" > "${TMP_ROOT}/symlink.log" 2>&1; then
	FAIL=$((FAIL + 1)); echo "FAIL - symlink (expected fail, got pass)"
elif grep -q 'symbolic link' "${TMP_ROOT}/symlink.log"; then
	PASS=$((PASS + 1)); echo "ok   - symlink"
else
	FAIL=$((FAIL + 1)); echo "FAIL - symlink (no symbolic link message)"; cat "${TMP_ROOT}/symlink.log"
fi

# 検査できなかった場合（存在しないパス、find の失敗）は OK にしない
# $1: ケース名, 残り: 実行するコマンド
expect_error() {
	local name="$1" status=0
	shift
	"$@" > "${TMP_ROOT}/${name}.log" 2>&1 || status=$?
	if [ "${status}" -ne 0 ] && ! grep -q '^OK:' "${TMP_ROOT}/${name}.log"; then
		PASS=$((PASS + 1)); echo "ok   - ${name}"
	else
		FAIL=$((FAIL + 1)); echo "FAIL - ${name} (expected error, exit ${status})"; cat "${TMP_ROOT}/${name}.log"
	fi
}

expect_error missing-dir bash "${CHECK}" "${TMP_ROOT}/does-not-exist"
expect_error one-missing-dir bash "${CHECK}" "${TMP_ROOT}/clean" "${TMP_ROOT}/does-not-exist"
expect_error not-a-directory bash "${CHECK}" "${TMP_ROOT}/clean/build-info.json"

# root で実行しても再現できるように、失敗する find を PATH の先頭に置く
mkdir -p "${TMP_ROOT}/bin"
printf '#!/bin/sh\nexit 1\n' > "${TMP_ROOT}/bin/find"
chmod +x "${TMP_ROOT}/bin/find"
expect_error find-failure env PATH="${TMP_ROOT}/bin:${PATH}" bash "${CHECK}" "${TMP_ROOT}/clean"

echo
echo "${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
