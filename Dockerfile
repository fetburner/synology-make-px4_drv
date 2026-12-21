# DSM のバージョンとプラットフォームを引数にした共通の Dockerfile。
#
#   docker build -f Dockerfile --build-arg DSM_VER=7.4 --build-arg PLATFORM=geminilake \
#     --build-arg REPO_SHA=$(git rev-parse HEAD) -t syno-make-px4_drv:7.4-geminilake .
#
# ビルド環境は Synology 公式 Toolkit（base_env と ds.<PLATFORM> の env・dev）から作るため、
# 親イメージとカーネルビルドツリーの DSM バージョンは必ず一致する。
# 取得したファイルは toolkit/SHA256SUMS と照合し、載っていないファイルではビルドを止める。
# toolkit/cache/ に照合済みのファイルがあれば、ダウンロードせずに使う（CI のキャッシュ用）。
# COPY --chmod を使うため BuildKit（Docker 23 以降の既定）が必要。

ARG DSM_VER=7.2
ARG PLATFORM=geminilake
ARG BASE_IMAGE=collelog/dsmpkg-env:base-ubuntu@sha256:39a969d0e2381efe45fe302a024b938acc7fec8d60b3f246b710a2a36883514d
ARG DOWNLOAD_IMAGE=alpine:3.21@sha256:bc21487101ae47172509130ee1092cc273a831968d64b617776d1f69c81e42ab

FROM ${DOWNLOAD_IMAGE} AS toolkit_download
ARG DSM_VER
ARG PLATFORM
# 1 にすると SHA256SUMS に無いファイルも受け入れ、ハッシュを表示するだけにする（ハッシュの採取用）
ARG TOOLKIT_ALLOW_UNPINNED=0
RUN apk add --no-cache bash curl tar xz
# toolkit/cache/ は空でもよい（.gitkeep）。キャッシュのファイルも SHA256SUMS で照合する
COPY toolkit/ /tmp/toolkit/
RUN TOOLKIT_CACHE_DIR=/tmp/toolkit/cache bash /tmp/toolkit/fetch-toolkit.sh "${DSM_VER}" "${PLATFORM}" /tmp/toolkit/SHA256SUMS /tmp/build_env

# CI の検査用に、カーネルビルドツリーの kernel.release・.config・Module.symvers だけを取り出すステージ
#   docker buildx build --target kernel-info --output type=local,dest=target ...
# Module.symvers は無い場合もあるため、ワイルドカードで任意にしている
FROM scratch AS kernel-info
ARG DSM_VER
ARG KSRC_IN_TOOLKIT=/usr/local/x86_64-pc-linux-gnu/x86_64-pc-linux-gnu/sys-root/usr/lib/modules/DSM-${DSM_VER}/build
COPY --from=toolkit_download /tmp/build_env${KSRC_IN_TOOLKIT}/include/config/kernel.release /kernel.release
COPY --from=toolkit_download /tmp/build_env${KSRC_IN_TOOLKIT}/.config /tmp/build_env${KSRC_IN_TOOLKIT}/Module.symver[s] /

# final image
FROM ${BASE_IMAGE}
ARG DSM_VER
ARG PLATFORM
ARG BASE_IMAGE
# ビルドしたこのリポジトリのコミット
ARG REPO_SHA=unknown
# 比較用に別の px4_drv コミットを使う場合（空ならスクリプトの既定値）
ARG PX4DRV_REF=

ENV DSM_VER="${DSM_VER}" \
	DSM_PLATFORM="${PLATFORM}" \
	TOOLKIT_IMAGE="synology-toolkit-txz ${DSM_VER} ${PLATFORM}" \
	TOOLKIT_FILES="/build_env/toolkit/toolkit-files.sha256" \
	BASE_IMAGE="${BASE_IMAGE}" \
	REPO_SHA="${REPO_SHA}" \
	PX4DRV_REF="${PX4DRV_REF}"

COPY --from=toolkit_download /tmp/build_env /build_env
COPY --from=toolkit_download /tmp/toolkit-files.sha256 /build_env/toolkit/toolkit-files.sha256
COPY --chmod=755 syno_make_px4_drv.sh /build_env/toolkit/script/syno_make_px4_drv.sh
RUN rm -rf /build_env/dev/null

ENTRYPOINT ["/build_env/toolkit/script/syno_make_px4_drv.sh"]
