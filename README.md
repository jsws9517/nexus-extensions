# Local Vision (Florence-2)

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
scripts/setup.ps1            venv, dependencies, model preparation
scripts/fetch_model.py       legacy cache or modern project snapshot
scripts/start.ps1 / .bat     modern HTTP launchers
scripts/install-nexus.ps1    deploy, pick directories, persist env, dialogs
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
