#!/usr/bin/env python3
"""call.py — 用 OpenAI SDK 以中文输入调 /v1/embeddings。

证明 OpenAI 兼容端点能像真实 Python 调用方那样使用。校验 1024 维、
无 NaN、范数非零的向量，并打印首次调用延迟（外加一次可选的热身二次调用）。

前提：已有一个到 127.0.0.1:${LOCAL_PORT} 的 port-forward 在运行。先起一个，
比如跑 call.sh（它会建同样的 port-forward），或：
    kubectl port-forward svc/embedding-svc ${LOCAL_PORT}:80 -n <namespace>

LOCAL_PORT 从环境读取（默认 8080），与 config.env 对齐。
"""
import math
import os
import sys
import time

from openai import OpenAI

# 从环境读 LOCAL_PORT（默认 8080），与 config.env 对齐。
LOCAL_PORT = os.environ.get("LOCAL_PORT", "8080")
BASE_URL = f"http://127.0.0.1:{LOCAL_PORT}/v1"

# TEI 忽略 api_key（本 demo 未设 API_KEY）与 model 字段（单模型服务）——两者仅为 SDK 兼容传入。
client = OpenAI(base_url=BASE_URL, api_key="not-needed")

MODEL = "Qwen/Qwen3-Embedding-0.6B"
TEXT = "这是一条中文 post 内容"
EXPECTED_DIM = 1024


def embed_once() -> tuple[list[float], float]:
    """返回单次 embeddings 调用的 (向量, 延迟秒)。"""
    start = time.perf_counter()
    resp = client.embeddings.create(input=TEXT, model=MODEL)
    elapsed = time.perf_counter() - start
    return resp.data[0].embedding, elapsed


def main() -> int:
    print(f"==> POST {BASE_URL}/embeddings (Chinese input)")
    try:
        vector, first_latency = embed_once()
    except Exception as exc:  # noqa: BLE001 - 清晰暴露任何 SDK/连接错误
        print(f"ERROR: embeddings call failed: {exc}", file=sys.stderr)
        print(
            "       Is a port-forward to "
            f"127.0.0.1:{LOCAL_PORT} running? (run call.sh first)",
            file=sys.stderr,
        )
        return 1

    # 校验维度。
    if len(vector) != EXPECTED_DIM:
        print(
            f"ERROR: embedding dimension is {len(vector)}, expected {EXPECTED_DIM} "
            "— FAILING LOUDLY.",
            file=sys.stderr,
        )
        return 1

    # 无 NaN。
    if any(math.isnan(x) for x in vector):
        print("ERROR: embedding contains NaN values.", file=sys.stderr)
        return 1

    # 范数非零（防 null 向量失败模式）。
    norm = math.sqrt(sum(x * x for x in vector))
    if norm == 0.0:
        print("ERROR: embedding has zero norm (suspect fp16 on CPU).", file=sys.stderr)
        return 1

    print(
        f"==> OK: {EXPECTED_DIM}-dim vector, norm={norm:.4f}, no NaN. "
        f"First-call latency {first_latency:.4f}s."
    )

    # 可选热身二次调用，对比冷/热延迟。
    _, warm_latency = embed_once()
    print(f"    Warm second-call latency {warm_latency:.4f}s.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
