# Embedding 部署 Demo — TEI + Qwen3-Embedding-0.6B（GKE / CPU / Spot）

---

## 概述

本 demo 把 **Qwen3-Embedding-0.6B** 权重烤进 HuggingFace **Text Embeddings Inference (TEI)** 的 CPU 镜像，以**单副本** Deployment 调度到 **GKE Spot** 节点，并通过 **ClusterIP** 服务 `embedding-svc` 暴露 **OpenAI 兼容**的 `POST /v1/embeddings`，对中文输入返回 **1024 维**向量。

脚本设计为从 **`demo/` 目录**运行，每个脚本都 `source config`：

---

## 操作流程

### 1. 构建镜像

```bash
bash scripts/build-and-push.sh
# 创建 AR 仓库，服务端冒烟可写进 config，或前缀传入：
#   CONFIRM_CREATE_AR=yes RUN_SMOKE=yes bash scripts/build-and-push.sh
```

预期结尾：`==> DONE. Deploy will use the immutable digest ref: ...@sha256:...`

### 2. 部署 Pod

```bash
bash scripts/deploy.sh
```

### 3. 运行脚本（调用并校验）

```bash
# 方式 A：call.sh —— 自己建立并清理 port-forward，curl + jq 校验。
bash scripts/call.sh
```
预期结果：`==> OK: 1024-dim non-zero embedding for Chinese input. Latency ...s.`（**确认返回 1024 维向量**即成功）。

```bash
# 先在一个终端起 port-forward：
kubectl port-forward svc/embedding-svc 8080:80 -n tagging-dev
# 在另一个终端运行（LOCAL_PORT 默认 8080，与 config 对齐）：
LOCAL_PORT=8080 python scripts/call.py
# LOAD_SECONDS=120 python scripts/call.py      # 时长可调；Ctrl-C 可随时停并打印汇总
```

---

## 拆除

```bash
# 删除 Deployment + Service（命名空间已在 kustomization 内）。
kubectl delete -k k8s

# 杀掉残留的 port-forward（若用方式 B 手动起过）。
pkill -f 'kubectl port-forward svc/embedding-svc' 2>/dev/null || true
```

可选删 AR 镜像省空间（不可逆）：

```bash
gcloud artifacts docker images delete \
  us-docker.pkg.dev/k8s-dev-437501/embedding/embedding-tei-qwen3:0.6b-cpu-1.9-v1 \
  --project k8s-dev-437501 --delete-tags
```
