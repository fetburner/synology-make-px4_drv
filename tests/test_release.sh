#!/bin/bash
#
# tools/make-source-bundle.sh と tools/check-release.sh を検査する。
# ソース一式に必要なものが入り、禁止対象が入らないこと、欠落や混入があれば
# check-release.sh が失敗する（公開されない）ことを確かめる。ネットワークは使わない。
#
#   bash tests/test_release.sh

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO_ROOT
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf -- "${TMP_ROOT}"' EXIT
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   - $1"; }
ng() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; [ -f "${TMP_ROOT}/log" ] && sed 's/^/       | /' "${TMP_ROOT}/log" | tail -n 20; }
gitc() { git -c user.name=test -c user.email=test@example.com "$@"; }

# 上流 px4_drv の代わり（Windows 用ファイルとファームウェアも置き、取り出されないことを確かめる）
up="${TMP_ROOT}/upstream"
mkdir -p "${up}"/{driver,include,fwtool,etc,winusb}
printf '                    GNU GENERAL PUBLIC LICENSE\n                       Version 2, June 1991\n' > "${up}/LICENSE"
echo "# px4_drv" > "${up}/README.md"
echo "all:" > "${up}/driver/Makefile"
echo "obj-m := px4_drv.o" > "${up}/driver/Kbuild"
echo "// SPDX-License-Identifier: GPL-2.0-only" > "${up}/driver/px4_usb.c"
echo "// header" > "${up}/include/ptx_ioctl.h"
echo "int main(void){return 0;}" > "${up}/fwtool/fwtool.c"
echo "description" > "${up}/fwtool/fwinfo.tsv"
echo 'SUBSYSTEM=="usb"' > "${up}/etc/99-px4video.rules"
printf 'firmware' > "${up}/etc/it930x-firmware.bin"
printf 'MZ windows' > "${up}/winusb/signtool.exe"
git -C "${up}" init -q && git -C "${up}" add -A && gitc -C "${up}" commit -qm upstream
up_sha="$(git -C "${up}" rev-parse HEAD)"

# このリポジトリの作業ツリーをコミットした複製（未コミットの変更があっても検査できるように）
repo="${TMP_ROOT}/repo"
mkdir -p "${repo}"
(cd "${REPO_ROOT}" && git ls-files -z --cached --others --exclude-standard | xargs -0 -I{} cp --parents -- {} "${repo}/")
git -C "${repo}" init -q && git -C "${repo}" add -A && gitc -C "${repo}" commit -qm repo
repo_sha="$(git -C "${repo}" rev-parse HEAD)"

make_dist() {
	local dist="$1"
	rm -rf "${dist}" && mkdir -p "${dist}"
	printf '\x7fELF\0\0vermagic=4.4.302+ SMP mod_unload \0name=px4_drv\0' > "${dist}/px4_drv-dsm7.4-geminilake.ko"
	local sha
	sha="$(sha256sum "${dist}/px4_drv-dsm7.4-geminilake.ko" | cut -d' ' -f1)"
	cat > "${TMP_ROOT}/build-info-dsm7.4-geminilake.json" <<JSON
{"dsm_version": "7.4", "platform": "geminilake", "repository_sha": "${repo_sha}",
 "px4_drv": {"commit": "${up_sha}"},
 "artifacts": {"px4_drv.ko": {"sha256": "${sha}", "vermagic": "4.4.302+ SMP mod_unload "}}}
JSON
	cp "${TMP_ROOT}/build-info-dsm7.4-geminilake.json" "${dist}/"
	echo '{"ok": true}' > "${dist}/module-check-dsm7.4-geminilake.json"
	PX4DRV_URL="file://${up}" RELEASE_NAME=v0.0.0-test \
		bash "${repo}/tools/make-source-bundle.sh" "${dist}/px4_drv-synology-v0.0.0-test-source.tar.gz" "${up_sha}" \
		"${TMP_ROOT}/build-info-dsm7.4-geminilake.json" > "${TMP_ROOT}/log" 2>&1 || return 1
	(cd "${dist}" && sha256sum -- * > SHA256SUMS)
}

resum() { (cd "$1" && rm -f SHA256SUMS && sha256sum -- * > SHA256SUMS); }

# 再パックしたソース一式で置き換える: $1 dist, $2 ソース一式の中で実行するコマンド
repack() {
	local dist="$1" cmd="$2" t="${TMP_ROOT}/repack"
	rm -rf "${t}" && mkdir -p "${t}"
	tar -xzf "${dist}"/px4_drv-synology-*-source.tar.gz -C "${t}"
	(cd "${t}"/px4_drv-synology-*-source && bash -c "${cmd}")
	tar -czf "${dist}/px4_drv-synology-v0.0.0-test-source.tar.gz" -C "${t}" .
	tar -tzf "${dist}/px4_drv-synology-v0.0.0-test-source.tar.gz" > /dev/null
	resum "${dist}"
}

expect() {
	local name="$1" want="$2" dist="$3"
	shift 3
	if bash "${REPO_ROOT}/tools/check-release.sh" "$@" "${dist}" > "${TMP_ROOT}/log" 2>&1; then got=pass; else got=fail; fi
	if [ "${got}" = "${want}" ]; then ok "${name}"; else ng "${name} (expected ${want}, got ${got})"; fi
}

D="${TMP_ROOT}/dist"

# ソース一式の中身
if make_dist "${D}"; then
	list="$(tar -tzf "${D}"/px4_drv-synology-*-source.tar.gz)"
	if grep -q 'px4_drv/driver/px4_usb.c$' <<< "${list}" && grep -q '/COPYING$' <<< "${list}" \
		&& grep -q 'synology-make-px4_drv/syno_make_px4_drv.sh$' <<< "${list}" \
		&& grep -q 'build-info/build-info-dsm7.4-geminilake.json$' <<< "${list}" \
		&& ! grep -q 'it930x-firmware.bin' <<< "${list}" && ! grep -q 'winusb' <<< "${list}"; then
		ok "bundle contents: sources, licenses and build info; no firmware or Windows files"
	else
		ng "bundle contents"
	fi
	recorded="$(tar -xzOf "${D}"/px4_drv-synology-*-source.tar.gz --wildcards '*/px4_drv/UPSTREAM_COMMIT')"
	if [ "${recorded}" = "${up_sha}" ]; then ok "bundle records the upstream commit"; else ng "bundle records the upstream commit"; fi
	cp "${D}"/px4_drv-synology-*-source.tar.gz "${TMP_ROOT}/first.tar.gz"
	make_dist "${D}"
	if cmp -s "${TMP_ROOT}/first.tar.gz" "${D}"/px4_drv-synology-*-source.tar.gz; then
		ok "bundle is reproducible"
	else
		ng "bundle is reproducible"
	fi
else
	ng "make-source-bundle.sh"
fi

expect valid-release pass "${D}"

make_dist "${D}"; rm -f "${D}"/px4_drv-synology-*-source.tar.gz; resum "${D}"
expect missing-source fail "${D}"

make_dist "${D}"; repack "${D}" 'rm COPYING'
expect missing-copying fail "${D}"

make_dist "${D}"; repack "${D}" 'rm px4_drv/driver/px4_usb.c'
expect missing-driver-source fail "${D}"

make_dist "${D}"; repack "${D}" 'printf fw > px4_drv/etc/it930x-firmware.bin'
expect firmware-in-bundle fail "${D}"

make_dist "${D}"; repack "${D}" 'mkdir -p toolkit && echo x > toolkit/ds.geminilake-7.4.dev.txz'
expect toolkit-in-bundle fail "${D}"

make_dist "${D}"; printf 'fw' > "${D}/it930x-firmware.bin"; resum "${D}"
expect firmware-in-release fail "${D}"

make_dist "${D}"; rm -f "${D}/build-info-dsm7.4-geminilake.json"; resum "${D}"
expect ko-without-build-info fail "${D}"

make_dist "${D}"; printf 'x' >> "${D}/px4_drv-dsm7.4-geminilake.ko"
expect checksum-mismatch fail "${D}"

make_dist "${D}"; printf 'x' >> "${D}/px4_drv-dsm7.4-geminilake.ko"; resum "${D}"
expect ko-differs-from-build-info fail "${D}"

make_dist "${D}"; repack "${D}" "echo 0000000000000000000000000000000000000000 > px4_drv/UPSTREAM_COMMIT"
expect commit-mismatch fail "${D}"

# PR 用（.ko を公開しない）
make_dist "${D}"; rm -f "${D}"/px4_drv-dsm*.ko; resum "${D}"
expect without-modules pass "${D}" --without-modules
expect build-info-without-ko fail "${D}"
make_dist "${D}"
expect without-modules-rejects-ko fail "${D}" --without-modules
make_dist "${D}"; rm -f "${D}"/px4_drv-dsm*.ko; repack "${D}" "echo 0000000000000000000000000000000000000000 > px4_drv/UPSTREAM_COMMIT"
expect without-modules-commit-mismatch fail "${D}" --without-modules
make_dist "${D}"; rm -f "${D}"/px4_drv-dsm*.ko "${D}"/build-info-*.json; resum "${D}"
expect without-modules-no-build-info fail "${D}" --without-modules

make_dist "${D}"; rm -f "${D}"/*.ko; resum "${D}"
expect no-module fail "${D}"

echo
echo "${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
