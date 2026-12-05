# FastAPI Service（PaddleOCR / RapidOCR，早期快照）

> 中文 | [English](#english)

> **状态：历史原型（legacy snapshot）。** 这是最早的 FastAPI 服务快照，也是 `feat/docker-rapidocr` 与 `feat/rapidocr-portable` 的根提交。依赖版本和 RapidOCR 返回结构后来都发生了变化，本分支代码没有按当前版本继续适配。新部署请优先使用 `feat/rapidocr-fastapi`（RapidOCR + venv，维护中）。

## 文件

| 文件 | 说明 |
|---|---|
| `app.py` | FastAPI 服务（OpenAI 兼容：`/healthz`、`/v1/models`、`/v1/chat/completions`） |
| `ocr.py` | 独立 CLI OCR 入口（RapidOCR + ONNX Runtime） |
| `requirements.txt` | 当时的依赖快照 |
| `paddle-ocr.spec` | PyInstaller 打包快照 |
| `upload.py` | 维护者用的 GitHub Release 上传脚本 |
| `paddle-ocr.ico` / `paddle-ocr.jpeg` | 图标与示例图 |

## 接口

- `GET /healthz` — 健康检查，返回 `{"status":"ok","model":"paddle-ocr"}`
- `GET /v1/models` — OpenAI 兼容模型列表，模型名 `paddle-ocr`
- `POST /v1/chat/completions` — OpenAI chat-completions 结构；从 messages 的 `image_url` 读取 `data:image/...;base64` 图片，返回识别文本。请求需要 `Authorization: Bearer <任意值>`（只检查前缀）
- `POST /v1/chat/completions/stream` — 返回 501，未实现流式输出

请求示例：

```bash
curl -s http://127.0.0.1:8004/v1/chat/completions \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer local" \
  -d '{
    "model": "paddle-ocr",
    "messages": [{
      "role": "user",
      "content": [
        {"type": "text", "text": "识别图片文字"},
        {"type": "image_url", "image_url": {"url": "data:image/png;base64,<BASE64>"}}
      ]
    }]
  }'
```

## 运行（按当时的方式）

```bash
python -m venv .venv
.venv\Scripts\activate          # Windows
# source .venv/bin/activate     # Linux/macOS

pip install -r requirements.txt
uvicorn app:app --host 127.0.0.1 --port 8004
```

端口由 `uvicorn --port` 决定；旧文档里这个服务用的是 8004，因此不会和 Paddle/RapidOCR 线的 8005/8006/8007 冲突。

## 已知限制

- `requirements.txt` 里的 `rapidocr-onnxruntime>=3.3.0` 是当时的写法，当前 PyPI 上没有这个版本号；直接安装会失败。
- `app.py` 使用 `from rapidocr import RapidOCR`，但按旧版 `(result, elapse)` 的二元组结构解析结果；与当前 `rapidocr` 3.x 的对象式返回不一致。
- `app.py` 的鉴权取的是请求体模型的 `headers`，而不是 FastAPI 的 `Request`，按当前写法 POST 会出错。
- `paddle-ocr.spec` 和 `upload.py` 含当时的本机绝对路径。
- 本分支没有测试；不要把它当作生产实现。

## 分支关系

- 根提交：`0072336`。
- `feat/docker-rapidocr`、`feat/rapidocr-portable` 从该提交继续演进。
- 与 `main` 无共同祖先，不参与合并。
- 维护中的同思路实现：`feat/rapidocr-fastapi`。

---

# English

# FastAPI Service (PaddleOCR / RapidOCR, early snapshot)

> **Status: legacy snapshot.** This is the earliest FastAPI service snapshot and the root commit of `feat/docker-rapidocr` and `feat/rapidocr-portable`. The dependency versions and the RapidOCR return structure changed later, and this branch was not updated for current versions. For new deployments use `feat/rapidocr-fastapi` (RapidOCR + venv, maintained).

## Files

| File | Description |
|---|---|
| `app.py` | FastAPI service (OpenAI-compatible: `/healthz`, `/v1/models`, `/v1/chat/completions`) |
| `ocr.py` | Standalone CLI OCR entrypoint (RapidOCR + ONNX Runtime) |
| `requirements.txt` | Dependency snapshot from that time |
| `paddle-ocr.spec` | PyInstaller build snapshot |
| `upload.py` | Maintainer utility for uploading GitHub releases |
| `paddle-ocr.ico` / `paddle-ocr.jpeg` | Icon and sample image |

## Endpoints

- `GET /healthz` — health check, returns `{"status":"ok","model":"paddle-ocr"}`
- `GET /v1/models` — OpenAI-compatible model list, model name `paddle-ocr`
- `POST /v1/chat/completions` — OpenAI chat-completions shape; reads a `data:image/...;base64` image from a message `image_url` and returns the recognized text. Requires `Authorization: Bearer <anything>` (only the prefix is checked)
- `POST /v1/chat/completions/stream` — returns 501; streaming is not implemented

Request example:

```bash
curl -s http://127.0.0.1:8004/v1/chat/completions \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer local" \
  -d '{
    "model": "paddle-ocr",
    "messages": [{
      "role": "user",
      "content": [
        {"type": "text", "text": "Extract the text"},
        {"type": "image_url", "image_url": {"url": "data:image/png;base64,<BASE64>"}}
      ]
    }]
  }'
```

## Run (as it was used at the time)

```bash
python -m venv .venv
.venv\Scripts\activate          # Windows
# source .venv/bin/activate     # Linux/macOS

pip install -r requirements.txt
uvicorn app:app --host 127.0.0.1 --port 8004
```

The port is chosen by `uvicorn --port`; the old notes used 8004 for this service, so it does not collide with the Paddle/RapidOCR lines on 8005/8006/8007.

## Known limitations

- `requirements.txt` pins `rapidocr-onnxruntime>=3.3.0`, a historical spelling; no such version exists on PyPI today, so a plain install fails.
- `app.py` imports `from rapidocr import RapidOCR` but parses results as the old `(result, elapse)` tuple; current `rapidocr` 3.x returns an object instead.
- `app.py` reads headers from the request-body model rather than FastAPI's `Request`, so POST fails as written with current versions.
- `paddle-ocr.spec` and `upload.py` contain machine-specific absolute paths.
- This branch has no tests and should not be treated as a production implementation.

## Branch lineage

- Root commit: `0072336`.
- `feat/docker-rapidocr` and `feat/rapidocr-portable` continue from this commit.
- No common ancestor with `main`; it does not participate in merges.
- Maintained implementation of the same idea: `feat/rapidocr-fastapi`.
