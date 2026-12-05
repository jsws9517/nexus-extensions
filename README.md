# PaddleOCR Standalone — Docker 容器版

> [English](#english) | 中文

基于 **RapidOCR (ONNX)** 的独立 OCR 容器，**不依赖 PaddlePaddle 框架**（纯 ONNX Runtime 推理）。
内置 PaddleOCR 模型，随依赖包自动命中，**离线可用、不联网下载**。

> 本 README 只讲 **Docker 部署线**。详细接口说明、调用示例与故障排查见 [`docker/rapidocr/README.md`](docker/rapidocr/README.md)。

## 镜像与编排

- 镜像构建：`docker/rapidocr/Dockerfile`
- 编排：`docker/rapidocr/docker-compose.yml`（默认端口 **8006**，含健康检查）
- 启动脚本：`entrypoint-rapidocr.sh`（`RAPID_PORT` / `RAPID_HOST` 自适应）
- 构建上下文忽略：根目录 `.dockerignore`
- 线专用依赖：`requirements-rapidocr-docker.txt`（锁定 `onnxruntime` + `rapidocr`）

## 快速开始

```bash
# 项目根执行（build context = 项目根，.dockerignore 生效）
docker compose -f docker/rapidocr/docker-compose.yml up -d --build

# 仅重建镜像（app 代码 / Dockerfile 改了才需要；只改端口等编排用 up -d 即可）
docker compose -f docker/rapidocr/docker-compose.yml build

# 自定义端口
RAPID_PORT=9001 docker compose -f docker/rapidocr/docker-compose.yml up -d
```

### build 时的环境变量说明

> **`COMPOSE_DOCKER_CLI_BUILD=1 DOCKER_BUILDKIT=0` 不是必需的。**
> 默认 compose v2 的 build 已走 BuildKit，正常情况直接 `... up -d --build` / `... build` 即可。
> **仅当 `docker compose build` 报版本不兼容（如 `BuildKit is required`、`no such constraint` 之类）**，再前置这两个变量走旧 CLI 构建器：
>
> ```bash
> COMPOSE_DOCKER_CLI_BUILD=1 DOCKER_BUILDKIT=0 \
>   docker compose -f docker/rapidocr/docker-compose.yml build
> ```

### build 时的 mirror（pip 源）参数

Dockerfile 里 pip 安装已**默认走阿里云镜像源**（`-i https://mirrors.aliyun.com/pypi/simple/`，写死在 `Dockerfile` 的 `RUN pip install` 里，build 时自动生效，**不需要额外传参**）。

- **默认就够用**：国内网络 build 速度由阿里云源保证，直接 `build` 即可。
- **想换源 / 临时切官方源**：改 `Dockerfile` 里 `pip install` 那行的 `-i` 地址后重新 build；或给 build 显式注入 `--build-arg PIP_INDEX_URL=...`（需 `Dockerfile` 对应声明 `ARG PIP_INDEX_URL`，当前未声明，改 Dockerfile 即可）。
- **传 `--build-arg` 注意**：`--build-arg` 是给 `docker build` 用的；走 compose 时用 `build.args`（见 `docker-compose.yml` 的 `build` 段），CLI 形式 `docker build --build-arg K=V` 需手动 build 镜像 tag。

## 运行状态测试样例（真实 OCR 闭环验证）

build 成功 + 容器 `up` + `healthz` OK 之后，**真实推理端到端验证**用下面这条（大图 base64 走文件喂，避开 shell ARG_MAX）：

```bash
# 1. 确认容器 healthy + 探活
curl http://127.0.0.1:8006/healthz
# 期望: {"status":"ok","model":"rapidocr-lite",...,"engine":"RapidOCR",...}

# 2. 真实 OCR（图放 /sf_linux/test.jpg；B64 走 heredoc 写进临时 JSON，再 -d @file，不超 ARG_MAX）
cd /sf_linux
B64=$(base64 -w0 test.jpg)   # 注意: 是 $(base64 ...), 不要打成 $9base64 (手抖坑)
cat > /tmp/ocr_req.json <<EOF
{"model":"rapidocr-lite","messages":[{"role":"user","content":[{"type":"image_url","image_url":{"url":"data:image/jpeg;base64,${B64}"}},{"type":"text","text":"识别图中文字"}]}]}
EOF
curl -s -X POST http://127.0.0.1:8006/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d @/tmp/ocr_req.json
```

**期望返回**（真实 OCR 识别结果，非 500、非空）：

```json
{
  "choices":[{"index":0,"message":{"role":"assistant",
    "content":"8:30\n详情\n公司名称\nCompany\n...\n端午物资兑换链接"},
    "finish_reason":"stop"}],
  "metadata":{"engine":"RapidOCR","mode":"CPU","processing_time_ms":3147,"texts_count":21}
}
```

`choices[0].message.content` 有识别文字串 + `finish_reason` 为 `stop` = **全链路通了**（build → 起容器 → healthz OK → 真实 ONNX 推理 + 结果解析）。

## 踩坑排障（本线实际踩过的 4 个坑）

| 症状 | 根因 | 修复 |
|---|---|---|
| 容器 `Restarting`，日志 `ImportError: libGL.so.1 not found` / `cv2` import 崩 | `opencv-python-headless` 与系统 cv2 残留 / 非 headless .so 混装 | `force-reinstall opencv-python-headless` + 删残留 + 构建期自检（commit `922fd5e`） |
| build 极慢 / `pip install` 卡住 | 走官方 PyPI，国内网络慢 | `pip` 切阿里云源（`-i mirrors.aliyun.com`，已写死在 Dockerfile，commit `8618251`） |
| `curl -d "..."` 报 `参数列表过长` (ARG_MAX) | 大图 base64 塞进 curl argv，超 `ARG_MAX`(~2MB) | 先写临时 JSON 文件，再 `curl -d @file`（走文件不走 argv） |
| `/v1/chat/completions` 返回 `Internal Server Error`，日志 `ValueError: too many values to unpack (expected 2)` | RapidOCR 2.x 返回 3 元组 `[box, text, conf]`，旧代码按 2 元组解包 | 版本兼容解包（commit `7495365`） |

**通用排障口诀**：
1. 容器反复 `Restarting` → `sudo docker logs rapidocr-mobile 2>&1 | tail -40`，看最后一行 traceback（区分是 import 崩还是推理崩）。
2. `healthz` 绿但 `/v1/...` 500 → **health 只探活、不跑推理**，500 一定是推理路径崩，看日志 `File "...app_rapidocr.py", line N` 那行。
3. 请求体可疑 → `head -c 80 /tmp/ocr_req.json` 看 `base64,` 后面是不是空的（B64 没展开 = 路径错 / `base64` 没跑成，不是容器 500 的锅）。
4. `B64=$(base64 -w0 ...)` 手抖打成 `B64=$9base64` 会报 `-w0: 未找到命令`——确认是 `$(base64 ...)` 不是 `$9base64`。

## 接口（OpenAI 兼容）

| 方法 | 路径 | 说明 |
|---|---|---|
| GET | `/healthz` | 健康检查 |
| GET | `/v1/models` | 列出模型（`paddle-ocr`） |
| POST | `/v1/chat/completions` | OpenAI 协议：messages 内嵌 base64 `image_url`（需 Bearer key） |

调用示例（图片走 base64 data-URI）：

```bash
curl -s http://127.0.0.1:8006/v1/chat/completions \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer ***" \
  -d '{
    "model": "paddle-ocr",
    "messages": [
      {"role": "user",
       "content": [
         {"type": "text", "text": "识别图片文字"},
         {"type": "image_url",
          "image_url": {"url": "data:image/png;base64,<BASE64>"}}
       ]}
    ]
  }'
```

## 目录结构（docker 线）

```
.
├── app.py                            # FastAPI 入口（OpenAI 兼容协议）
├── app_rapidocr.py                   # 同上（RapidOCR ONNX 版，docker/exe 共用）
├── ocr.py                            # 纯 OCR 函数（无 Web 层，可被其他脚本 import）
├── upload.py                         # 文件上传辅助
├── entrypoint-rapidocr.sh            # Docker 容器启动脚本
├── requirements.txt                  # Web 栈依赖
├── requirements-rapidocr-docker.txt  # Docker 线专用依赖
├── .dockerignore                     # Docker 构建上下文忽略
└── docker/rapidocr/
    ├── Dockerfile                    # RapidOCR ONNX 镜像构建
    ├── docker-compose.yml            # 编排（默认 8006 + 健康检查）
    └── README.md                     # 详细部署文档
```
---

# English

# PaddleOCR Standalone — Docker container

A standalone OCR container built on **RapidOCR (ONNX)**. It does **not** depend on the PaddlePaddle framework (pure ONNX Runtime inference).
The PaddleOCR models are bundled and resolved from the dependency package — **offline-ready, no network download at runtime**.

> This README covers the **Docker deployment line only**. For detailed API docs, request examples and troubleshooting, see [`docker/rapidocr/README.md`](docker/rapidocr/README.md).

## Image and compose

- Image build: `docker/rapidocr/Dockerfile`
- Compose: `docker/rapidocr/docker-compose.yml` (default port **8006**, with a health check)
- Entrypoint: `entrypoint-rapidocr.sh` (adapts to `RAPID_PORT` / `RAPID_HOST`)
- Build-context ignore file: `.dockerignore` at the repository root
- Docker-only dependencies: `requirements-rapidocr-docker.txt` (pins `onnxruntime` + `rapidocr`)

## Quick start

```bash
# Run from the repository root (build context = repo root, .dockerignore applies)
docker compose -f docker/rapidocr/docker-compose.yml up -d --build

# Rebuild the image only (needed when app code / Dockerfile changes; for port-only edits use up -d)
docker compose -f docker/rapidocr/docker-compose.yml build

# Custom port
RAPID_PORT=9001 docker compose -f docker/rapidocr/docker-compose.yml up -d
```

### Build-time environment variables

> **`COMPOSE_DOCKER_CLI_BUILD=1 DOCKER_BUILDKIT=0` are not required.**
> Compose v2 builds with BuildKit by default; normally `... up -d --build` / `... build` is enough.
> **Only if `docker compose build` reports version incompatibilities (e.g. `BuildKit is required`, `no such constraint`)**, prepend those two variables to use the legacy CLI builder:
>
> ```bash
> COMPOSE_DOCKER_CLI_BUILD=1 DOCKER_BUILDKIT=0 \
>   docker compose -f docker/rapidocr/docker-compose.yml build
> ```

### Build-time mirror (pip index)

The pip install inside the Dockerfile **defaults to the Aliyun mirror** (`-i https://mirrors.aliyun.com/pypi/simple/`, hard-coded in the `RUN pip install` line, effective automatically at build time — **no extra arguments needed**).

- **Defaults are enough**: on networks in China the Aliyun mirror guarantees build speed; just run `build`.
- **To switch mirrors / temporarily use the official index**: change the `-i` URL on the `pip install` line in the Dockerfile and rebuild; or inject `--build-arg PIP_INDEX_URL=...` explicitly (the Dockerfile must declare `ARG PIP_INDEX_URL`, which it currently does not — add it first).
- **Note on `--build-arg`**: `--build-arg` is for `docker build`; with compose use `build.args` (see the `build` section of `docker-compose.yml`). The CLI form `docker build --build-arg K=V` requires building the image tag manually.

## Runtime test sample (real OCR round trip)

After a successful build, `up`, and a green `healthz`, verify real inference end to end with the following (write the base64 of a large image to a file to stay under shell ARG_MAX):

```bash
# 1. Confirm the container is healthy and probe liveness
curl http://127.0.0.1:8006/healthz
# Expected: {"status":"ok","model":"rapidocr-lite",...,"engine":"RapidOCR",...}

# 2. Real OCR (image at /sf_linux/test.jpg; write B64 into a temp JSON file via heredoc, then use -d @file to stay under ARG_MAX)
cd /sf_linux
B64=$(base64 -w0 test.jpg)   # note: $(base64 ...), not $9base64
cat > /tmp/ocr_req.json <<EOF
{"model":"rapidocr-lite","messages":[{"role":"user","content":[{"type":"image_url","image_url":{"url":"data:image/jpeg;base64,${B64}"}},{"type":"text","text":"识别图中文字"}]}]}
EOF
curl -s -X POST http://127.0.0.1:8006/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d @/tmp/ocr_req.json
```

**Expected response** (real OCR output, not a 500, not empty):

```json
{
  "choices":[{"index":0,"message":{"role":"assistant",
    "content":"8:30\n详情\n公司名称\nCompany\n...\n端午物资兑换链接"},
    "finish_reason":"stop"}],
  "metadata":{"engine":"RapidOCR","mode":"CPU","processing_time_ms":3147,"texts_count":21}
}
```

If `choices[0].message.content` contains recognized text and `finish_reason` is `stop`, **the whole chain works** (build → container → healthz OK → real ONNX inference + response parsing).

## Troubleshooting (four pitfalls actually hit on this line)

| Symptom | Root cause | Fix |
|---|---|---|
| Container keeps `Restarting`, log shows `ImportError: libGL.so.1 not found` / `cv2` import crash | `opencv-python-headless` collides with system cv2 leftovers / non-headless `.so` files | `force-reinstall opencv-python-headless` + remove leftovers + build-time self-check (commit `922fd5e`) |
| Build is extremely slow / `pip install` hangs | Official PyPI is slow on networks in China | Point pip at the Aliyun mirror (`-i mirrors.aliyun.com`, hard-coded in the Dockerfile, commit `8618251`) |
| `curl -d "..."` fails with "argument list too long" (ARG_MAX) | Large base64 payload in curl argv exceeds `ARG_MAX` (~2 MB) | Write a temp JSON file first, then `curl -d @file` (file instead of argv) |
| `/v1/chat/completions` returns `Internal Server Error`, log shows `ValueError: too many values to unpack (expected 2)` | RapidOCR 2.x returns a 3-tuple `[box, text, conf]`; old code unpacked 2 | Version-tolerant unpacking (commit `7495365`) |

**General troubleshooting checklist**:

1. Container repeatedly `Restarting` → `sudo docker logs rapidocr-mobile 2>&1 | tail -40` and read the last traceback line (distinguish an import crash from an inference crash).
2. `healthz` is green but `/v1/...` returns 500 → **health only checks liveness, it does not run inference**, so a 500 is always an inference-path crash; look at the `File "...app_rapidocr.py", line N` line in the log.
3. Suspicious request body → `head -c 80 /tmp/ocr_req.json` and check whether the text after `base64,` is empty (an unexpanded B64 means a wrong path / `base64` did not run; it is not the container's 500).
4. Typing `B64=$9base64` instead of `B64=$(base64 -w0 ...)` produces `-w0: command not found` — make sure it is `$(base64 ...)`, not `$9base64`.

## API (OpenAI-compatible)

| Method | Path | Description |
|---|---|---|
| GET | `/healthz` | Health check |
| GET | `/v1/models` | List models (`paddle-ocr`) |
| POST | `/v1/chat/completions` | OpenAI protocol: base64 `image_url` inside messages (Bearer key required) |

Request example (image as a base64 data URI):

```bash
curl -s http://127.0.0.1:8006/v1/chat/completions \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer ***" \
  -d '{
    "model": "paddle-ocr",
    "messages": [
      {"role": "user",
       "content": [
         {"type": "text", "text": "识别图片文字"},
         {"type": "image_url",
          "image_url": {"url": "data:image/png;base64,<BASE64>"}}
       ]
      }
    ]
  }'
```

## Layout (Docker line)

```
.
├── app.py                            # FastAPI entrypoint (OpenAI-compatible protocol)
├── app_rapidocr.py                   # Same as above (RapidOCR ONNX version, shared by docker/exe)
├── ocr.py                            # Pure OCR functions (no web layer; importable from other scripts)
├── upload.py                         # Upload helper
├── entrypoint-rapidocr.sh            # Docker container entrypoint
├── requirements.txt                  # Web stack dependencies
├── requirements-rapidocr-docker.txt  # Docker-only dependencies
├── .dockerignore                     # Docker build-context ignore list
└── docker/rapidocr/
    ├── Dockerfile                    # RapidOCR ONNX image build
    ├── docker-compose.yml            # Compose (default 8006 + health check)
    └── README.md                     # Detailed deployment guide
```
