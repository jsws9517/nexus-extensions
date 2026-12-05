# nexus-extensions

> 中文 | [English](README.md)

Nexus 的本地视觉扩展集合。所有实现都在本机推理，图片不出机器，并统一暴露 OpenAI 兼容接口，供 nexus-coder 或任意 OpenAI 客户端调用。

当前覆盖两条本地视觉路线，可以同时部署：

- **OCR（文字识别）**：PaddleOCR / RapidOCR，快速、确定性强，适合截图取字、票据、表格。
- **视觉理解（Florence-2）**：图像描述、视觉问答，并在问题包含 OCR 意图时路由到文字识别任务。

> 本仓库用分支承载实现：`main` 只放总览和发布物，每个 `feat/*` 分支把项目文件放在仓库根目录，可独立 clone、安装、运行，分支之间不合并。

## 能力与分支

| 能力 | 实现 | 分支 | 形态 | 默认端口 |
| --- | --- | --- | --- | --- |
| OCR | PaddleOCR | `main`（`paddle-ocr.exe`） | Windows 可执行文件 | 8005 |
| OCR | RapidOCR（ONNX） | `feat/rapidocr-portable` | Windows 可执行文件 | 8005 |
| OCR | RapidOCR + FastAPI | `feat/rapidocr-fastapi` | Python venv | 8007 |
| OCR | RapidOCR | `feat/docker-rapidocr` | Docker | 8006 |
| OCR | PaddleOCR/RapidOCR + FastAPI（早期原型） | `feat/fastapi-service` | Python venv | 8004（示例） |
| 视觉理解 + OCR | Florence-2-base（local-vision） | `feat/florence-http` | stdio / HTTP | 无 / 9090 |

端口是该分支 README 的默认值，均可通过参数覆盖。OCR 与视觉理解互不冲突，可以同时跑：例如 OCR 用 8007、Florence-2 用 9090，由 nexus-coder 的 `visionMode` / provider 决定调用哪一个。

## 获取与运行

```bash
# 例：获取视觉理解分支
git clone -b feat/florence-http https://github.com/jsws9517/nexus-extensions.git local-vision
cd local-vision

# 例：获取 OCR 分支
git clone -b feat/rapidocr-fastapi https://github.com/jsws9517/nexus-extensions.git rapidocr
```

已有仓库：

```bash
git fetch origin
git switch feat/florence-http
```

每个分支的依赖、启动参数和 API 细节以该分支根目录的 `README.md` 为准。

## 视觉理解：Florence-2 本地部署（`feat/florence-http`）

### 两种运行时

| 运行时 | 传输 | 模型来源 | 谁启动 | 端口 |
| --- | --- | --- | --- | --- |
| `legacy`（默认） | stdio JSON lines | 用户级 HuggingFace 缓存 | nexus-coder 自动 spawn | 无 |
| `modern` | HTTP | 显式 `LOCAL_VISION_MODEL_DIR` | 用户或守护进程 | 9090 |

### 安装

```powershell
# 全新部署（默认 %USERPROFILE%\.nexus\local-vision，HF 缓存，不占端口）
.\scripts\install-nexus.ps1 -Runtime legacy

# 就地迁移，复用已有 .venv 与 HF 缓存
.\scripts\install-nexus.ps1 -Runtime legacy -Home D:\local-vision

# 现代 HTTP：必须指定完整模型目录
.\scripts\install-nexus.ps1 -Runtime modern -ModelDir D:\local-vision\models\Florence-2-base
```

可选参数：

- `-DryRun` 只打印解析结果和将写入的环境变量，不改动任何东西；
- `-SkipSetup` 跳过依赖安装和模型准备；
- `-Uninstall` 删除 User 级 `LOCAL_VISION_*`（部署文件保留）；
- `-Mirror hf-mirror.com` 使用 HuggingFace 镜像；
- `-PypiMirror <url>` 指定 PyPI 镜像。

安装器会解析 runtime / home，复制部署文件（源目录与目标不同时），创建或复用 `<Home>\.venv`，按需安装依赖，复用或下载 Florence-2，最后写入 User 环境变量。

### 启动与调用

`legacy` 由 nexus-coder 启动，不监听端口，协议是每行一个 JSON：

```json
{"event":"ready","runtime":"legacy","modelLayout":"cache","modelSource":"microsoft/Florence-2-base"}
{"id":1,"image":"<base64>","question":"识别图片里的文字"}
{"id":1,"content":"..."}
```

`modern` 手动启动：

```powershell
.\scripts\start.ps1 -Home D:\local-vision -ModelDir D:\local-vision\models\Florence-2-base -Port 9090
```

```bash
curl http://127.0.0.1:9090/health
curl -X POST http://127.0.0.1:9090/analyze -H "Content-Type: application/json" -d "{\"image\":\"<base64>\",\"question\":\"描述这张图\"}"
curl -X POST http://127.0.0.1:9090/v1/chat/completions -H "Content-Type: application/json" -d "{\"model\":\"florence\",\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"描述这张图\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,<base64>\"}}]}]}"
```

`/analyze` 返回 `{"content": "..."}`；`/v1/chat/completions` 兼容 OpenAI 客户端；`/health` 返回 `runtime`、`modelLayout`、`modelSource`。

### 环境变量

| 变量 | 说明 |
| --- | --- |
| `LOCAL_VISION_RUNTIME` | `legacy`（默认）或 `modern` |
| `LOCAL_VISION_HOME` | 部署根目录，默认 `%USERPROFILE%\.nexus\local-vision` |
| `LOCAL_VISION_PYTHON` | venv 解释器 |
| `LOCAL_VISION_MODEL_DIR` | `modern` 的完整 Florence-2 目录 |
| `LOCAL_VISION_STDIO` / `LOCAL_VISION_SERVER` | 入口覆盖 |

旧的 `LLMA_VISION_PYTHON` / `LLMA_VISION_SERVER` 在 `legacy` 下仍读取一个版本并打印弃用提示；`modern` 完全不使用它们。

### 模型来源

- `legacy`：`microsoft/Florence-2-base` 的用户级 HF 缓存，离线可加载。
- `modern`：显式目录（默认 `<Home>\models\Florence-2-base`）。准备顺序为“目录已完整 → HF 缓存复制 → `--reuse` 目录 → 联网下载”，不会回退到缓存路径。

## OCR 本地部署

OCR 分支都提供 OpenAI 兼容接口（`/v1/chat/completions`、`/v1/models`、`/healthz`；FastAPI 分支另有 `/v1/ocr`）：

```bash
# RapidOCR + FastAPI（venv 直跑，默认 8007）
git clone -b feat/rapidocr-fastapi https://github.com/jsws9517/nexus-extensions.git rapidocr
cd rapidocr
python -m venv .venv
.venv\Scripts\activate
pip install -r requirements.txt -i https://mirrors.aliyun.com/pypi/simple/
python ocr_service.py --port 8007
```

```bash
curl http://127.0.0.1:8007/healthz
```

其他形态：

- `feat/rapidocr-portable` / `main`：独立 exe，免 Python 环境；
- `feat/docker-rapidocr`：Docker 部署；
- `feat/fastapi-service`：早期 PaddleOCR/RapidOCR + FastAPI 原型，建议改用 `feat/rapidocr-fastapi`。

## 与 nexus-coder 集成

```bash
nexus config media vision mode set local-only
nexus config media vision list
```

`setup-vision.ps1` 会转发到 local-vision 的安装器：`legacy` 下 nexus-coder 直接 spawn stdio 子进程；`modern` 下只探测 `/health` 并接管，不负责启动或停止服务。安装或切换运行时后需要重启终端和 nexus-coder。

## 分支约定

- `main`：总览、发布物（如 `paddle-ocr.exe`），不放某一实现的源码；
- `feat/*`：一个分支一套实现，根目录即项目根，自带 README；
- 分支之间不合并，按需单独 clone。
