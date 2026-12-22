#!/bin/bash
#
# 同じチャンネルの選局と録画を繰り返し、録画ファイルと各回のカーネルログを保存する。
# 解析は PC で tools/ts-check.py を使って行う。録画ソフトとチューナーの競合に注意し、
# 録画予約のない時間帯に、録画ソフトを止めて実行すること。カーネルログを読むため sudo で実行する。
#
#   sudo bash nas-measure.sh LABEL COUNT SECONDS 'RECORD_COMMAND'
#
# RECORD_COMMAND の {seconds} と {output} は置き換えられる。例:
#   sudo bash nas-measure.sh new-7.4-T27 10 60 'recpt1 --device /dev/px4video2 27 {seconds} {output}'
#
# 録画コマンドが失敗した回や、録画ファイルが空の回があれば、最後に終了コード 1 で終える。

set -euo pipefail

[ $# -eq 4 ] || { sed -n '3,13p' "$0" >&2; exit 2; }
label="$1" count="$2" seconds="$3" cmd_template="$4"
[[ "${count}" =~ ^[0-9]+$ ]] && [[ "${seconds}" =~ ^[0-9]+$ ]] || { echo "COUNT and SECONDS must be numbers" >&2; exit 2; }
[[ "${label}" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "LABEL may contain only letters, digits, . _ -" >&2; exit 2; }
# 録画の合間に待つ秒数（テスト用に変えられる）
interval="${MEASURE_INTERVAL:-5}"
[[ "${interval}" =~ ^[0-9]+$ ]] || { echo "MEASURE_INTERVAL must be a number" >&2; exit 2; }

# USB エラーを確かめられないまま録画しないよう、最初にカーネルログを読めることを確かめる
if ! dmesg > /dev/null 2>&1; then
	echo "cannot read the kernel log with dmesg; run this script with sudo" >&2
	exit 2
fi

# MARK（直前の最終行）より後の行を出す。カーネルログのバッファが満杯で古い行が消えても、
# 行数の差ではなく目印で区切るので新しい行を取りこぼさない。目印が消えていれば全体を出す。
new_kernel_log() {
	dmesg | MARK="$1" awk '{ l[NR] = $0; if ($0 == ENVIRON["MARK"]) p = NR } END { for (i = p + 1; i <= NR; i++) print l[i] }'
}

dir="measure-${label}-$(date +%Y%m%d-%H%M%S)"
mkdir -p "${dir}"
log="${dir}/runs.tsv"
printf 'run\tstart_utc\tend_utc\texit\tbytes\tkernel_log_lines\n' > "${log}"

failed=0
for i in $(seq 1 "${count}"); do
	ts="${dir}/run$(printf '%02d' "${i}").ts"
	cmd="${cmd_template//\{seconds\}/${seconds}}"
	cmd="${cmd//\{output\}/${ts}}"
	mark="$(dmesg | tail -n 1)"
	start="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	set +e
	bash -c "${cmd}" > "${ts}.log" 2>&1
	status=$?
	set -e
	end="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	new_kernel_log "${mark}" > "${ts}.dmesg"
	size="$(stat -c %s "${ts}" 2>/dev/null || echo 0)"
	printf '%d\t%s\t%s\t%d\t%s\t%s\n' "${i}" "${start}" "${end}" "${status}" "${size}" "$(wc -l < "${ts}.dmesg")" >> "${log}"
	if [ "${status}" -ne 0 ] || [ "${size}" -eq 0 ]; then
		failed=$((failed + 1))
		echo "run ${i}/${count}: FAILED (exit ${status}, ${size} bytes; see ${ts}.log)"
	else
		echo "run ${i}/${count}: exit ${status}, ${size} bytes"
	fi
	if [ "${i}" -lt "${count}" ]; then sleep "${interval}"; fi
done

echo "saved to ${dir}"
if [ "${failed}" -gt 0 ]; then
	echo "${failed} of ${count} runs failed or produced an empty file" >&2
	exit 1
fi
