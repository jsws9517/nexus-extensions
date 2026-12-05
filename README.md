# nexus-extensions

> English | [中文](README_CN.md)

Nexus local-vision extensions. Everything runs in-process on the local machine: images never leave the host. Every implementation exposes an OpenAI-compatible interface so that nexus-coder or any OpenAI client can call it.

Two local vision tracks are covered, and they can be deployed side by side:

- **OCR**: PaddleOCR / RapidOCR — fast and deterministic; good for screenshots, receipts, and tables.
- **Vision understanding (Florence-2)**: image description and visual question answering, routing to the text-recognition task when the question looks like an OCR request.

> The repository uses branches to carry implementations: `main` holds only the overview and release artifacts, while each `feat/*` branch puts the project files at the repository root and can be cloned, installed, and run independently. Branches are never merged into each other.

## Capabilities and branches

| Capability | Implementation | Branch | Form | Default port |
| --- | --- | --- | --- | --- |
| OCR | PaddleOCR | `main` (`paddle-ocr.exe`) | Windows executable | 8005 |
| OCR | RapidOCR (ONNX) | `feat/rapidocr-portable` | Windows executable | 8005 |
| OCR | RapidOCR + FastAPI | `feat/rapidocr-fastapi` | Python venv | 8007 |
| OCR | RapidOCR | `feat/docker-rapidocr` | Docker | 8006 |
| OCR | PaddleOCR/RapidOCR + FastAPI (early prototype) | `feat/fastapi-service` | Python venv | 8004 (example) |
| Vision + OCR | Florence-2-base (local-vision) | `feat/florence-http` | stdio / HTTP | none / 9090 |

Ports are the defaults documented by each branch and can be overridden. OCR and vision understanding do not conflict and can run at the same time: for example OCR on 8007 and Florence-2 on 9090, with nexus-coder's `visionMode` / provider deciding which one is used.

## Getting and running

```bash
# Example: get the vision branch
git clone -b feat/florence-http https://github.com/jsws9517/nexus-extensions.git local-vision
cd local-vision

# Example: get an OCR branch
git clone -b feat/rapidocr-fastapi https://github.com/jsws9517/nexus-extensions.git rapidocr
```

Existing repository:

```bash
git fetch origin
git switch feat/florence-http
```

Dependencies, startup parameters, and API details for each branch are documented in that branch's root `README.md`.

## Vision: local Florence-2 deployment (`feat/florence-http`)

### Two runtimes

| Runtime | Transport | Model source | Started by | Port |
| --- | --- | --- | --- | --- |
| `legacy` (default) | stdio JSON lines | user-level HuggingFace cache | spawned by nexus-coder | none |
| `modern` | HTTP | explicit `LOCAL_VISION_MODEL_DIR` | user or supervisor | 9090 |

### Install

```powershell
# Fresh deployment (defaults to %USERPROFILE%\.nexus\local-vision, HF cache, no port)
.\scripts\install-nexus.ps1 -Runtime legacy

# In-place migration reusing the existing .venv and HF cache
.\scripts\install-nexus.ps1 -Runtime legacy -Home D:\local-vision

# Modern HTTP: the full model directory is required
.\scripts\install-nexus.ps1 -Runtime modern -ModelDir D:\local-vision\models\Florence-2-base
```

Optional arguments:

- `-DryRun` prints the resolved values and the environment variables it would write, changing nothing;
- `-SkipSetup` skips dependency installation and model preparation;
- `-Uninstall` removes the User-scope `LOCAL_VISION_*` variables (deployment files are kept);
- `-Mirror hf-mirror.com` uses the HuggingFace mirror;
- `-PypiMirror <url>` selects a PyPI mirror.

The installer resolves the runtime and home, copies the deployment files (when source and target differ), creates or reuses `<Home>\.venv`, installs dependencies as needed, reuses or downloads Florence-2, and finally writes the User environment variables.

### Starting and calling

`legacy` is started by nexus-coder, binds no port, and speaks one JSON object per line:

```json
{"event":"ready","runtime":"legacy","modelLayout":"cache","modelSource":"microsoft/Florence-2-base"}
{"id":1,"image":"<base64>","question":"Extract the text in the image"}
{"id":1,"content":"..."}
```

`modern` is started manually:

```powershell
.\scripts\start.ps1 -Home D:\local-vision -ModelDir D:\local-vision\models\Florence-2-base -Port 9090
```

```bash
curl http://127.0.0.1:9090/health
curl -X POST http://127.0.0.1:9090/analyze -H "Content-Type: application/json" -d "{\"image\":\"<base64>\",\"question\":\"Describe this image\"}"
curl -X POST http://127.0.0.1:9090/v1/chat/completions -H "Content-Type: application/json" -d "{\"model\":\"florence\",\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"Describe this image\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,<base64>\"}}]}]}"
```

`/analyze` returns `{"content": "..."}`; `/v1/chat/completions` is compatible with OpenAI clients; `/health` returns `runtime`, `modelLayout`, and `modelSource`.

### Environment variables

| Variable | Description |
| --- | --- |
| `LOCAL_VISION_RUNTIME` | `legacy` (default) or `modern` |
| `LOCAL_VISION_HOME` | deployment root, default `%USERPROFILE%\.nexus\local-vision` |
| `LOCAL_VISION_PYTHON` | venv interpreter |
| `LOCAL_VISION_MODEL_DIR` | full Florence-2 directory for `modern` |
| `LOCAL_VISION_STDIO` / `LOCAL_VISION_SERVER` | entry-point overrides |

The legacy `LLMA_VISION_PYTHON` / `LLMA_VISION_SERVER` are still read once under `legacy` with a deprecation warning; `modern` ignores them entirely.

### Model source

- `legacy`: the user-level HF cache for `microsoft/Florence-2-base`, loadable offline.
- `modern`: an explicit directory (default `<Home>\models\Florence-2-base`). Preparation order is "directory already complete → copy from HF cache → `--reuse` directory → network download"; it never falls back to the cache path.

## Local OCR deployment

Every OCR branch exposes OpenAI-compatible endpoints (`/v1/chat/completions`, `/v1/models`, `/healthz`; the FastAPI branch also provides `/v1/ocr`):

```bash
# RapidOCR + FastAPI (runs directly in a venv, default 8007)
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

Other forms:

- `feat/rapidocr-portable` / `main`: standalone exe, no Python environment required;
- `feat/docker-rapidocr`: Docker deployment;
- `feat/fastapi-service`: early PaddleOCR/RapidOCR + FastAPI prototype; prefer `feat/rapidocr-fastapi`.

## Integration with nexus-coder

```bash
nexus config media vision mode set local-only
nexus config media vision list
```

`setup-vision.ps1` forwards to the local-vision installer. Under `legacy`, nexus-coder spawns the stdio subprocess directly; under `modern`, it only probes `/health` and attaches, and never starts or stops the service. Restart the terminal and nexus-coder after installing or switching runtimes.

## Branch conventions

- `main`: overview and release artifacts (such as `paddle-ocr.exe`); no single implementation's source;
- `feat/*`: one implementation per branch, root directory is the project root, with its own README;
- branches are never merged; clone the one you need.
