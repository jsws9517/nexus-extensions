# RapidOCR FastAPI — 本地 venv 版 (OpenAI 兼容 CPU OCR)

参照 `docker/rapidocr` 的服务端逻辑, 拆到本地 `python venv` 直接跑, **不依赖 Docker**。
引擎 `rapidocr-onnxruntime` (ONNX Runtime CPU), 默认 ONNX 模型随包内置 (~15MB), **离线不联网下载**。

## 文件

| 文件 | 说明 |
|---|---|
| `ocr_service.py` | FastAPI 服务 (OpenAI 兼容: `/v1/chat/completions` `/v1/ocr` `/v1/models` `/healthz`) |
| `requirements.txt` | 最小依赖 (5 个, 转交传递) |

## 端点 (OpenAI 兼容)

- `POST /v1/chat/completions` — messages 里放 `data:image` 的 `image_url`, 返回识别文本
  - **多路径兼容**: 同时注册 `/v1/chat/completions`、`/chat/completions`、`/v1/chat/completions/chat/completions`，无论客户端 baseUrl 写到哪一层都不会 404
  - **模型名兼容**: 传 `rapidocr` 或 `rapidocr-lite` 均可（`MODEL_ALIASES`）
- `POST /v1/ocr` — 直接传图片路径 (本地开发用, 单字段 `{"image_path": "..."}`)
- `GET /v1/models` — OpenAI 兼容 model 列表
- `GET /healthz` — 健康检查

## 快速开始

```bash
# 1. 在仓库根目录建最小 venv (已建好可跳过)
python -m venv .venv
.venv\Scripts\activate        # Windows
# source .venv/bin/activate   # Linux/macOS

# 2. 装最小依赖 (走国内源加速)
pip install -r requirements.txt -i https://mirrors.aliyun.com/pypi/simple/

# 3. 启动 (默认端口 8007, 避开 Docker 版 8006 / Paddle 版 8005)
python ocr_service.py --port 8007
# 可选: 启动时预热引擎, 避免首请求承担 2-5s 冷启动
python ocr_service.py --port 8007 --prewarm
```

> **跨版本说明**: 服务端用默认 `RapidOCR()` 构造 (不传 `det_use_cpu`/`verbose` 等版本相关 kwarg)。
> 因为 `rapidocr-onnxruntime` 1.2.x 与 1.4.x 的构造参数不一致 — 1.2.3 要求任何 override 必含
> `model_path` 键, 传 `det_use_cpu`/`det_score_threshold` 等会触发 `KeyError: 'model_path'`。
> 默认构造两版都走内置 ONNX 模型 + CPU + 合理阈值, 一份代码 1.2.x / 1.4.x 都能跑;
> `requirements.txt` 仍钉 `1.4.4`(行为稳定), 老环境降到 `1.2.3` 也无需改代码。

## 测试

```bash
# healthz
curl http://127.0.0.1:8007/healthz

# OpenAI 兼容 OCR (把本地图片转 base64 data URI)
B64=$(base64 -w 0 /path/to/test.jpg)   # Linux
# B64=$(certutil -encodehex ... )      # Windows 另法
curl -s -X POST http://127.0.0.1:8007/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d "{\"model\":\"rapidocr-lite\",\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/jpeg;base64,$B64\"}}]}]}"
```

## 与 Docker 版差异

- **无 Docker**: 直接本地 venv 跑, 适合开发调试 / 单机部署
- **opencv**: 用 `opencv-python` (非 headless, Windows 直接能用), 不需要 Docker 版那套 headless 强制替换
- **端口**: 默认 8007 (Docker 版 8006 / Paddle 版 8005 / 旧 app.py 8004), 可 `--port` 自定义
- **OpenAI 客户端 baseUrl 兼容**: 服务端同时注册 `/v1/chat/completions` 与裸 `/chat/completions` 与双路径，baseUrl 写 `.../v1` 或 `.../v1/chat/completions` 均可；模型名 `rapidocr` / `rapidocr-lite` 都收
- **依赖更少**: 去掉 `python-multipart` / 显式 `shapely` (转交传递依赖)
