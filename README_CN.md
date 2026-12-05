# nexus-extensions

> 中文 | [English](README.md)

Nexus 的**所有插件与三方 feat 支持**统一在此发布。所有扩展按分支分发：`main` 只放目录和发布物，每个扩展独占一条独立分支。

- **Nexus 插件** — `plugin/<name>`：原生 tool、skill、automation 包，安装到 `~/.nexus/native/plugins/<name>`，用 `nexus plugin new` 生成。
- **三方 feat 支持** — `feat/<name>`：OCR、视觉理解、本地服务、Windows 可执行文件、Docker 镜像等 Nexus 集成的三方运行时。

每个分支都是自包含的：分支根目录就是包根目录，自带 `README.md`，可以单独 clone、安装、运行，不依赖其他分支。分支之间不合并。

## 目录

[`registry.json`](registry.json) 是机器可读的权威索引。已发布的三方 feat 支持：

| 扩展 | 类型 | 能力 | 分支 | 形态 | 默认端口 | 状态 |
| --- | --- | --- | --- | --- | --- | --- |
| PaddleOCR | feature | OCR | `main`（`paddle-ocr.exe`） | Windows 可执行文件 | 8005 | stable |
| RapidOCR（ONNX） | feature | OCR | `feat/rapidocr-portable` | Windows 可执行文件 | 8005 | stable |
| RapidOCR + FastAPI | feature | OCR | `feat/rapidocr-fastapi` | Python venv | 8007 | stable |
| RapidOCR | feature | OCR | `feat/docker-rapidocr` | Docker | 8006 | stable |
| PaddleOCR/RapidOCR + FastAPI | feature | OCR | `feat/fastapi-service` | Python venv | 8004（示例） | prototype |
| Florence-2-base（local-vision） | feature | 视觉理解（图像描述 + 视觉问答） | `feat/florence-http` | stdio / HTTP | 无 / 9090 | stable |

目前还没有 `plugin/*` 分支，这是下一个要补上的位置。

「能力」列是权威口径：OCR 分支提供独立的 OCR 接口，而 `feat/florence-http` 只有视觉理解能力（图像描述 / 视觉问答），**不是** OCR 分支——它不附带独立的 OCR 服务或 OCR 接口。

端口是该分支 README 的默认值，均可通过参数覆盖。OCR 与视觉理解互不冲突，可以同时跑：例如 OCR 用 8007、Florence-2 用 9090，由 nexus-coder 的 `visionMode` / provider 决定调用哪一个。

## 发布

所有新插件与三方 feat 支持都通过本仓库发布：

```powershell
# 插件：tool / skill / automation 包
pwsh .\scripts\publish.ps1 -Name my-tool -Kind plugin -Source D:\build\my-tool `
  -Type tool -Summary "Short description" -SummaryZh "简短说明"

# 三方 feat 支持：service / executable / Docker / library
pwsh .\scripts\publish.ps1 -Name my-service -Kind feature -Source D:\build\my-service `
  -Type service -Ports 8010 -Summary "Short description" -SummaryZh "简短说明"
```

脚本会新建或更新 `plugin/<name>` / `feat/<name>` 分支，镜像包内容并排除常见构建产物，为二进制追加 LFS 规则，缺失时生成 `extension.json`，最后推送。发布完成后，把脚本打印的条目加入 `main` 的 `registry.json`。完整规则、包结构和字段说明见 [docs/PUBLISHING_CN.md](docs/PUBLISHING_CN.md)。

重新发布已有分支用 `-Update`；不加时脚本拒绝覆盖。用 `-DryRun` 预览，用 `-NoPush` 只保留本地分支。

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

## 参考 feat：本地视觉（Florence-2）

这是最早发布的能力线，也是 `feat/*` 分支形态的参考样板。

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

## 本地 OCR 部署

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

- `main`：总览、[`registry.json`](registry.json)、发布物（如 `paddle-ocr.exe`），不放某一实现的源码；
- `plugin/<name>`：一个 Nexus 插件包，根目录即项目根，自带 `README.md` 与 `extension.json`；
- `feat/<name>`：一套三方 feat 实现，根目录即项目根，自带 `README.md` 与 `extension.json`；
- 分支之间不合并，按需单独 clone。

发布规则与完整包结构：[docs/PUBLISHING_CN.md](docs/PUBLISHING_CN.md) · [English](docs/PUBLISHING.md)。
