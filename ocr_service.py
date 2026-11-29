#!/usr/bin/env python3
"""
RapidOCR FastAPI — OpenAI 兼容 CPU OCR 服务 (本地 venv 版)

参照 docker/rapidocr (app_rapidocr.py + Dockerfile) 的服务端逻辑, 拆到本地
python venv 直接跑, 不依赖 Docker。

端点 (OpenAI 兼容):
  POST /v1/chat/completions  — 消息里放 data:image 的 image_url, 返回识别文本
  POST /v1/ocr               — 直接传图片路径 (本地开发用)
  GET  /v1/models            — OpenAI 兼容 model 列表
  GET  /healthz              — 健康检查

引擎: rapidocr-onnxruntime (ONNX Runtime CPU, 默认 ONNX 模型随包内置, 离线不下载)
特点: 无 Paddle 框架依赖, 启动快、CPU 友好
"""
import sys
import time
import io
import base64
from pathlib import Path
from typing import Optional, List, Dict, Any

# Windows GBK 控制台/管道: 强制 UTF-8 stdio, 防止 print 非 GBK 字符(emoji/⚠)崩溃
for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

# ── OCR 引擎 ──────────────────────────────────────────────
try:
    from rapidocr_onnxruntime import RapidOCR
except ImportError:
    print("[ERROR] rapidocr-onnxruntime 未安装")
    print("        本地 venv 安装: pip install rapidocr-onnxruntime")
    sys.exit(1)

# ── Web 框架 ──────────────────────────────────────────────
from fastapi import FastAPI, HTTPException
from fastapi.responses import JSONResponse
from pydantic import BaseModel

import cv2
import numpy as np
from PIL import Image


MODEL_NAME = "rapidocr-lite"
# 模型别名: 客户端可传 rapidocr / rapidocr-lite 任一名称 (兼容不同配置)
MODEL_ALIASES = {"rapidocr", "rapidocr-lite", MODEL_NAME}
HOST = "0.0.0.0"
PORT = 8007

# 引擎单例
_ENGINE: Optional[RapidOCR] = None
_ENGINE_INIT_MS = 0


def _get_engine() -> RapidOCR:
    """惰性初始化 OCR 引擎 (单例)"""
    global _ENGINE, _ENGINE_INIT_MS
    if _ENGINE is None:
        t0 = time.time()
        print("[INFO] 初始化 RapidOCR 引擎 (ONNX Runtime CPU, 模型随包内置, 离线)...")
        # 模型路径全 None → 自动使用 rapidocr-onnxruntime 包内置 models/*.onnx
        _ENGINE = RapidOCR(
            det_use_cpu=True,
            rec_use_cpu=True,
            cls_use_cpu=True,
            det_score_threshold=0.3,
            rec_score_threshold=0.5,
            verbose=False,
        )
        _ENGINE_INIT_MS = round((time.time() - t0) * 1000)
        print(f"[INFO] RapidOCR 引擎就绪 ({_ENGINE_INIT_MS}ms)")
    return _ENGINE


def prewarm() -> None:
    """预热引擎 (可选, 避免首请求承担 2-5s 冷启动)"""
    _get_engine()


def recognize_bgr(img_bgr: np.ndarray) -> Dict[str, Any]:
    """识别一张 BGR 图片 (与 Docker 版 app_rapidocr.py 解析逻辑一致, 兼容新旧返回结构)"""
    if _ENGINE is None:
        _get_engine()
    t0 = time.time()
    result, _elapse = _ENGINE(img_bgr)
    elapsed_ms = round((time.time() - t0) * 1000)

    texts = []
    if result:
        for item in result:
            box = item[0]
            if len(item) >= 3:
                # 新版: [box, text, conf]
                text, conf = item[1], item[2]
            else:
                # 老版: [box, (text, conf)]
                text, conf = item[1][0], item[1][1]
            if isinstance(conf, (list, tuple)):
                conf = conf[0] if conf else 0.0
            texts.append({"text": text, "confidence": round(float(conf), 4), "box": box})

    return {
        "texts": texts,
        "full_text": "\n".join(t["text"] for t in texts),
        "count": len(texts),
        "elapsed_ms": elapsed_ms,
    }


# ── FastAPI 应用 ──────────────────────────────────────────
app = FastAPI(
    title=f"RapidOCR (OpenAI-Compatible) [{MODEL_NAME}]",
    description="RapidOCR — CPU OCR (ONNX Runtime), OpenAI 兼容协议",
    version="1.0.0",
)


class ChatCompletionRequest(BaseModel):
    model: str
    messages: List[Dict[str, Any]]
    temperature: Optional[float] = None
    max_tokens: Optional[int] = None
    stream: bool = False


@app.get("/healthz")
async def healthz():
    return {
        "status": "ok",
        "model": MODEL_NAME,
        "engine": "rapidocr-onnxruntime (ONNX Runtime CPU)",
        "model_size_mb": "~15MB (内置)",
        "host": HOST,
        "port": PORT,
    }


@app.get("/v1/models")
async def list_models():
    return {
        "object": "list",
        "data": [
            {"id": alias, "object": "model", "owned_by": "rapidocr",
             "capabilities": ["cpu-ocr", "chinese", "english"]}
            for alias in sorted(MODEL_ALIASES)
        ],
    }


# 多路径注册: 兼容三种 OpenAI 客户端行为 ——
#   1. baseUrl 止于 /v1, 客户端自行拼 /chat/completions (官方惯例)
#   2. baseUrl 已含完整路径 /v1/chat/completions, 客户端直发
#   3. 客户端在完整路径 baseUrl 上再拼一次 (双路径)
@app.post("/chat/completions")
@app.post("/v1/chat/completions/chat/completions")
@app.post("/v1/chat/completions")
async def chat_completions(request: ChatCompletionRequest):
    if request.model not in MODEL_ALIASES:
        raise HTTPException(
            status_code=404,
            detail=f"Model '{request.model}' not found (supported: {sorted(MODEL_ALIASES)})",
        )

    # 提取 messages 里的 base64 data URI
    images: List[np.ndarray] = []
    for msg in request.messages:
        content = msg.get("content", [])
        if isinstance(content, list):
            for part in content:
                if part.get("type") == "image_url":
                    url = part.get("image_url", {}).get("url", "")
                    if url.startswith("data:image"):
                        _, b64 = url.split(",", 1)
                        img_bytes = base64.b64decode(b64)
                        img = Image.open(io.BytesIO(img_bytes)).convert("RGB")
                        img_bgr = cv2.cvtColor(np.array(img), cv2.COLOR_RGB2BGR)
                        images.append(img_bgr)

    if not images:
        raise HTTPException(status_code=400, detail="No image found in messages.")

    results = [recognize_bgr(img) for img in images]
    full_text = "\n\n".join(r["full_text"] for r in results)

    return {
        "id": f"chatcmpl-{int(time.time())}",
        "object": "chat.completion",
        "created": int(time.time()),
        "model": MODEL_NAME,
        "choices": [{
            "index": 0,
            "message": {"role": "assistant", "content": full_text},
            "finish_reason": "stop",
        }],
        "usage": {"prompt_tokens": 0, "completion_tokens": 0, "total_tokens": 0},
        "metadata": {
            "engine": "rapidocr-onnxruntime",
            "mode": "CPU",
            "processing_time_ms": results[0]["elapsed_ms"] if results else 0,
            "texts_count": results[0]["count"] if results else 0,
        },
    }


class OcrPathRequest(BaseModel):
    image_path: str


@app.post("/ocr")
@app.post("/v1/ocr/ocr")
@app.post("/v1/ocr")
async def ocr_direct(req: OcrPathRequest):
    """直接 OCR 接口 (本地开发用, 传图片路径)"""
    p = Path(req.image_path)
    if not p.exists():
        raise HTTPException(status_code=400, detail=f"Image not found: {req.image_path}")
    img = Image.open(p).convert("RGB")
    img_bgr = cv2.cvtColor(np.array(img), cv2.COLOR_RGB2BGR)
    result = recognize_bgr(img_bgr)
    return {
        "success": True,
        "texts": result["texts"],
        "full_text": result["full_text"],
        "count": result["count"],
        "elapsed_ms": result["elapsed_ms"],
    }


# ── 主入口 ────────────────────────────────────────────────
def main():
    global HOST, PORT
    import argparse
    parser = argparse.ArgumentParser(description="RapidOCR FastAPI Server")
    parser.add_argument("--host", default=HOST, help="服务地址 (默认 0.0.0.0)")
    parser.add_argument("--port", type=int, default=PORT, help="服务端口 (默认 8007)")
    parser.add_argument("--prewarm", action="store_true",
                       help="启动时预热引擎 (避免首请求冷启动 2-5s)")
    args = parser.parse_args()

    HOST, PORT = args.host, args.port

    print("=" * 60)
    print(f"RapidOCR FastAPI Server [{MODEL_NAME}]")
    print(f"  Host: {HOST}:{PORT}")
    print(f"  Engine: rapidocr-onnxruntime (ONNX Runtime CPU)")
    print(f"  Model: ~15MB (内置, 离线)")
    if args.prewarm:
        prewarm()
    print("=" * 60)

    import uvicorn
    uvicorn.run(app, host=HOST, port=PORT, log_level="info")


if __name__ == "__main__":
    main()
