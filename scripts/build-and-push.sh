#!/usr/bin/env bash
# build-and-push.sh — 构建 TEI+Qwen3 镜像、推送到 Artifact Registry，并把部署钉到不可变 digest。
#
# 步骤（全部带门控/参数化，无项目特定硬编码）：
#   1. 由配置变量算出 IMAGE_URI。
#   2. 强制 WEIGHT_REVISION（可复现构建必填）。
#   3. 确认 AR 仓库存在（仅 CONFIRM_CREATE_AR=yes 时创建）。
#   4. configure-docker。
#   5. docker build（转发 WEIGHT_REVISION）。
#   6. 可选本地 warmup 冒烟（RUN_SMOKE=yes）。
#   7. docker push。
#   8. 取 digest 并 kustomize edit set image 钉死。
#
# 幂等可重跑：重跑会重建/重推/重新钉新 digest；仓库已存在时创建是 no-op。
set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_common.sh"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

require_var AR_LOCATION
require_var AR_PROJECT
require_var AR_REPO
require_var IMAGE_NAME
require_var IMAGE_TAG

# 1. 算出滚动 tag 的镜像 URI。
IMAGE_URI="${AR_LOCATION}-docker.pkg.dev/${AR_PROJECT}/${AR_REPO}/${IMAGE_NAME}:${IMAGE_TAG}"
AR_HOST="${AR_LOCATION}-docker.pkg.dev"
echo "==> IMAGE_URI = ${IMAGE_URI}"

# 2. 强制 WEIGHT_REVISION（必填）。可复现/生产构建必须钉权重 commit SHA。
if [[ -z "${WEIGHT_REVISION:-}" ]]; then
  echo "ERROR: WEIGHT_REVISION is empty in ${CONFIG_FILE}." >&2
  echo "       A reproducible build MUST pin the weight commit SHA. Suggested:" >&2
  echo "         97b0c614be4d77ee51c0cef4e5f07c00f9eb65b3" >&2
  echo "       Set WEIGHT_REVISION to that (or a deliberately chosen SHA) and re-run." >&2
  exit 1
fi
echo "==> WEIGHT_REVISION = ${WEIGHT_REVISION}"

# 3. 确认 AR 仓库存在（仅确认后创建）。
echo "==> Checking Artifact Registry repo '${AR_REPO}' in ${AR_PROJECT} (${AR_LOCATION})"
if gcloud artifacts repositories describe "${AR_REPO}" \
      --location "${AR_LOCATION}" \
      --project "${AR_PROJECT}" >/dev/null 2>&1; then
  echo "    Repo already exists — nothing to create."
else
  echo "    Repo '${AR_REPO}' not found."
  if [[ "${CONFIRM_CREATE_AR:-no}" == "yes" ]]; then
    echo "    CONFIRM_CREATE_AR=yes — creating it now."
    gcloud artifacts repositories create "${AR_REPO}" \
      --repository-format=docker \
      --location "${AR_LOCATION}" \
      --project "${AR_PROJECT}"
  else
    echo "ERROR: AR repo '${AR_REPO}' does not exist and CONFIRM_CREATE_AR is not 'yes'." >&2
    echo "       To create it, either set CONFIRM_CREATE_AR=yes in config.env, or run:" >&2
    echo "         gcloud artifacts repositories create \"${AR_REPO}\" \\" >&2
    echo "           --repository-format=docker --location \"${AR_LOCATION}\" --project \"${AR_PROJECT}\"" >&2
    exit 1
  fi
fi

# 4. 为 AR host 配置 docker 认证。
echo "==> gcloud auth configure-docker ${AR_HOST}"
gcloud auth configure-docker "${AR_HOST}" --quiet

# 5. 构建镜像（权重烤入；转发 WEIGHT_REVISION）。
echo "==> docker build (build-arg WEIGHT_REVISION=${WEIGHT_REVISION})"
docker build \
  --build-arg WEIGHT_REVISION="${WEIGHT_REVISION}" \
  -t "${IMAGE_URI}" \
  "${DEMO_ROOT}/docker"

# 6. 可选本地 warmup 冒烟（默认关）。RUN_SMOKE=yes 时在构建主机 CPU 上拉起镜像、等 /health、发一条中文、断言 1024 维非全零向量，然后停容器。
if [[ "${RUN_SMOKE:-no}" == "yes" ]]; then
  require_var LOCAL_PORT
  SMOKE_CID=""
  # 自清理：退出时总是停掉冒烟容器。
  cleanup_smoke() {
    if [[ -n "${SMOKE_CID}" ]]; then
      echo "==> Stopping local smoke container ${SMOKE_CID}"
      docker rm -f "${SMOKE_CID}" >/dev/null 2>&1 || true
    fi
  }
  trap cleanup_smoke EXIT

  echo "==> Local warmup smoke: starting container on ${LOCAL_PORT}:80"
  SMOKE_CID="$(docker run -d --rm -p "${LOCAL_PORT}:80" "${IMAGE_URI}" \
    --model-id /models/Qwen3-Embedding-0.6B --auto-truncate)"

  echo "==> Polling http://127.0.0.1:${LOCAL_PORT}/health (bounded ~5 min)"
  smoke_ready="no"
  for _ in $(seq 1 60); do
    if curl -sf "127.0.0.1:${LOCAL_PORT}/health" >/dev/null 2>&1; then
      smoke_ready="yes"
      break
    fi
    sleep 5
  done
  if [[ "${smoke_ready}" != "yes" ]]; then
    echo "ERROR: smoke container did not become healthy within ~5 min." >&2
    docker logs "${SMOKE_CID}" 2>&1 | tail -n 50 >&2 || true
    exit 1
  fi

  echo "==> Smoke POST /v1/embeddings (Chinese input)"
  SMOKE_RESP="$(curl -sf -X POST "127.0.0.1:${LOCAL_PORT}/v1/embeddings" \
    -H 'Content-Type: application/json' \
    -d '{"input":"这是一条中文 post 内容","model":"Qwen/Qwen3-Embedding-0.6B"}')"

  # 断言长度 1024 且非全零（防 null 向量失败模式）。
  SMOKE_LEN="$(printf '%s' "${SMOKE_RESP}" | jq '.data[0].embedding | length')"
  SMOKE_NONZERO="$(printf '%s' "${SMOKE_RESP}" | jq 'any(.data[0].embedding[]; . != 0)')"
  if [[ "${SMOKE_LEN}" != "1024" ]]; then
    echo "ERROR: smoke embedding length=${SMOKE_LEN}, expected 1024." >&2
    exit 1
  fi
  if [[ "${SMOKE_NONZERO}" != "true" ]]; then
    echo "ERROR: smoke embedding is all zeros (suspect fp16 on CPU)." >&2
    exit 1
  fi
  echo "    Smoke OK: length=1024, non-zero vector."
  cleanup_smoke
  trap - EXIT
fi

# 7. 推送镜像。
echo "==> docker push ${IMAGE_URI}"
docker push "${IMAGE_URI}"

# 8. 把部署钉到推送后的 digest。
echo "==> Resolving pushed image digest"
IMAGE_DIGEST="$(gcloud artifacts docker images describe "${IMAGE_URI}" \
  --project "${AR_PROJECT}" \
  --format='value(image_summary.digest)')"
if [[ -z "${IMAGE_DIGEST}" ]]; then
  echo "ERROR: could not resolve image digest for ${IMAGE_URI}." >&2
  exit 1
fi
IMAGE_REF="${AR_LOCATION}-docker.pkg.dev/${AR_PROJECT}/${AR_REPO}/${IMAGE_NAME}@${IMAGE_DIGEST}"

# 改写 kustomize image 条目（key 与清单仓库名一致）。
echo "==> Pinning kustomize image: embedding-tei=${IMAGE_REF}"
( cd "${DEMO_ROOT}/k8s" && kustomize edit set image "embedding-tei=${IMAGE_REF}" )

echo
echo "==> DONE. Deploy will use the immutable digest ref:"
echo "    ${IMAGE_REF}"
echo "    Next: run ${SCRIPT_DIR}/deploy.sh"
