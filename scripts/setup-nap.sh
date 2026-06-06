#!/usr/bin/env bash
# setup-nap.sh — 可选开启集群级 NAP（节点自动预配）+ Spot，让 Spot Pod 自动开出 Spot 节点。
#
# 默认什么都不做：除非 CONFIRM_ENABLE_NAP=yes，否则只打印将要运行的 gcloud 命令 + 只读状态检查后 exit 0。
#
# 注意：dev 是共享集群，启用 NAP 是集群级改动，动手前先问 owner。
# 集群可能已启用 NAP —— 先用下面的只读检查确认是否真有必要。
set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_common.sh"

require_var CLUSTER_NAME
require_var REGION
require_var PROJECT_ID

# 只读状态检查：动共享集群前先看 NAP 是否已有，判断是否真需要。
nap_status() {
  echo "==> Read-only check: current node auto-provisioning (NAP) status"
  echo "    Running: gcloud container clusters describe ..."
  gcloud container clusters describe "${CLUSTER_NAME}" \
    --location "${REGION}" \
    --project "${PROJECT_ID}" \
    --format="value(autoscaling.enableNodeAutoprovisioning)" \
    || echo "    (describe failed — check auth / cluster name / location / permissions)"
}

# 改集群的命令（仅在确认后运行）。自动预配必须带资源上限（--max-cpu/--max-memory）；下面是占位符，运行前须按 dev 集群策略复核。
print_enable_command() {
  cat <<EOF
gcloud container clusters update "${CLUSTER_NAME}" \\
  --location "${REGION}" \\
  --project "${PROJECT_ID}" \\
  --enable-autoprovisioning \\
  --max-cpu REVIEW_ME \\
  --max-memory REVIEW_ME \\
  --autoprovisioning-scopes=https://www.googleapis.com/auth/cloud-platform
  # NOTE: NAP provisions Spot nodes on demand because the Pod carries the Spot
  # nodeSelector + toleration. Replace REVIEW_ME limits and any machine-family
  # / location-policy flags per the dev cluster's NAP policy.
EOF
}

# 先打印当前状态（只读，对共享集群安全）。
nap_status
echo

if [[ "${CONFIRM_ENABLE_NAP:-no}" != "yes" ]]; then
  echo "==> CONFIRM_ENABLE_NAP is not 'yes' (current: '${CONFIRM_ENABLE_NAP:-no}'). Doing NOTHING."
  echo "    The cluster is SHARED — confirm with the cluster owner first."
  echo "    If NAP is already enabled above (True), you likely need nothing."
  echo
  echo "    To enable cluster-level NAP, REVIEW the placeholders below, set"
  echo "    CONFIRM_ENABLE_NAP=yes in config.env, and re-run this script."
  echo "    The command it WOULD run:"
  echo "    ----------------------------------------------------------------"
  print_enable_command
  echo "    ----------------------------------------------------------------"
  exit 0
fi

# 已确认路径：真正改集群。
echo "==> CONFIRM_ENABLE_NAP=yes — proceeding to ENABLE cluster-level NAP."
echo "    (SHARED cluster: you confirmed with the owner, right?)"
echo "    Review the command below; placeholders REVIEW_ME must be real values."
print_enable_command
echo

# 守卫：防止未复核的占位符传到 gcloud。
echo "ERROR: the enable command above still contains REVIEW_ME placeholders for" >&2
echo "       --max-cpu / --max-memory. Edit this script with real limits agreed" >&2
echo "       with the cluster owner, then remove this guard, before running it." >&2
exit 1
