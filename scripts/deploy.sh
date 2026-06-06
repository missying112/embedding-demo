#!/usr/bin/env bash
# deploy.sh — 取集群凭据、apply kustomization，并等 rollout。
#
# 幂等：get-credentials 与 kubectl apply -k 都可重跑。命名空间 tagging-dev 由 kustomization 自己注入，不额外传冲突的 -n。
set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_common.sh"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

require_var CLUSTER_NAME
require_var REGION
require_var PROJECT_ID
require_var NAMESPACE

# 1. 集群凭据。
echo "==> get-credentials for ${CLUSTER_NAME} (${REGION}) in ${PROJECT_ID}"
gcloud container clusters get-credentials "${CLUSTER_NAME}" \
  --location "${REGION}" \
  --project "${PROJECT_ID}"

# 2. apply kustomization（命名空间已写进 kustomization.yaml）。
echo "==> kubectl apply -k ${DEMO_ROOT}/k8s"
kubectl apply -k "${DEMO_ROOT}/k8s"

# 3. 等 rollout。长超时覆盖 CPU warmup + Spot 调度延迟。
echo "==> Waiting for rollout of deploy/embedding-tei in ${NAMESPACE} (up to 10m)"
if kubectl rollout status deploy/embedding-tei -n "${NAMESPACE}" --timeout=10m; then
  echo
  echo "==> Rollout SUCCESS. Pods:"
  kubectl get pods -n "${NAMESPACE}" -l app=embedding-tei -o wide
  echo
  echo "==> Next: run ${SCRIPT_DIR}/call.sh (or call.py) to exercise /v1/embeddings."
else
  # 失败/超时排障：区分"无 Spot 容量 Pending"与"warmup 慢"，并暴露跨项目 ImagePullBackOff。
  echo >&2
  echo "==> ROLLOUT FAILED/TIMED OUT — triage:" >&2
  echo "---- recent events --------------------------------------------------" >&2
  kubectl get events -n "${NAMESPACE}" --sort-by=.lastTimestamp >&2 || true
  echo "---- pod describe ---------------------------------------------------" >&2
  kubectl describe pod -n "${NAMESPACE}" -l app=embedding-tei >&2 || true
  echo "---------------------------------------------------------------------" >&2
  echo "HINT: this deploy is CROSS-PROJECT (image in ${AR_PROJECT:-k8s-dev-437501}, cluster in ${PROJECT_ID})." >&2
  echo "      On ImagePullBackOff, the circlecat GKE node service account needs" >&2
  echo "      roles/artifactregistry.reader on ${AR_PROJECT:-k8s-dev-437501}." >&2
  echo "      On Pending, suspect no Spot capacity / NAP not enabled." >&2
  echo "      On OOMKilled in describe, raise the memory limit." >&2
  exit 1
fi
