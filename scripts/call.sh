#!/usr/bin/env bash
# call.sh — 经 port-forward 用中文输入调 /v1/embeddings 并校验响应。
#
# 流程：
#   1. 后台起 kubectl port-forward svc/embedding-svc LOCAL_PORT:80。
#   2. trap 退出时杀掉它（并检测它是否自己挂了）。
#   3. health-poll /health 到 200（有界），再发请求。
#   4. jq 校验：HTTP 200、向量长度 == 1024、非全零。
#   5. 打印实测延迟（curl -w '%{time_total}'）。
#
# 幂等/自清理：port-forward 在退出时总会被拆掉。
set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_common.sh"

require_var NAMESPACE
require_var LOCAL_PORT

command -v jq >/dev/null 2>&1 || { echo "ERROR: jq is required but not installed." >&2; exit 1; }

# 1/2. 后台起 port-forward；trap 清理。
PF_PID=""
cleanup() {
  if [[ -n "${PF_PID}" ]] && kill -0 "${PF_PID}" 2>/dev/null; then
    kill "${PF_PID}" 2>/dev/null || true
    wait "${PF_PID}" 2>/dev/null || true
  fi
}
trap cleanup EXIT

echo "==> Starting port-forward svc/embedding-svc ${LOCAL_PORT}:80 in ${NAMESPACE}"
kubectl port-forward "svc/embedding-svc" "${LOCAL_PORT}:80" -n "${NAMESPACE}" >/dev/null 2>&1 &
PF_PID=$!

# 3. health-poll（非 sleep）到 200，有界。Spot 下 Pod 重启会让 port-forward 静默死掉，下面的循环也检测 PF 进程是否已死。
echo "==> Health-polling http://127.0.0.1:${LOCAL_PORT}/health (bounded ~60s)"
ready="no"
for _ in $(seq 1 30); do
  if ! kill -0 "${PF_PID}" 2>/dev/null; then
    echo "ERROR: port-forward process died (Pod restart? check the deployment)." >&2
    exit 1
  fi
  if curl -sf "127.0.0.1:${LOCAL_PORT}/health" >/dev/null 2>&1; then
    ready="yes"
    break
  fi
  sleep 2
done
if [[ "${ready}" != "yes" ]]; then
  echo "ERROR: /health did not return 200 within the timeout." >&2
  exit 1
fi
echo "    Healthy."

# 4/5. POST /v1/embeddings，抓 body + HTTP 码 + 延迟。TEI 忽略 model 字段（单模型服务），传 HF id 无害但不校验。
echo "==> POST /v1/embeddings (Chinese input)"
TMP_BODY="$(mktemp)"
trap 'rm -f "${TMP_BODY}"; cleanup' EXIT

# %{http_code} 与 %{time_total} 走 stdout；JSON body 写入文件。
META="$(curl -s -o "${TMP_BODY}" -w '%{http_code} %{time_total}' \
  -X POST "127.0.0.1:${LOCAL_PORT}/v1/embeddings" \
  -H 'Content-Type: application/json' \
  -d '{"input":"这是一条中文 post 内容","model":"Qwen/Qwen3-Embedding-0.6B"}')"
HTTP_CODE="${META%% *}"
LATENCY="${META##* }"

echo "    HTTP ${HTTP_CODE}, latency ${LATENCY}s"
if [[ "${HTTP_CODE}" != "200" ]]; then
  echo "ERROR: expected HTTP 200, got ${HTTP_CODE}. Body:" >&2
  cat "${TMP_BODY}" >&2
  exit 1
fi

# 校验：长度 == 1024 且非全零（防 null 向量）。
LEN="$(jq '.data[0].embedding | length' "${TMP_BODY}")"
NONZERO="$(jq 'any(.data[0].embedding[]; . != 0)' "${TMP_BODY}")"

if [[ "${LEN}" != "1024" ]]; then
  echo "ERROR: embedding dimension is ${LEN}, expected 1024 — FAILING LOUDLY." >&2
  exit 1
fi
if [[ "${NONZERO}" != "true" ]]; then
  echo "ERROR: embedding is all zeros (suspect fp16 on CPU)." >&2
  exit 1
fi

echo "==> OK: 1024-dim non-zero embedding for Chinese input. Latency ${LATENCY}s."
