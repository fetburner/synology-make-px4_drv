#!/bin/bash
#
# tools/nas-measure.sh を模擬の dmesg と録画コマンドで検査する。
#
#   bash tests/test_nas_measure.sh

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${ROOT}/tools/nas-measure.sh"
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf -- "${TMP_ROOT}"' EXIT
PASS=0 FAIL=0
ok() { echo "ok   - $1"; PASS=$((PASS + 1)); }
ng() { echo "FAIL - $1"; FAIL=$((FAIL + 1)); }

# 模擬の dmesg: KLOG の中身を出す。DMESG_FAIL があれば権限エラーのように失敗する
mkdir -p "${TMP_ROOT}/bin"
cat > "${TMP_ROOT}/bin/dmesg" <<'SH'
#!/bin/bash
[ -n "${DMESG_FAIL:-}" ] && { echo "dmesg: read kernel buffer failed: Operation not permitted" >&2; exit 1; }
cat "${KLOG}"
SH
# 模擬の録画: BYTES バイトを書き、バッファが満杯のときのように最古の行を消して新しい行を足す
cat > "${TMP_ROOT}/bin/fake-rec" <<'SH'
#!/bin/bash
out="$1"
head -c "${BYTES:-1880}" /dev/zero > "${out}"
if [ -n "${KLOG_ADD:-}" ]; then
	{ tail -n +2 "${KLOG}"; printf '%s\n' "${KLOG_ADD}"; } > "${KLOG}.new" && mv "${KLOG}.new" "${KLOG}"
fi
exit "${REC_EXIT:-0}"
SH
chmod +x "${TMP_ROOT}/bin/dmesg" "${TMP_ROOT}/bin/fake-rec"

# $1: ケース名, 残り: 環境変数。STATUS と CASE_DIR を設定する
run_case() {
	local name="$1"
	shift
	CASE_DIR="${TMP_ROOT}/${name}"
	mkdir -p "${CASE_DIR}"
	export KLOG="${CASE_DIR}/klog"
	seq 1 100 | sed 's/^/[    1.0] boot line /' > "${KLOG}"
	(cd "${CASE_DIR}" && env PATH="${TMP_ROOT}/bin:${PATH}" MEASURE_INTERVAL=0 "$@" \
		bash "${SCRIPT}" "${name}" 2 1 'fake-rec {output}' > out.log 2>&1)
	STATUS=$?
	MEASURE_DIR="$(echo "${CASE_DIR}"/measure-"${name}"-*)"
}

run_case ok
if [ "${STATUS}" -eq 0 ] && [ "$(wc -l < "${MEASURE_DIR}/runs.tsv")" -eq 3 ]; then
	ok "ok: two runs recorded, exit 0"
else
	ng "ok: expected exit 0 and two runs (exit ${STATUS})"
fi

# バッファが満杯で行数が増えなくても、録画中の USB エラーを取りこぼさない
run_case full-buffer KLOG_ADD="usb 1-1: USB disconnect, device number 3"
if [ "${STATUS}" -eq 0 ] && grep -q 'USB disconnect' "${MEASURE_DIR}/run01.ts.dmesg" \
	&& [ "$(wc -l < "${MEASURE_DIR}/run01.ts.dmesg")" -eq 1 ]; then
	ok "full-buffer: new kernel log lines are captured when the buffer is full"
else
	ng "full-buffer: USB disconnect line missing from run01.ts.dmesg (exit ${STATUS})"
fi

# dmesg を読めなければ、録画せずに止める
run_case no-dmesg DMESG_FAIL=1
if [ "${STATUS}" -eq 2 ] && ! compgen -G "${CASE_DIR}/measure-*" > /dev/null && grep -q sudo "${CASE_DIR}/out.log"; then
	ok "no-dmesg: stops before recording and suggests sudo"
else
	ng "no-dmesg: expected exit 2 without recording (exit ${STATUS})"
fi

# 録画の失敗や空のファイルは非ゼロ終了にする
run_case rec-fails REC_EXIT=3
if [ "${STATUS}" -eq 1 ] && grep -q '2 of 2 runs failed' "${CASE_DIR}/out.log"; then
	ok "rec-fails: failed recordings make the script exit 1"
else
	ng "rec-fails: expected exit 1 (exit ${STATUS})"
fi
run_case rec-empty BYTES=0
if [ "${STATUS}" -eq 1 ]; then
	ok "rec-empty: empty recordings make the script exit 1"
else
	ng "rec-empty: expected exit 1 (exit ${STATUS})"
fi

echo
echo "${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
