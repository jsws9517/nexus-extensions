# nexus-extensions

> English | [中文](README_CN.md)

The single publishing hub for **all Nexus plugins and third-party feature support**. Everything is distributed per branch: `main` carries the catalog and release artifacts, and each extension lives on its own independent branch.

- **Nexus plugins** — `plugin/<name>`: native tool, skill, and automation packages installed under `~/.nexus/native/plugins/<name>`. Generate one with `nexus plugin new`.
- **Third-party feature support** — `feat/<name>`: OCR, vision, local services, Windows executables, Docker images, and other third-party runtimes that Nexus integrates with.

Each branch is self-contained: its root directory is the package root, it ships its own `README.md`, and it can be cloned, installed, and run without any other branch. Branches are never merged into one another.

## Catalog

[`registry.json`](registry.json) is the machine-readable, authoritative index. Published feature support:

| Extension | Kind | Capabilities | Branch | Form | Default port | Status |
| --- | --- | --- | --- | --- | --- | --- |
| PaddleOCR | feature | OCR | `main` (`paddle-ocr.exe`) | Windows executable | 8005 | stable |
| RapidOCR (ONNX) | feature | OCR | `feat/rapidocr-portable` | Windows executable | 8005 | stable |
| RapidOCR + FastAPI | feature | OCR | `feat/rapidocr-fastapi` | Python venv | 8007 | stable |
| RapidOCR | feature | OCR | `feat/docker-rapidocr` | Docker | 8006 | stable |
| PaddleOCR/RapidOCR + FastAPI | feature | OCR | `feat/fastapi-service` | Python venv | 8004 (example) | prototype |
| Florence-2-base (local-vision) | feature | Vision (image description + VQA) | `feat/florence-http` | stdio / HTTP | none / 9090 | stable |

No `plugin/*` branch is published yet. That is the next slot to fill.

The capability column is authoritative: the OCR branches expose dedicated OCR endpoints, while `feat/florence-http` is vision-only (image description / visual question answering) and is **not** an OCR branch — it ships no standalone OCR service or OCR endpoint of its own.

Ports are the defaults documented by each branch and can be overridden. OCR and vision understanding do not conflict and can run at the same time: for example OCR on 8007 and Florence-2 on 9090, with nexus-coder's `visionMode` / provider deciding which one is used.

## Publishing

All new plugins and third-party feature support are published through this repository:

```powershell
# Plugin: tool / skill / automation package
pwsh .\scripts\publish.ps1 -Name my-tool -Kind plugin -Source D:\build\my-tool `
  -Type tool -Summary "Short description" -SummaryZh "简短说明"

# Feature support: service / executable / Docker / library
pwsh .\scripts\publish.ps1 -Name my-service -Kind feature -Source D:\build\my-service `
  -Type service -Ports 8010 -Summary "Short description" -SummaryZh "简短说明"
```

The script creates or updates the `plugin/<name>` / `feat/<name>` branch, mirrors the package with common build artifacts excluded, adds LFS rules for binaries, generates `extension.json` when missing, and pushes it. After publishing, add the printed entry to `registry.json` on `main`. Full rules, package layouts, and schemas are in [docs/PUBLISHING.md](docs/PUBLISHING.md).

Use `-Update` to republish an existing branch; without it the script refuses to overwrite. Use `-DryRun` to preview and `-NoPush` to keep the branch local.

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

## Reference feature: local vision (Florence-2)

This was the first published feature line and remains the reference for how a `feat/*` branch is shaped.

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

- `main`: hub overview, [`registry.json`](registry.json), and release artifacts (such as `paddle-ocr.exe`); no single implementation's source;
- `plugin/<name>`: one Nexus plugin package; root directory is the package root, with its own `README.md` and `extension.json`;
- `feat/<name>`: one third-party feature implementation; root directory is the package root, with its own `README.md` and `extension.json`;
- branches are never merged; clone the one you need.

Publishing rules and the full package layout: [docs/PUBLISHING.md](docs/PUBLISHING.md) · [中文](docs/PUBLISHING_CN.md).
