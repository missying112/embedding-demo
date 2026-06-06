# 把 Qwen3-Embedding-0.6B 权重烤进 TEI CPU 镜像：自包含、冷启动快（镜像 +~1.2GB）。

# Stage 1 — downloader：拉取钉死的权重快照。
FROM python:3.12-slim AS downloader

# 钉权重 commit SHA 保证镜像可复现；构建期可覆盖 --build-arg WEIGHT_REVISION=<sha>。
ARG WEIGHT_REVISION=97b0c614be4d77ee51c0cef4e5f07c00f9eb65b3

# 钉 huggingface_hub 版本保证可复现；
RUN pip install --no-cache-dir "huggingface_hub==1.18.0"

# --local-dir 把权重铺到字面本地目录，供 runtime 用 --model-id 指向（须含 config.json）。
RUN hf download Qwen/Qwen3-Embedding-0.6B \
        --revision "${WEIGHT_REVISION}" \
        --local-dir /weights/Qwen3-Embedding-0.6B

# Stage 2 — runtime：用 cpu-1.9 CPU 镜像。
# base 钉 index digest 保证可复现（多架构 manifest，构建时按平台自动选子镜像）；
FROM ghcr.io/huggingface/text-embeddings-inference:cpu-1.9@sha256:ad950d30878eceb72aaf32024d26fa2b1d04a75304fa0b4776b49aa1941fea07

# 权重放 /models
# COPY 保留 world-readable（0644/0755），让运行时的非 root UID 1000 能读。
COPY --from=downloader /weights/Qwen3-Embedding-0.6B /models/Qwen3-Embedding-0.6B

# 离线靠 --model-id 指向本地路径；HF_HUB_OFFLINE=1 只是防意外联网的兜底（变量名是 huggingface_hub 约定）。
ENV HF_HUB_OFFLINE=1

# 守卫：丢了权重的镜像绝不出厂——config.json 与至少一个 .safetensors 必须在场。
RUN test -f /models/Qwen3-Embedding-0.6B/config.json \
    && ls /models/Qwen3-Embedding-0.6B/*.safetensors

# CPU 不要设 --dtype：fp16 在 CPU 上会产出 null 向量（仅 GPU 用 fp16）。

# 保留镜像自带 TEI entrypoint（绑 PORT=80）。模型 args 由 K8s 清单提供，不在此硬编码为 CMD，使镜像通用。
#
# 实际运行 args（清单传入 / 本地冒烟用）：
#   --model-id /models/Qwen3-Embedding-0.6B --auto-truncate
# 本地冒烟（仅主机 Docker，端口 80 内部）：
#   docker run --rm -p 8080:80 <image> --model-id /models/Qwen3-Embedding-0.6B --auto-truncate
#   再轮询 GET /health 到 200、POST /v1/embeddings、断言 len==1024、无 NaN、范数非零。
