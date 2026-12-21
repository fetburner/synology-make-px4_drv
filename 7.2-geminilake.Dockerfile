# 親イメージはタグではなく digest で固定する（再現性のため）。
# 比較用に別のイメージを使う場合は --build-arg で上書きする。
ARG TOOLKIT_IMAGE=collelog/dsmpkg-env:7.2-geminilake@sha256:1fe26f53caf8f1f78d3b4fea2c75bd5a474a97f6d7eb80f25f8c8f12be79ad7d
ARG BASE_IMAGE=collelog/dsmpkg-env:base-ubuntu@sha256:39a969d0e2381efe45fe302a024b938acc7fec8d60b3f246b710a2a36883514d

FROM ${TOOLKIT_IMAGE} AS build_env

COPY syno_make_px4_drv.sh /toolkit/script/
RUN chmod 755 /toolkit/script/syno_make_px4_drv.sh

# final image
FROM ${BASE_IMAGE}
LABEL maintainer "collelog <collelog.cavamin@gmail.com>"

ARG TOOLKIT_IMAGE
ARG BASE_IMAGE
# ビルドしたこのリポジトリのコミット（docker build --build-arg REPO_SHA=$(git rev-parse HEAD)）
ARG REPO_SHA=unknown
# 比較用に別の px4_drv コミットを使う場合（空ならスクリプトの既定値）
ARG PX4DRV_REF=

ENV DSM_VER="7.2" \
	DSM_PLATFORM="geminilake" \
	TOOLKIT_IMAGE="${TOOLKIT_IMAGE}" \
	BASE_IMAGE="${BASE_IMAGE}" \
	REPO_SHA="${REPO_SHA}" \
	PX4DRV_REF="${PX4DRV_REF}"

COPY --from=build_env / /build_env
RUN rm -rf /build_env/dev/null

ENTRYPOINT ["/build_env/toolkit/script/syno_make_px4_drv.sh"]
