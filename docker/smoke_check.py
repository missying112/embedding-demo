#!/usr/bin/env python3
# 服务端冒烟断言：轮询 /health → POST /v1/embeddings（中文）→ 断言 1024 维且非全零。
# 仅用标准库（无 pip）。由 cloudbuild.yaml 的 smoke step 在 python:3.12-slim 容器内、
# 经 cloudbuild 默认网络以主机名 "smoke" 访问刚构建出的镜像容器。
import json
import sys
import time
import urllib.request

BASE = "http://smoke:80"
MODEL = "Qwen/Qwen3-Embedding-0.6B"
INPUT = "这是一条中文 post 内容"
EXPECTED_DIM = 1024


def main() -> int:
    # 轮询 /health，最多 ~5 分钟（与原本地冒烟一致：60 次 × 5s）。
    for _ in range(60):
        try:
            with urllib.request.urlopen(f"{BASE}/health", timeout=5) as r:
                if r.status == 200:
                    break
        except Exception:
            pass
        time.sleep(5)
    else:
        print("ERROR: smoke container did not become healthy within ~5 min.", file=sys.stderr)
        return 1

    # POST 一条中文输入。
    payload = json.dumps({"input": INPUT, "model": MODEL}).encode("utf-8")
    req = urllib.request.Request(
        f"{BASE}/v1/embeddings",
        data=payload,
        headers={"Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=30) as r:
        resp = json.load(r)

    emb = resp["data"][0]["embedding"]
    # 断言长度 1024 且非全零（防 CPU 上 fp16 产出的 null 向量失败模式）。
    if len(emb) != EXPECTED_DIM:
        print(f"ERROR: smoke embedding length={len(emb)}, expected {EXPECTED_DIM}.", file=sys.stderr)
        return 1
    if not any(x != 0 for x in emb):
        print("ERROR: smoke embedding is all zeros (suspect fp16 on CPU).", file=sys.stderr)
        return 1

    print(f"    Smoke OK: length={EXPECTED_DIM}, non-zero vector.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
