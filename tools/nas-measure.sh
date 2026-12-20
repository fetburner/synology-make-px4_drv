#!/bin/bash
#
# 同じチャンネルの選局と録画を繰り返し、録画ファイルと各回のカーネルログを保存する。
# 解析は PC で tools/ts-check.py を使って行う。録画ソフトとチューナーの競合に注意し、
# 録画予約のない時間帯に実行すること。
#
#   bash nas-measure.sh LABEL COUNT SECONDS 'RECORD_COMMAND'
#
# RECORD_COMMAND の {seconds} と {output} は置き換えられる。例:
#   bash nas-measure.sh new-7.4-T27 10 60 'recpt1 --device /dev/px4video2 27 {seconds} {output}'

set -euo pipefail

[ $# -eq 4 ] || { sed -n '3,11p' "$0" >&2; exit 2; }
label="$1" count="$2" seconds="$3" cmd_template="$4"
[[ "${count}" =~ ^[0-9]+$ ]] && [[ "${seconds}" =~ ^[0-9]+$ ]] || { echo "COUNT and SECONDS must be numbers" >&2; exit 2; }
[[ "${label}" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "LABEL may contain only letters, digits, . _ -" >&2; exit 2; }

dir="measure-${label}-$(date +%Y%m%d-%H%M%S)"
mkdir -p "${dir}"
log="${dir}/runs.tsv"
printf 'run\tstart_utc\tend_utc\texit\tbytes\tkernel_log_lines\n' > "${log}"

for i in $(seq 1 "${count}"); do
	ts="${dir}/run$(printf '%02d' "${i}").ts"
	cmd="${cmd_template//\{seconds\}/${seconds}}"
	cmd="${cmd//\{output\}/${ts}}"
	before="$(dmesg | wc -l)"
	start="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	set +e
	bash -c "${cmd}" > "${ts}.log" 2>&1
	status=$?
	set -e
	end="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	dmesg | tail -n "+$((before + 1))" > "${ts}.dmesg" || true
	size="$(stat -c %s "${ts}" 2>/dev/null || echo 0)"
	printf '%d\t%s\t%s\t%d\t%s\t%s\n' "${i}" "${start}" "${end}" "${status}" "${size}" "$(wc -l < "${ts}.dmesg")" >> "${log}"
	echo "run ${i}/${count}: exit ${status}, ${size} bytes"
	sleep 5
done

echo "saved to ${dir}"
