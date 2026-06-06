#!/usr/bin/env bash
# build-and-push.sh — 构建 TEI+Qwen3 镜像、推送到 Artifact Registry，并把部署钉到不可变 digest。
#
# 步骤（全部带门控/参数化，无项目特定硬编码）：
#   1. 由配置变量算出 IMAGE_URI。
#   2. 强制 WEIGHT_REVISION（可复现构建必填）。
#   3. 确认 AR 仓库存在（仅 CONFIRM_CREATE_AR=yes 时创建）。
#   4. gcloud builds submit：在 AR_PROJECT 服务端 docker build（转发 WEIGHT_REVISION）、
#      可选服务端 warmup 冒烟（RUN_SMOKE=yes）、并在成功后 push（见 docker/cloudbuild.yaml）。
#   5. 取 digest 并 kustomize edit set image 钉死。
#
# 注：构建在 Cloud Build 上进行，本机无需 docker daemon；要求 AR_PROJECT 已启用 Cloud Build API，
#     其 Cloud Build 服务账号对 AR 仓库有 artifactregistry.writer，运行者有 cloudbuild.builds.editor。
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
    echo "       To create it, either set CONFIRM_CREATE_AR=yes in config, or run:" >&2
    echo "         gcloud artifacts repositories create \"${AR_REPO}\" \\" >&2
    echo "           --repository-format=docker --location \"${AR_LOCATION}\" --project \"${AR_PROJECT}\"" >&2
    exit 1
  fi
fi

# 4. 用 Cloud Build 在服务端构建（可选冒烟）并推送 —— 本机无需 docker daemon。
#    WEIGHT_REVISION / IMAGE_URI / RUN_SMOKE 经 --substitutions 透传给 docker/cloudbuild.yaml；
#    冒烟由 RUN_SMOKE=yes 门控（在 CB worker 的 CPU 上断言 1024 维非全零）；
#    push 由 cloudbuild.yaml 的 images: 在所有 step 成功后执行（冒烟失败则不推）。
echo "==> Cloud Build submit (project=${AR_PROJECT}, RUN_SMOKE=${RUN_SMOKE:-no})"
gcloud builds submit "${DEMO_ROOT}/docker" \
  --project "${AR_PROJECT}" \
  --config "${DEMO_ROOT}/docker/cloudbuild.yaml" \
  --substitutions=_IMAGE_URI="${IMAGE_URI}",_WEIGHT_REVISION="${WEIGHT_REVISION}",_RUN_SMOKE="${RUN_SMOKE:-no}"

# 5. 把部署钉到推送后的 digest。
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
