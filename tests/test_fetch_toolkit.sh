#!/bin/bash
#
# toolkit/fetch-toolkit.sh の照合・展開・キャッシュ・再試行を検査する。
#
# 取得元は file:// の URL（ネットワークは使わない）。再開（Range）の検査にだけ、
# 127.0.0.1 で python3 の小さな HTTP サーバーを立てる。
#
# 使い方: bash tests/test_fetch_toolkit.sh

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO_ROOT
readonly FETCH="${REPO_ROOT}/toolkit/fetch-toolkit.sh"
readonly DSM=7.2 PLAT=testplat

TMP_ROOT="$(mktemp -d)"
SERVER_PID=""
cleanup() {
	[ -z "${SERVER_PID}" ] || kill "${SERVER_PID}" 2> /dev/null
	[ -z "${STALL_PID:-}" ] || kill "${STALL_PID}" 2> /dev/null
	rm -rf -- "${TMP_ROOT}"
}
trap cleanup EXIT
readonly SRV="${TMP_ROOT}/srv"

PASS=0
FAIL=0
NAMES=("base_env-${DSM}.txz" "ds.${PLAT}-${DSM}.env.txz" "ds.${PLAT}-${DSM}.dev.txz")
declare -A SHA

ok() { PASS=$((PASS + 1)); echo "ok   - $1"; }
ng() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; sed 's/^/       | /' "${CASE_DIR}/log" | tail -n 15; }

# 3 つの小さな txz を作る。中身は印になるファイル 1 つ
make_fixtures() {
	local n i=0 dir
	mkdir -p "${SRV}/${DSM}/base" "${SRV}/${DSM}/${PLAT}"
	for n in "${NAMES[@]}"; do
		i=$((i + 1))
		dir="${TMP_ROOT}/content-${i}"
		mkdir -p "${dir}/usr"
		echo "content of ${n}" > "${dir}/usr/marker-${i}"
		# 圧縮しても小さすぎて再開の検査にならないよう、少し大きくしておく
		head -c 200000 /dev/zero | tr '\0' 'x' > "${dir}/usr/pad-${i}"
		case "${n}" in
			base_*) tar -cJf "${SRV}/${DSM}/base/${n}" -C "${dir}" usr ;;
			*) tar -cJf "${SRV}/${DSM}/${PLAT}/${n}" -C "${dir}" usr ;;
		esac
		SHA["${n}"]="$(sha256sum "$(find "${SRV}" -name "${n}")" | cut -d' ' -f1)"
	done
}

# SHA256SUMS を作る。$1: 出力先。以降: 載せるファイル名（既定は全部）
write_sums() {
	local out="$1" n; shift
	: > "${out}"
	for n in "${@:-${NAMES[@]}}"; do
		echo "${SHA[${n}]}  ${n}" >> "${out}"
	done
}

# 1 ケース分のサンドボックスを作り、fetch-toolkit.sh を実行する
#   $1: ケース名。以降は env に渡す追加の KEY=VALUE。$FETCH_ARGS（配列）があれば引数に使う
#   既定の SUMS は全ファイルが載ったもの（$CASE_DIR/sums）
run_case() {
	local name="$1"; shift
	CASE_DIR="${TMP_ROOT}/case-${name}"
	mkdir -p "${CASE_DIR}"
	[ -e "${CASE_DIR}/sums" ] || write_sums "${CASE_DIR}/sums"
	DEST="${CASE_DIR}/dest"
	RECORD="${CASE_DIR}/record"
	local args=("${DSM}" "${PLAT}" "${CASE_DIR}/sums" "${DEST}")
	[ "${#FETCH_ARGS[@]}" -eq 0 ] || args=("${FETCH_ARGS[@]}")
	local start=${SECONDS}
	env -i HOME="${CASE_DIR}" PATH="/usr/local/bin:/usr/bin:/bin" \
		TOOLKIT_BASE_URL="file://${SRV}" TOOLKIT_RECORD="${RECORD}" TOOLKIT_RETRY_DELAY=1 \
		"$@" bash "${FETCH}" "${args[@]}" > "${CASE_DIR}/log" 2>&1
	STATUS=$?
	ELAPSED=$((SECONDS - start))
}
FETCH_ARGS=()

extracted() { [ -e "${DEST}/usr/marker-$1" ]; }

make_fixtures

# すべて載っている: 成功し、3 つとも展開され、verified として記録される
run_case pinned
if [ "${STATUS}" -eq 0 ] && extracted 1 && extracted 2 && extracted 3 \
	&& [ "$(wc -l < "${RECORD}")" -eq 3 ] && ! grep -qv '  verified$' "${RECORD}" \
	&& grep -qx "${SHA[${NAMES[0]}]}  ${NAMES[0]}  verified" "${RECORD}"; then
	ok "pinned: all files are verified, extracted and recorded as verified"
else
	ng "pinned: expected success (exit ${STATUS})"
fi

# SHA-256 の不一致: そのファイルは展開せずに失敗する（1 つ目は展開済み、2 つ目は未展開）
mkdir -p "${TMP_ROOT}/case-mismatch"
{
	echo "${SHA[${NAMES[0]}]}  ${NAMES[0]}"
	echo "0000000000000000000000000000000000000000000000000000000000000000  ${NAMES[1]}"
	echo "${SHA[${NAMES[2]}]}  ${NAMES[2]}"
} > "${TMP_ROOT}/case-mismatch/sums"
run_case mismatch
if [ "${STATUS}" -ne 0 ] && grep -q "SHA-256 mismatch for ${NAMES[1]}" "${CASE_DIR}/log" \
	&& extracted 1 && ! extracted 2 && ! extracted 3; then
	ok "mismatch: fails before extracting the mismatching file"
else
	ng "mismatch: expected failure at the second file (exit ${STATUS})"
fi

# 載っていないファイル: 許可がなければ失敗し、そのファイルは展開しない。ハッシュは表示する
mkdir -p "${TMP_ROOT}/case-unpinned"
write_sums "${TMP_ROOT}/case-unpinned/sums" "${NAMES[0]}" "${NAMES[2]}"
run_case unpinned
if [ "${STATUS}" -ne 0 ] && grep -q "NOT PINNED: ${SHA[${NAMES[1]}]}  ${NAMES[1]}" "${CASE_DIR}/log" \
	&& extracted 1 && ! extracted 2; then
	ok "unpinned: fails without TOOLKIT_ALLOW_UNPINNED and does not extract the file"
else
	ng "unpinned: expected failure (exit ${STATUS})"
fi

# 許可すれば成功し、unverified として記録される
mkdir -p "${TMP_ROOT}/case-unpinned-allowed"
cp "${TMP_ROOT}/case-unpinned/sums" "${TMP_ROOT}/case-unpinned-allowed/sums"
run_case unpinned-allowed TOOLKIT_ALLOW_UNPINNED=1
if [ "${STATUS}" -eq 0 ] && extracted 2 \
	&& grep -qx "${SHA[${NAMES[1]}]}  ${NAMES[1]}  unverified" "${RECORD}" \
	&& grep -qx "${SHA[${NAMES[0]}]}  ${NAMES[0]}  verified" "${RECORD}" \
	&& [ "$(grep -c '  unverified$' "${RECORD}")" -eq 1 ]; then
	ok "unpinned-allowed: succeeds and records the file as unverified"
else
	ng "unpinned-allowed: expected success with an unverified record (exit ${STATUS})"
fi

# "*name"（sha256sum のバイナリモード）の行を受け入れる
mkdir -p "${TMP_ROOT}/case-binary-marker"
for n in "${NAMES[@]}"; do echo "${SHA[${n}]} *${n}"; done > "${TMP_ROOT}/case-binary-marker/sums"
run_case binary-marker
if [ "${STATUS}" -eq 0 ] && extracted 3 && ! grep -qv '  verified$' "${RECORD}"; then
	ok "binary-marker: '*name' entries are accepted as pinned"
else
	ng "binary-marker: expected success (exit ${STATUS})"
fi

# 同じファイルの行が複数ある（ハッシュが同じでも）: 取得の前に失敗する
mkdir -p "${TMP_ROOT}/case-duplicate"
write_sums "${TMP_ROOT}/case-duplicate/sums"
echo "${SHA[${NAMES[0]}]}  ${NAMES[0]}" >> "${TMP_ROOT}/case-duplicate/sums"
run_case duplicate
if [ "${STATUS}" -ne 0 ] && grep -q "duplicate entry for ${NAMES[0]}" "${CASE_DIR}/log" \
	&& ! grep -q downloading "${CASE_DIR}/log" && ! extracted 1; then
	ok "duplicate: fails with a clear message before downloading"
else
	ng "duplicate: expected a duplicate entry failure (exit ${STATUS})"
fi

# 存在しないファイル（404 相当）: 再試行せずにすぐ失敗する
run_case notfound TOOLKIT_RETRY_DELAY=30 TOOLKIT_BASE_URL="file://${TMP_ROOT}/no-such-server"
if [ "${STATUS}" -ne 0 ] && grep -q 'toolkit file not found: .*check DSM_VER/PLATFORM' "${CASE_DIR}/log" \
	&& ! grep -q 'retry' "${CASE_DIR}/log" && [ "${ELAPSED}" -lt 10 ]; then
	ok "notfound: a missing file fails fast without retrying (${ELAPSED}s with a 30s retry delay)"
else
	ng "notfound: expected a fast failure (exit ${STATUS}, ${ELAPSED}s)"
fi

# キャッシュにあるファイルはダウンロードせずに使う（取得元は存在しない場所にする）
mkdir -p "${TMP_ROOT}/case-cache-hit/cache"
cp "${SRV}/${DSM}/base/${NAMES[0]}" "${SRV}/${DSM}/${PLAT}/${NAMES[1]}" "${SRV}/${DSM}/${PLAT}/${NAMES[2]}" "${TMP_ROOT}/case-cache-hit/cache/"
run_case cache-hit TOOLKIT_CACHE_DIR="${TMP_ROOT}/case-cache-hit/cache" TOOLKIT_BASE_URL="file://${TMP_ROOT}/no-such-server"
if [ "${STATUS}" -eq 0 ] && extracted 1 && extracted 2 && extracted 3 \
	&& ! grep -q downloading "${CASE_DIR}/log" && grep -q 'using cached' "${CASE_DIR}/log" \
	&& ! grep -qv '  verified$' "${RECORD}"; then
	ok "cache-hit: cached files are used without downloading and still verified"
else
	ng "cache-hit: expected success from the cache (exit ${STATUS})"
fi

# キャッシュに一部だけあれば、残りはダウンロードする
mkdir -p "${TMP_ROOT}/case-cache-partial/cache"
cp "${SRV}/${DSM}/base/${NAMES[0]}" "${TMP_ROOT}/case-cache-partial/cache/"
run_case cache-partial TOOLKIT_CACHE_DIR="${TMP_ROOT}/case-cache-partial/cache"
if [ "${STATUS}" -eq 0 ] && extracted 1 && extracted 3 && [ "$(grep -c '^downloading' "${CASE_DIR}/log")" -eq 2 ]; then
	ok "cache-partial: only the missing files are downloaded"
else
	ng "cache-partial: expected 2 downloads (exit ${STATUS})"
fi

# キャッシュのファイルのハッシュが違う: 再ダウンロードせずに失敗し、展開もしない
mkdir -p "${TMP_ROOT}/case-cache-bad/cache"
cp "${SRV}/${DSM}/base/${NAMES[0]}" "${TMP_ROOT}/case-cache-bad/cache/"
echo corrupted > "${TMP_ROOT}/case-cache-bad/cache/${NAMES[0]}"
run_case cache-bad TOOLKIT_CACHE_DIR="${TMP_ROOT}/case-cache-bad/cache"
if [ "${STATUS}" -ne 0 ] && grep -q "SHA-256 mismatch for ${NAMES[0]}" "${CASE_DIR}/log" \
	&& ! grep -q downloading "${CASE_DIR}/log" && ! extracted 1 \
	&& [ "$(cat "${CASE_DIR}/cache/${NAMES[0]}")" = corrupted ]; then
	ok "cache-bad: a cached file with a wrong hash fails the build without re-downloading"
else
	ng "cache-bad: expected a mismatch failure (exit ${STATUS})"
fi

# --download-only: 取得と照合だけを行い、キャッシュに置く。展開も記録もしない
FETCH_ARGS=(--download-only "${DSM}" "${PLAT}" "${TMP_ROOT}/case-download-only/sums" "${TMP_ROOT}/case-download-only/cache")
mkdir -p "${TMP_ROOT}/case-download-only"
write_sums "${TMP_ROOT}/case-download-only/sums"
run_case download-only
if [ "${STATUS}" -eq 0 ] && [ ! -e "${DEST}" ] && [ ! -s "${RECORD}" ] \
	&& [ "$(find "${CASE_DIR}/cache" -type f | wc -l)" -eq 3 ] \
	&& [ "$(sha256sum "${CASE_DIR}/cache/${NAMES[1]}" | cut -d' ' -f1)" = "${SHA[${NAMES[1]}]}" ] \
	&& ! compgen -G "${CASE_DIR}/cache/*.part" > /dev/null; then
	ok "download-only: verified files are placed in the cache and nothing is extracted"
else
	ng "download-only: expected 3 cached files and no extraction (exit ${STATUS})"
fi

# --download-only で作ったキャッシュは通常モードでそのまま使える
CACHE_FROM_DL="${CASE_DIR}/cache"
FETCH_ARGS=()
mkdir -p "${TMP_ROOT}/case-use-downloaded"
run_case use-downloaded TOOLKIT_CACHE_DIR="${CACHE_FROM_DL}" TOOLKIT_BASE_URL="file://${TMP_ROOT}/no-such-server"
if [ "${STATUS}" -eq 0 ] && extracted 1 && extracted 3; then
	ok "use-downloaded: the cache made by --download-only feeds the normal mode"
else
	ng "use-downloaded: expected success (exit ${STATUS})"
fi

# --download-only で照合に失敗したファイルはキャッシュに残さない
FETCH_ARGS=(--download-only "${DSM}" "${PLAT}" "${TMP_ROOT}/case-download-bad/sums" "${TMP_ROOT}/case-download-bad/cache")
mkdir -p "${TMP_ROOT}/case-download-bad"
{
	echo "${SHA[${NAMES[0]}]}  ${NAMES[0]}"
	echo "0000000000000000000000000000000000000000000000000000000000000000  ${NAMES[1]}"
} > "${TMP_ROOT}/case-download-bad/sums"
run_case download-bad
if [ "${STATUS}" -ne 0 ] && [ -e "${CASE_DIR}/cache/${NAMES[0]}" ] && [ ! -e "${CASE_DIR}/cache/${NAMES[1]}" ] \
	&& ! compgen -G "${CASE_DIR}/cache/*.part" > /dev/null; then
	ok "download-bad: a file failing verification is not left in the cache"
else
	ng "download-bad: expected the bad file to be discarded (exit ${STATUS})"
fi
FETCH_ARGS=()

# 引数の不備
FETCH_ARGS=(7.2 "bad/plat" "${TMP_ROOT}/case-bad-plat/sums" "${TMP_ROOT}/case-bad-plat/dest")
mkdir -p "${TMP_ROOT}/case-bad-plat"
write_sums "${TMP_ROOT}/case-bad-plat/sums"
run_case bad-plat
if [ "${STATUS}" -ne 0 ] && grep -q 'invalid PLATFORM' "${CASE_DIR}/log"; then
	ok "bad-plat: an invalid PLATFORM is rejected"
else
	ng "bad-plat: expected rejection (exit ${STATUS})"
fi
FETCH_ARGS=()

# 接続が途中で切れたら、取得済みの部分から再開（Range）して成功する
# 1 回目の要求は半分まで送って切断し、2 回目以降は Range に応える
cat > "${TMP_ROOT}/server.py" <<'PY'
import http.server, os, re, sys, time

root, logfile = sys.argv[1], sys.argv[2]
dropped = set()
stalled = set()
stall_mode = os.environ.get("STALL") == "1"

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        path = os.path.join(root, self.path.lstrip("/"))
        with open(logfile, "a") as f:
            f.write("%s range=%s\n" % (self.path, self.headers.get("Range")))
        if not os.path.isfile(path):
            self.send_error(404)
            return
        data = open(path, "rb").read()
        m = re.match(r"bytes=(\d+)-", self.headers.get("Range") or "")
        start = int(m.group(1)) if m else 0
        body = data[start:]
        if m:
            self.send_response(206)
            self.send_header("Content-Range", "bytes %d-%d/%d" % (start, len(data) - 1, len(data)))
        else:
            self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if stall_mode and self.path not in stalled:
            # 一部を送ったあと、接続を閉じずに送るのをやめる
            stalled.add(self.path)
            self.wfile.write(body[: len(body) // 2])
            self.wfile.flush()
            time.sleep(30)
            return
        if not stall_mode and self.path not in dropped:
            dropped.add(self.path)
            self.wfile.write(body[: len(body) // 2])
            self.wfile.flush()
            self.connection.close()
            return
        self.wfile.write(body)

http.server.ThreadingHTTPServer.daemon_threads = True
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
print(s.server_address[1], flush=True)
s.serve_forever()
PY
python3 -I "${TMP_ROOT}/server.py" "${SRV}" "${TMP_ROOT}/server.log" > "${TMP_ROOT}/server.port" 2> /dev/null &
SERVER_PID=$!
# 転送が止まるサーバー（接続は開いたまま）
STALL=1 python3 -I "${TMP_ROOT}/server.py" "${SRV}" "${TMP_ROOT}/stall.log" > "${TMP_ROOT}/stall.port" 2> /dev/null &
STALL_PID=$!
for _ in $(seq 50); do [ -s "${TMP_ROOT}/server.port" ] && [ -s "${TMP_ROOT}/stall.port" ] && break; sleep 0.1; done
PORT="$(cat "${TMP_ROOT}/server.port")"
if [[ "${PORT}" =~ ^[0-9]+$ ]]; then
	run_case resume TOOLKIT_BASE_URL="http://127.0.0.1:${PORT}"
	if [ "${STATUS}" -eq 0 ] && extracted 1 && extracted 2 && extracted 3 && ! grep -qv '  verified$' "${RECORD}" \
		&& grep -q 'retry 1/' "${CASE_DIR}/log" && grep -q 'range=bytes=[1-9]' "${TMP_ROOT}/server.log"; then
		ok "resume: a dropped connection is retried with a Range request and verified"
	else
		ng "resume: expected a resumed download (exit ${STATUS})"
		cat "${TMP_ROOT}/server.log" 2> /dev/null
	fi

	# 転送が止まった（接続は開いたまま）: 打ち切って Range で再開し、数秒で成功する
	run_case stall TOOLKIT_STALL_TIMEOUT=2 TOOLKIT_RETRY_DELAY=1 TOOLKIT_BASE_URL="http://127.0.0.1:$(cat "${TMP_ROOT}/stall.port")"
	if [ "${STATUS}" -eq 0 ] && extracted 1 && extracted 2 && extracted 3 && ! grep -qv '  verified$' "${RECORD}" \
		&& grep -q 'curl exit 28' "${CASE_DIR}/log" && grep -q 'range=bytes=[1-9]' "${TMP_ROOT}/stall.log" \
		&& [ "${ELAPSED}" -lt 25 ]; then
		ok "stall: a stalled transfer is aborted, retried with a Range request and verified (${ELAPSED}s)"
	else
		ng "stall: expected a retried, resumed download (exit ${STATUS}, ${ELAPSED}s)"
	fi

	# HTTP の 404 もすぐに失敗する
	run_case http-404 TOOLKIT_RETRY_DELAY=30 TOOLKIT_BASE_URL="http://127.0.0.1:${PORT}/no-such-dir"
	if [ "${STATUS}" -ne 0 ] && grep -q 'toolkit file not found' "${CASE_DIR}/log" \
		&& ! grep -q 'retry' "${CASE_DIR}/log" && [ "${ELAPSED}" -lt 10 ]; then
		ok "http-404: an HTTP 404 fails fast without retrying"
	else
		ng "http-404: expected a fast failure (exit ${STATUS}, ${ELAPSED}s)"
	fi

	# 再試行の上限: 接続できないなら、回数を使い切って失敗する
	run_case retry-limit TOOLKIT_RETRIES=2 TOOLKIT_RETRY_DELAY=0 TOOLKIT_BASE_URL="http://127.0.0.1:1"
	if [ "${STATUS}" -ne 0 ] && grep -q 'download failed after 2 retries' "${CASE_DIR}/log" \
		&& [ "$(grep -c 'retry [0-9]/2' "${CASE_DIR}/log")" -eq 2 ]; then
		ok "retry-limit: gives up after TOOLKIT_RETRIES retries"
	else
		ng "retry-limit: expected failure after 2 retries (exit ${STATUS})"
	fi
else
	CASE_DIR="${TMP_ROOT}/case-resume"
	mkdir -p "${CASE_DIR}"
	echo "could not start the test HTTP server" > "${CASE_DIR}/log"
	ng "resume: test HTTP server did not start"
fi

echo
echo "${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
