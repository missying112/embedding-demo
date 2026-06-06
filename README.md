# Embedding 部署 Demo — TEI + Qwen3-Embedding-0.6B（GKE / CPU / Spot）

> 本文件是可执行 **runbook**。所有改动云/集群状态的操作均由**你在自己的环境**执行（本仓库作者环境无对应的 auth/docker/cluster）。

---

## 概述

本 demo 把 **Qwen3-Embedding-0.6B** 权重烤进 HuggingFace **Text Embeddings Inference (TEI)** 的 CPU 镜像，以**单副本** Deployment 调度到 **GKE Spot** 节点，并通过 **ClusterIP** 服务 `embedding-svc` 暴露 **OpenAI 兼容**的 `POST /v1/embeddings`，对中文输入返回 **1024 维**向量。

锁定目标：项目 `circlecat`、集群 `dev`、区域 `us-west1`（区域级，`ZONE` 留空）、命名空间 `tagging-dev`，镜像在 `k8s-dev-437501/embedding`（**与集群项目不同 → 跨项目拉取**）。

脚本设计为从 **`demo/` 目录**运行，每个脚本都 `source config.env`：

```bash
cd /home/jxie/embedding/demo
```

---

## 操作流程

### 1. 配置

```bash
cp config.env.example config.env
# 编辑 config.env，把 WEIGHT_REVISION 填为：
#   WEIGHT_REVISION=97b0c614be4d77ee51c0cef4e5f07c00f9eb65b3
# 并复核 PROJECT_ID / CLUSTER_NAME / REGION / AR_* / NAMESPACE / LOCAL_PORT（默认已对）。
```

什么做了什么：脚本从这里读取全部配置；`WEIGHT_REVISION` 留空会让构建 fail-fast。`config.env` 已被 gitignore，不入库。

> 认证（交互式，在你自己的 shell 里）：`gcloud auth login && gcloud config set project circlecat`。
> 可选 NAP：`bash scripts/setup-nap.sh` 默认只读 + 只 echo 它将运行的命令；改集群级 NAP 需在 `config.env` 设 `CONFIRM_ENABLE_NAP=yes`（共享集群，动手前先问 owner，集群可能已启用）。

### 2. 构建镜像

```bash
bash scripts/build-and-push.sh
# 首次需创建 AR 仓库：CONFIRM_CREATE_AR=yes（或预先手动建）。
# 可选本地冒烟：RUN_SMOKE=yes（在构建机 CPU 上拉起容器、轮询 /health、发一条中文断言 1024 维非零，再销毁）。
# 这些开关可写进 config.env，或前缀传入：
#   CONFIRM_CREATE_AR=yes RUN_SMOKE=yes bash scripts/build-and-push.sh
```

什么做了什么：算出 `IMAGE_URI` → 强制校验 `WEIGHT_REVISION` → 确认/创建 AR 仓库 → `gcloud auth configure-docker` → `docker build` → 可选冒烟 → `docker push` → 取摘要并 `kustomize edit set image` 把**不可变 digest** 钉进清单。
预期结尾：`==> DONE. Deploy will use the immutable digest ref: ...@sha256:...`

### 3. 部署 Pod

```bash
bash scripts/deploy.sh
```

什么做了什么：`get-credentials` → `kubectl apply -k k8s`（命名空间 `tagging-dev` 已在 kustomization 内，不额外传 `-n`）→ `kubectl rollout status deploy/embedding-tei -n tagging-dev --timeout=10m`。
预期结果：`deployment "embedding-tei" successfully rolled out`，Pod `1/1 Running` 落在 Spot 节点。失败/超时时脚本会自动打印 `kubectl get events` 与 `describe pod` 并给出排障方向。

### 4. 运行脚本（调用并校验）

```bash
# 方式 A：call.sh —— 自己建立并清理 port-forward，curl + jq 校验。
bash scripts/call.sh
```

什么做了什么：起 `port-forward svc/embedding-svc 8080:80` → health-poll `/health` → POST `/v1/embeddings`（中文输入）→ 断言 HTTP 200、向量长度 == 1024、非全零。
预期结果：`==> OK: 1024-dim non-zero embedding for Chinese input. Latency ...s.`（**确认返回 1024 维向量**即成功）。

```bash
# 方式 B：call.py（OpenAI SDK，需 pip install openai）—— 不自建 port-forward。
# 先在一个终端起 port-forward：
kubectl port-forward svc/embedding-svc 8080:80 -n tagging-dev
# 在另一个终端运行（LOCAL_PORT 默认 8080，与 config.env 对齐）：
LOCAL_PORT=8080 python scripts/call.py
```

预期结果：`==> OK: 1024-dim vector, norm=..., no NaN. ...`（TEI 忽略 `model` 字段与 `api_key`，仅为 SDK 兼容传入）。

---

## 拆除

```bash
# 删除 Deployment + Service（命名空间已在 kustomization 内）。
kubectl delete -k k8s

# 杀掉残留的 port-forward（若用方式 B 手动起过）。
pkill -f 'kubectl port-forward svc/embedding-svc' 2>/dev/null || true
```

NAP 预配的 Spot 节点在无 Pod 后由 NAP 自动回收。可选删 AR 镜像省空间（不可逆）：

```bash
gcloud artifacts docker images delete \
  us-docker.pkg.dev/k8s-dev-437501/embedding/embedding-tei-qwen3:0.6b-cpu-1.9-v1 \
  --project k8s-dev-437501 --delete-tags
```

---

## 排障（症状 → 动作）

- **ImagePullBackOff（跨项目，最常踩）**：镜像在 `k8s-dev-437501`、集群在 `circlecat`，`circlecat` 的 **GKE 节点服务账号**（默认 Compute Engine 默认 SA `<circlecat-项目编号>-compute@developer.gserviceaccount.com`）必须在 `k8s-dev-437501` 上有 `roles/artifactregistry.reader`：

  ```bash
  gcloud projects add-iam-policy-binding k8s-dev-437501 \
    --member="serviceAccount:<circlecat-项目编号>-compute@developer.gserviceaccount.com" \
    --role="roles/artifactregistry.reader"
  ```

- **Pod Pending**：无 Spot 容量 / NAP 未启用 / `nodeSelector` 与 toleration 不匹配（`deployment.yaml` 里 `cloud.google.com/gke-spot: "true"`）。Spot 容量尽力而为。
- **OOMKilled**：`kubectl describe pod -n tagging-dev -l app=embedding-tei` 看 `Last State`；清单为 `requests 4Gi / limits 6Gi`，仍 OOM 则调高 `deployment.yaml` 的 `limits.memory`。
