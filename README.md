# 本地视觉（Florence-2）

> 中文 | [English](#english)

[`microsoft/Florence-2-base`](https://huggingface.co/microsoft/Florence-2-base) 的独立本地部署，提供两种可切换的运行时：

| 运行时 | 传输 | 模型来源 | 进程归属 |
|---|---|---|---|
| `legacy`（默认） | stdio JSON lines | 用户级 HuggingFace 缓存 | nexus-coder（或任意父进程） |
| `modern` | HTTP `/health` + `/v1/chat/completions` | `LOCAL_VISION_MODEL_DIR`（必填） | 用户 / 守护进程；客户端只接管 |

两种传输共用同一份 `src/local_vision_core.py`，因此 OCR 路由和生成参数不会出现偏差。

## 目录结构

```text
src/local_vision_core.py     模型加载、缓存/布局校验、推理、OCR 路由
src/local_vision_stdio.py    legacy：标准输入输出上的 JSON lines
src/local_vision_server.py   modern：标准库 HTTP 服务
src/model_store.py           运行时与部署/模型路径解析
scripts/setup.ps1 / setup.sh venv、依赖、模型准备（Windows / Linux）
scripts/fetch_model.py       legacy 缓存或 modern 项目快照
scripts/start.ps1 / .bat    modern HTTP 启动脚本（Windows）
scripts/start.sh             modern HTTP 启动脚本（Linux）
scripts/install-nexus.ps1    部署、选择目录、持久化环境变量、交互对话框（Windows）
scripts/install-nexus.sh     部署、持久化环境变量文件、终端交互（Linux）
tests/                       布局、stdio 分帧、HTTP 冒烟测试
requirements.txt             锁定且验证过的版本
```

## 运行时选择

```text
LOCAL_VISION_RUNTIME=legacy   # 默认
LOCAL_VISION_RUNTIME=modern
```

优先级：命令行（`--runtime`）> 环境变量 > `legacy`。无法识别的值会按 `legacy` 处理并给出警告。

`legacy` 有意保留为兼容路径：沿用原来的 stdio 传输和 HF 缓存存储。`modern` 是自包含路径：显式模型目录、用户自行管理的服务、没有隐式回退。

## 部署根目录

`LOCAL_VISION_HOME` 是部署根目录。它**不**由脚本所在位置推导，也不等同于 `~/.nexus`。

```text
默认：%USERPROFILE%\.nexus\local-vision
覆盖：-Home <dir> 或 LOCAL_VISION_HOME
```

放在 `~/.nexus/scripts` 里的 ps1 必须依赖 `LOCAL_VISION_HOME` 或显式的 `-Home`，绝不会悄悄把 `~/.nexus` 当成部署根目录。

根目录的解析顺序：

```text
CLI -Home
  > LOCAL_VISION_HOME
  > LLMA_VISION_SERVER / LLMA_VISION_PYTHON（只读迁移；警告）
  > %USERPROFILE%\.nexus\local-vision
```

Legacy 的启动配置不再是一对环境变量：

```text
python = <HOME>\.venv\Scripts\python.exe
stdio  = <HOME>\src\local_vision_stdio.py
server = <HOME>\src\local_vision_server.py
```

覆盖项：`LOCAL_VISION_PYTHON`、`LOCAL_VISION_STDIO`、`LOCAL_VISION_SERVER`。
`LLMA_VISION_PYTHON` / `LLMA_VISION_SERVER` 在 `legacy` 下仍会读取一个版本并打印弃用提示；`modern` 完全忽略它们。

## Legacy 运行时（stdio）

`legacy` 不占用端口。父进程（nexus-coder）启动 venv Python，并每行收发一个 JSON 对象：

```json
// stdin
{"id": "1", "image": "<base64>", "question": "Extract the text"}
// stdout
{"event": "ready", "runtime": "legacy", "modelLayout": "cache", "modelSource": "microsoft/Florence-2-base"}
{"id": "1", "content": "..."}
{"id": "1", "error": "...", "traceback": "..."}
```

诊断信息写入 stderr，以保持 stdout 可解析。helper 在启动时加载一次模型；父进程决定何时启动、何时释放。能力与 HTTP 服务一致：文本提取类问题路由到 `<OCR>`，默认 `max_new_tokens=512`。

```powershell
# 调试运行（通常由父进程管理该进程）
& .\.venv\Scripts\python.exe .\src\local_vision_stdio.py --runtime legacy
```

## Modern 运行时（HTTP）

modern 服务必须由用户或守护进程启动，客户端从不主动 spawn。

```powershell
$env:LOCAL_VISION_MODEL_DIR = 'D:\local-vision\models\Florence-2-base'
.\scripts\start.ps1 -Home D:\local-vision -Port 9090
```

modern 模式必须提供 `-ModelDir`（或 `LOCAL_VISION_MODEL_DIR`），没有隐式缓存回退。一旦安装器持久化了 `LOCAL_VISION_HOME`，`-Home` 可以省略。

### `GET /health`

```json
200 {
  "status": "ready",
  "model": "microsoft/Florence-2-base",
  "runtime": "modern",
  "modelLayout": "project",
  "modelSource": "D:\\local-vision\\models\\Florence-2-base"
}
503 {"status": "loading", "...": "..."}
503 {"status": "failed", "error": "...", "...": "..."}
```

端口在模型加载完成前就已绑定，因此守护进程可以轮询 `/health`。CPU 冷启动通常需要 15-25 秒。

### `GET /v1/models`

OpenAI 风格的模型列表（`id: "florence"`）。

### `POST /v1/chat/completions`

OpenAI chat-completions 结构。第一个 `image_url` 部分用于分析；拼接后的 `text` 部分作为问题。

```json
{
  "model": "florence",
  "max_tokens": 512,
  "messages": [{
    "role": "user",
    "content": [
      {"type": "image_url", "image_url": {"url": "data:image/png;base64,..."}},
      {"type": "text", "text": "Extract the text"}
    ]
  }]
}
```

### `POST /analyze`

紧凑形式：

```json
{"image": "<base64 或 data: URI>", "question": "Describe this image"}
```

```json
{"content": "..."}
```

问题路由：文本提取提示（`ocr`、`text`、`extract`、`文字`、`识别` 等）选择 `<OCR>`；其他情况使用 `<DETAILED_CAPTION>`。

## 安装

```powershell
# 在默认用户级根目录做全新部署
.\scripts\install-nexus.ps1 -Runtime legacy

# modern 部署，显式指定模型目录
.\scripts\install-nexus.ps1 -Runtime modern -ModelDir D:\local-vision\models\Florence-2-base

# 已有 checkout：不复制文件，也不重装依赖
.\scripts\install-nexus.ps1 -Runtime legacy -Home D:\local-vision -SkipSetup

# 预览解析出的 runtime/home/入口，不做任何改动
.\scripts\install-nexus.ps1 -Runtime legacy -Home D:\local-vision -DryRun

# 移除 User 级接线（部署文件保留）
.\scripts\install-nexus.ps1 -Uninstall
```

如果要在不重新下载任何东西的前提下迁移已有 checkout，用 `-Home <checkout>` 就地安装：

```powershell
.\scripts\install-nexus.ps1 -Runtime legacy -Home D:\local-vision
```

这样会复用 `<checkout>\.venv` 和已有的 HF 缓存（modern 则复用 checkout 的 `models\Florence-2-base`），并重写持久化的环境变量。

安装器会：

1. 解析运行时和部署根目录；
2. 目标与 checkout 不同时复制源文件（排除 `.git`、`.venv`、`models`、`__pycache__`）；
3. 创建/复用 venv 并安装依赖；
4. 准备模型（legacy 用 HF 缓存，modern 用项目快照）；
5. 校验 stdio/server 入口和 Python 解释器；
6. 缺少交互式路径时打开文件夹/文件选择框，取消时中止且不写入部分状态；
7. 持久化 User 级 `LOCAL_VISION_*`，并在 modern 下移除 `LLMA_VISION_*`。

`-NonInteractive`（或非交互式宿主）从不打开对话框，而是直接失败并给出应执行的确切命令。`-DryRun` 会打印解析出的 runtime/home/入口/python/模型来源、每个值的来源（命令行、环境变量、legacy 迁移或默认值）、将要写入或移除的 User 级变量，以及进程归属，然后直接退出，不复制文件也不修改环境。

## Linux 部署（sh）

Linux 使用对应的 sh 脚本。没有用户级注册表，持久化配置写入 `~/.nexus/local-vision.env`，并由 `~/.profile`、`~/.bashrc` 源码加载：

```bash
# 在默认用户级根目录做全新部署
./scripts/install-nexus.sh -runtime legacy

# modern 部署，显式指定模型目录
./scripts/install-nexus.sh -runtime modern -model-dir /opt/local-vision/models/Florence-2-base

# 已有 checkout：不复制文件，也不重装依赖
./scripts/install-nexus.sh -runtime legacy -home /opt/local-vision -skip-setup

# 预览解析出的 runtime/home/入口，不做任何改动
./scripts/install-nexus.sh -runtime legacy -home /opt/local-vision -dry-run

# 移除持久化的环境变量接线（部署文件保留）
./scripts/install-nexus.sh -uninstall
```

语义与 `install-nexus.ps1` 一致：复制源文件（排除 `.git`、`.venv`、`models`、`__pycache__`）、
创建/复用 `<home>/.venv`、安装依赖、准备模型（modern 默认软链到 HF 缓存，`-no-link` 改为复制）、
校验入口与解释器。缺失项只在有 TTY 时终端交互询问；`-non-interactive` 或无 TTY 时直接失败并给出应执行的确切命令。
安装后重启 shell（或 `. ~/.profile`）生效。

启动 modern 服务：

```bash
./scripts/start.sh -home /opt/local-vision -model-dir /opt/local-vision/models/Florence-2-base -port 9090
```

## 模型存储与迁移

Legacy：

```text
用户级 HuggingFace 缓存（例如 %USERPROFILE%\.cache\huggingface）
```

Modern：

```text
<LOCAL_VISION_MODEL_DIR>/
  config.json
  model.safetensors
  preprocessor_config.json
  processing_florence2.py
  modeling_florence2.py
  tokenizer.json
  tokenizer_config.json
```

`fetch_model.py --runtime modern` 按以下顺序复用：

1. 目标目录（如果已完整）；
2. 另一个完整快照（checkout 的 `models/Florence-2-base`，或 `--reuse <dir>`）；
3. HF 缓存（不联网复制）；
4. 只有以上都不可用时才下载。

```powershell
python scripts\fetch_model.py --runtime modern --dest D:\models\florence
python scripts\fetch_model.py --runtime modern --dest D:\models\florence --from-cache
python scripts\fetch_model.py --runtime legacy
```

切换运行时不会移动或删除权重。legacy 继续使用 HF 缓存；modern 继续使用自己的目录。回滚只需重新选择 `legacy`。

## 在 nexus-coder 中使用

在 `~/.nexus/config.json` 中添加一个 **localhost** 视觉 provider；该条目声明了能力：

```json
{
  "visionMode": "local-first",
  "activeVisionProvider": "local-vision",
  "visionProviders": {
    "local-vision": {
      "apiKey": "local",
      "baseUrl": "http://127.0.0.1:9090/v1/chat/completions",
      "model": "florence"
    }
  }
}
```

| 运行时 | nexus-coder 行为 |
|---|---|
| `legacy` | 按需 spawn stdio helper；空闲窗口后释放；从不占用端口 |
| `modern` | 探测 `/health` 并接管；从不 spawn；从不杀掉已接管的实例 |

legacy 下的生命周期遵循 `visionMode`：

| visionMode | 行为 |
|---|---|
| `local-only` | 启动时预热，从不释放 |
| `local-first` | 首次请求时启动，空闲窗口后释放 |
| `cloud-first` | 仅当云端调用失败时使用，随后释放 |
| `cloud-only` | 从不触碰 |

空闲窗口为 `min(LOCAL_VISION_IDLE_MS, config.servicesIdleTimeoutMs)`（默认 30 分钟，`0` = 立即释放）。`LLMA_VISION_IDLE_MS` 仍作为已弃用的后备项。

## 说明与限制

- CPU 推理；未配置 CUDA 路径。
- 仅离线加载（`local_files_only=True`）。
- Legacy 每个父进程加载一份模型；桌面端与 CLI 同时运行会在内存中持有两份。modern 共享同一个 HTTP 进程。
- 默认只监听 `127.0.0.1`；没有鉴权或限流。
- 内置的 Florence-2 代码需要 `trust_remote_code=True` 和 `attn_implementation="eager"`。

---

# English

A standalone deployment of [`microsoft/Florence-2-base`](https://huggingface.co/microsoft/Florence-2-base)
with two selectable runtimes:

| Runtime | Transport | Model source | Process owner |
|---|---|---|---|
| `legacy` (default) | stdio JSON lines | user-level HF cache | nexus-coder (or any parent process) |
| `modern` | HTTP `/health` + `/v1/chat/completions` | `LOCAL_VISION_MODEL_DIR` (required) | user / supervisor; clients only attach |

The same `src/local_vision_core.py` powers both transports, so OCR routing and
generation parameters do not drift.

## Layout

```text
src/local_vision_core.py     model load, cache/layout validation, inference, OCR routing
src/local_vision_stdio.py    legacy: JSON lines over stdin/stdout
src/local_vision_server.py   modern: stdlib HTTP service
src/model_store.py           runtime + deployment/model path resolution
scripts/setup.ps1 / setup.sh venv, dependencies, model preparation (Windows / Linux)
scripts/fetch_model.py       legacy cache or modern project snapshot
scripts/start.ps1 / .bat     modern HTTP launchers (Windows)
scripts/start.sh             modern HTTP launcher (Linux)
scripts/install-nexus.ps1    deploy, pick directories, persist env, dialogs (Windows)
scripts/install-nexus.sh     deploy, persist env file, terminal prompts (Linux)
tests/                       layout, stdio framing, HTTP smoke test
requirements.txt             pinned, known-good versions
```

## Runtime selection

```text
LOCAL_VISION_RUNTIME=legacy   # default
LOCAL_VISION_RUNTIME=modern
```

Precedence: CLI (`--runtime`) > environment > `legacy`. An unknown value is
treated as `legacy` with a warning.

`legacy` is intentionally the compatibility path: it keeps the original stdio
transport and HF-cache storage. `modern` is the self-contained path: explicit
model directory, user-managed service, no implicit fallback.

## Deployment root

`LOCAL_VISION_HOME` is the deployment root. It is **not** derived from where a
script happens to live, and it is not the same thing as `~/.nexus`.

```text
default: %USERPROFILE%\.nexus\local-vision
override: -Home <dir> or LOCAL_VISION_HOME
```

A ps1 placed in `~/.nexus/scripts` must rely on `LOCAL_VISION_HOME` or an
explicit `-Home`; it will never silently treat `~/.nexus` as the deployment root.

Resolution order for the root:

```text
CLI -Home
  > LOCAL_VISION_HOME
  > LLMA_VISION_SERVER / LLMA_VISION_PYTHON (read-only migration; warning)
  > %USERPROFILE%\.nexus\local-vision
```

Legacy start configuration is no longer a pair of variables:

```text
python = <HOME>\.venv\Scripts\python.exe
stdio  = <HOME>\src\local_vision_stdio.py
server = <HOME>\src\local_vision_server.py
```

Overrides: `LOCAL_VISION_PYTHON`, `LOCAL_VISION_STDIO`, `LOCAL_VISION_SERVER`.
`LLMA_VISION_PYTHON` / `LLMA_VISION_SERVER` are still read in `legacy` for one
release and print a deprecation warning. `modern` ignores them entirely.

## Legacy runtime (stdio)

`legacy` does not bind a port. The parent (nexus-coder) spawns the venv Python
and speaks one JSON object per line:

```json
// stdin
{"id": "1", "image": "<base64>", "question": "Extract the text"}
// stdout
{"event": "ready", "runtime": "legacy", "modelLayout": "cache", "modelSource": "microsoft/Florence-2-base"}
{"id": "1", "content": "..."}
{"id": "1", "error": "...", "traceback": "..."}
```

Diagnostics go to stderr so stdout stays parseable. The helper loads the model
once at startup; the parent decides when to spawn it and when to release it.
Capabilities match the HTTP service: `<OCR>` routing for text-extraction
questions and `max_new_tokens=512` by default.

```powershell
# Debug run (normally the parent manages this process)
& .\.venv\Scripts\python.exe .\src\local_vision_stdio.py --runtime legacy
```

## Modern runtime (HTTP)

The modern service must be started by the user or a supervisor. Clients never
spawn it.

```powershell
$env:LOCAL_VISION_MODEL_DIR = 'D:\local-vision\models\Florence-2-base'
.\scripts\start.ps1 -Home D:\local-vision -Port 9090
```

`-ModelDir` (or `LOCAL_VISION_MODEL_DIR`) is required in modern mode; there is
no implicit cache fallback. `-Home` may be omitted once `LOCAL_VISION_HOME` is
persisted by the installer.

### `GET /health`

```json
200 {
  "status": "ready",
  "model": "microsoft/Florence-2-base",
  "runtime": "modern",
  "modelLayout": "project",
  "modelSource": "D:\\local-vision\\models\\Florence-2-base"
}
503 {"status": "loading", "...": "..."}
503 {"status": "failed", "error": "...", "...": "..."}
```

The port is bound before the model finishes loading, so a supervisor can poll
`/health`. Cold start on CPU is typically 15-25 s.

### `GET /v1/models`

OpenAI-style model list (`id: "florence"`).

### `POST /v1/chat/completions`

OpenAI chat-completions shape. The first `image_url` part is analyzed; the
concatenated `text` parts become the question.

```json
{
  "model": "florence",
  "max_tokens": 512,
  "messages": [{
    "role": "user",
    "content": [
      {"type": "image_url", "image_url": {"url": "data:image/png;base64,..."}},
      {"type": "text", "text": "Extract the text"}
    ]
  }]
}
```

### `POST /analyze`

Compact form:

```json
{"image": "<base64 or data: URI>", "question": "Describe this image"}
```

```json
{"content": "..."}
```

Question routing: text-extraction hints (`ocr`, `text`, `extract`, `文字`,
`识别`, ...) select `<OCR>`; everything else uses `<DETAILED_CAPTION>`.

## Setup

```powershell
# New deployment at the default user-level root
.\scripts\install-nexus.ps1 -Runtime legacy

# Modern deployment with an explicit model directory
.\scripts\install-nexus.ps1 -Runtime modern -ModelDir D:\local-vision\models\Florence-2-base

# Existing checkout, no copy and no dependency reinstall
.\scripts\install-nexus.ps1 -Runtime legacy -Home D:\local-vision -SkipSetup

# Preview the resolved runtime/home/entry without changing anything
.\scripts\install-nexus.ps1 -Runtime legacy -Home D:\local-vision -DryRun

# Remove the User-scope wiring (deployment files stay)
.\scripts\install-nexus.ps1 -Uninstall
```

To migrate an existing checkout without re-downloading anything, install
in-place with `-Home <checkout>`:

```powershell
.\scripts\install-nexus.ps1 -Runtime legacy -Home D:\local-vision
```

That reuses `<checkout>\.venv` and the existing HF cache (or the checkout's
`models\Florence-2-base` for modern) and rewrites the persisted variables.

The installer:

1. resolves the runtime and deployment root;
2. copies the source when the target differs from the checkout (excluding
   `.git`, `.venv`, `models`, `__pycache__`);
3. creates/reuses the venv and installs dependencies;
4. prepares the model (HF cache for legacy, project snapshot for modern);
5. validates the stdio/server entry and Python interpreter;
6. opens a folder/file picker when an interactive path is missing, and aborts
   without writing partial state when cancelled;
7. persists User-scope `LOCAL_VISION_*` and removes `LLMA_VISION_*` in modern.

`-NonInteractive` (or a non-interactive host) never opens a dialog; it fails
with the exact command to run instead. `-DryRun` prints the resolved
runtime/home/entry/python/model source, where each value came from (command
line, environment, legacy migration, or default), the User-scope variables it
would write or remove, and who owns the process, then exits without copying
files or changing the environment.

## Setup on Linux (sh)

Linux uses the corresponding sh scripts. There is no user-scope registry, so
the persisted configuration lives in `~/.nexus/local-vision.env`, sourced from
`~/.profile` and `~/.bashrc`:

```bash
# New deployment at the default user-level root
./scripts/install-nexus.sh -runtime legacy

# Modern deployment with an explicit model directory
./scripts/install-nexus.sh -runtime modern -model-dir /opt/local-vision/models/Florence-2-base

# Existing checkout, no copy and no dependency reinstall
./scripts/install-nexus.sh -runtime legacy -home /opt/local-vision -skip-setup

# Preview the resolved runtime/home/entry without changing anything
./scripts/install-nexus.sh -runtime legacy -home /opt/local-vision -dry-run

# Remove the persisted wiring (deployment files stay)
./scripts/install-nexus.sh -uninstall
```

Semantics match `install-nexus.ps1`: copy the source (excluding `.git`, `.venv`,
`models`, `__pycache__`), create/reuse `<home>/.venv`, install dependencies,
prepare the model (modern links it to the HF cache by default; `-no-link`
copies instead), and validate the entry and interpreter. Missing values are
asked for in the terminal only when a TTY is available; `-non-interactive` or a
missing TTY fails with the exact command to run. Restart the shell (or run
`. ~/.profile`) afterwards to pick up the variables.

Start the modern service:

```bash
./scripts/start.sh -home /opt/local-vision -model-dir /opt/local-vision/models/Florence-2-base -port 9090
```

## Model storage and migration

Legacy:

```text
user-level HuggingFace cache (e.g. %USERPROFILE%\.cache\huggingface)
```

Modern:

```text
<LOCAL_VISION_MODEL_DIR>/
  config.json
  model.safetensors
  preprocessor_config.json
  processing_florence2.py
  modeling_florence2.py
  tokenizer.json
  tokenizer_config.json
```

`fetch_model.py --runtime modern` reuses, in order:

1. the destination, if complete;
2. another complete snapshot (the checkout's `models/Florence-2-base`, or
   `--reuse <dir>`);
3. the HF cache, copied without network;
4. only then a download.

```powershell
python scripts\fetch_model.py --runtime modern --dest D:\models\florence
python scripts\fetch_model.py --runtime modern --dest D:\models\florence --from-cache
python scripts\fetch_model.py --runtime legacy
```

Switching runtimes never moves or deletes weights. Legacy keeps using the HF
cache; modern keeps using its directory. Rolling back is just selecting
`legacy` again.

## Using it from nexus-coder

Add a **localhost** vision provider to `~/.nexus/config.json`; that entry
declares the capability:

```json
{
  "visionMode": "local-first",
  "activeVisionProvider": "local-vision",
  "visionProviders": {
    "local-vision": {
      "apiKey": "local",
      "baseUrl": "http://127.0.0.1:9090/v1/chat/completions",
      "model": "florence"
    }
  }
}
```

| Runtime | nexus-coder behaviour |
|---|---|
| `legacy` | spawns the stdio helper on demand; releases it after the idle window; never binds a port |
| `modern` | probes `/health` and attaches; never spawns; never kills an adopted instance |

Lifecycle in legacy follows `visionMode`:

| visionMode | behaviour |
|---|---|
| `local-only` | warmed at start, never released |
| `local-first` | started on first request, released after the idle window |
| `cloud-first` | used only if the cloud call fails, then released |
| `cloud-only` | never touched |

The idle window is `min(LOCAL_VISION_IDLE_MS, config.servicesIdleTimeoutMs)`
(30 min default, `0` = release immediately). `LLMA_VISION_IDLE_MS` remains a
deprecated fallback.

## Notes and limitations

- CPU inference; no CUDA path is configured.
- Offline loading only (`local_files_only=True`).
- Legacy loads one model per parent process; desktop + CLI running together hold
  two copies in memory. Modern shares a single HTTP process.
- `127.0.0.1` only by default; no authentication or rate limiting.
- The vendored Florence-2 code requires `trust_remote_code=True` and
  `attn_implementation="eager"`.
