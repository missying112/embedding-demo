#!/usr/bin/env python3
"""call.py — 用 OpenAI SDK 以中文输入对 /v1/embeddings 跑「持续负载」循环。

在固定时长内（LOAD_SECONDS，默认 120s）反复对同一段中文文本调 embeddings，
让 GKE Autopilot 的 CPU 曲线（Cloud Console / kubectl top）出现可见的持续凸起
——单发几个请求在 ~60s 采样粒度下是看不见的。

启动时做一次 1024 维 / 无 NaN / 范数非零的健全性校验（坏服务立即失败），
随后进入串行热循环：周期性打印进度，结束时打印汇总（总请求数、耗时、吞吐、
延迟 min/avg/max）。复用单个 OpenAI client（HTTP keep-alive）。Ctrl-C 干净退出
并打印已有汇总。

前提：已有一个到 127.0.0.1:${LOCAL_PORT} 的 port-forward 在运行。先起一个，
比如跑 call.sh（它会建同样的 port-forward），或：
    kubectl port-forward svc/embedding-svc ${LOCAL_PORT}:80 -n <namespace>

环境变量（都可选）：
    LOCAL_PORT        本地端口（默认 8080），与 config 对齐。
    LOAD_SECONDS      持续负载时长，秒（默认 120）。
    PROGRESS_SECONDS  进度打印间隔，秒（默认 10）。
"""
import math
import os
import sys
import time

from openai import OpenAI

# 从环境读 LOCAL_PORT（默认 8080），与 config 对齐。
LOCAL_PORT = os.environ.get("LOCAL_PORT", "8080")
BASE_URL = f"http://127.0.0.1:{LOCAL_PORT}/v1"

# TEI 忽略 api_key（本 demo 未设 API_KEY）与 model 字段（单模型服务）——两者仅为 SDK 兼容传入。
client = OpenAI(base_url=BASE_URL, api_key="not-needed")

MODEL = "Qwen/Qwen3-Embedding-0.6B"
TEXT = "这是一条中文 post 内容"
EXPECTED_DIM = 1024

# 持续负载参数（环境可调，保持简单）。
LOAD_SECONDS = float(os.environ.get("LOAD_SECONDS", "120"))
PROGRESS_SECONDS = float(os.environ.get("PROGRESS_SECONDS", "10"))


def embed_once() -> tuple[list[float], float]:
    """返回单次 embeddings 调用的 (向量, 延迟秒)。"""
    start = time.perf_counter()
    resp = client.embeddings.create(input=TEXT, model=MODEL)
    elapsed = time.perf_counter() - start
    return resp.data[0].embedding, elapsed


def validate(vector: list[float]) -> str | None:
    """对向量做一次性健全性校验；OK 返回 None，否则返回错误信息。"""
    if len(vector) != EXPECTED_DIM:
        return (
            f"embedding dimension is {len(vector)}, expected {EXPECTED_DIM} "
            "— FAILING LOUDLY."
        )
    if any(math.isnan(x) for x in vector):
        return "embedding contains NaN values."
    if math.sqrt(sum(x * x for x in vector)) == 0.0:
        return "embedding has zero norm (suspect fp16 on CPU)."
    return None


def print_summary(latencies: list[float], elapsed: float) -> None:
    """打印最终（或中断时的）汇总。"""
    n = len(latencies)
    if n == 0 or elapsed <= 0:
        print("==> No completed requests to summarize.")
        return
    print(
        "==> SUMMARY: "
        f"{n} requests in {elapsed:.1f}s "
        f"({n / elapsed:.2f} req/s); "
        f"latency min/avg/max = "
        f"{min(latencies):.4f}/{sum(latencies) / n:.4f}/{max(latencies):.4f}s."
    )


def main() -> int:
    print(f"==> POST {BASE_URL}/embeddings (Chinese input)")
    print(
        f"    Sustained load: LOAD_SECONDS={LOAD_SECONDS:.0f}, "
        f"PROGRESS_SECONDS={PROGRESS_SECONDS:.0f}."
    )

    # 第一次调用 + 一次性健全性校验（坏服务立即失败）。这次也计入总数。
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

    err = validate(vector)
    if err is not None:
        print(f"ERROR: {err}", file=sys.stderr)
        return 1

    norm = math.sqrt(sum(x * x for x in vector))
    print(
        f"==> OK: {EXPECTED_DIM}-dim vector, norm={norm:.4f}, no NaN. "
        f"First-call latency {first_latency:.4f}s. Starting load loop..."
    )

    latencies: list[float] = [first_latency]
    start = time.perf_counter()
    deadline = start + LOAD_SECONDS
    next_progress = start + PROGRESS_SECONDS
    failed = False

    try:
        # 串行热循环：~0.5s/req 即可让一核持续繁忙，曲线出现明显凸起。
        while time.perf_counter() < deadline:
            _, latency = embed_once()
            latencies.append(latency)
            now = time.perf_counter()
            if now >= next_progress:
                elapsed = now - start
                print(
                    f"    [{elapsed:5.1f}s] {len(latencies)} reqs, "
                    f"avg {sum(latencies) / len(latencies):.4f}s"
                )
                next_progress += PROGRESS_SECONDS
    except KeyboardInterrupt:
        # Ctrl-C：干净退出，打印已有汇总。
        print("\n==> Interrupted (Ctrl-C).")
    except Exception as exc:  # noqa: BLE001 - Spot 抢占 / port-forward 掉线等
        failed = True
        print(f"\nERROR: request failed mid-loop: {exc}", file=sys.stderr)
        print(
            "       Pod preempted (Spot) or port-forward dropped? "
            f"Check the pod and the forward to 127.0.0.1:{LOCAL_PORT}.",
            file=sys.stderr,
        )

    print_summary(latencies, time.perf_counter() - start)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
