#!/bin/bash
#
# NAS 上で実機確認に必要な情報を集め、1 つのテキストファイルに書き出す。読み取りのみで、設定は変更しない。
#
#   sudo bash nas-collect-info.sh [出力ファイル] [px4_drv.ko ...]
#
# 引数で .ko を渡すと、その SHA-256 と vermagic も記録する（読み込みはしない）。

set -uo pipefail

out="${1:-px4_drv-info-$(date +%Y%m%d-%H%M%S).txt}"
shift || true

section() { printf '\n===== %s =====\n' "$1"; }

{
	section "date"
	date -u +%Y-%m-%dT%H:%M:%SZ
	section "DSM version (/etc.defaults/VERSION)"
	cat /etc.defaults/VERSION 2>&1
	section "uname -a"
	uname -a
	section "loaded px4_drv"
	grep -E '^px4_drv ' /proc/modules 2>&1 || echo "px4_drv is not loaded"
	for f in version srcversion; do
		[ -r "/sys/module/px4_drv/${f}" ] && echo "${f}: $(cat "/sys/module/px4_drv/${f}")"
	done
	section "px4_drv.ko files on this NAS"
	find / -xdev -name 'px4_drv.ko' -type f 2>/dev/null | while read -r f; do
		echo "${f}"
		sha256sum "${f}"
		tr '\0' '\n' < "${f}" | grep -E '^(vermagic|version|srcversion)=' || true
	done
	for f in "$@"; do
		section "candidate module: ${f}"
		sha256sum "${f}"
		tr '\0' '\n' < "${f}" | grep -E '^(vermagic|version|srcversion)=' || true
	done
	section "firmware"
	for f in /lib/firmware/it930x-firmware.bin /usr/lib/firmware/it930x-firmware.bin; do
		[ -e "${f}" ] && sha256sum "${f}"
	done
	section "tuner devices"
	ls -l /dev/px4video* /dev/pxmlt*video* /dev/isdb*video* 2>&1
	section "USB devices"
	if command -v lsusb > /dev/null; then lsusb; else cat /sys/bus/usb/devices/*/product 2>/dev/null; fi
	section "kernel log (px4 / usb, last 200 lines)"
	dmesg 2>&1 | grep -i -E 'px4|it930x|usb' | tail -n 200
} > "${out}" 2>&1

echo "wrote ${out}"
