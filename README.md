# Local Vision Service (Florence-2)

A standalone, deployable localhost vision service built on
[`microsoft/Florence-2-base`](https://huggingface.co/microsoft/Florence-2-base).
It exposes an OpenAI-compatible chat-completions endpoint plus a small
`/analyze` helper, so any host application can use it without embedding Python
or knowing anything about transformers.

This project owns everything model-related (model id, offline-cache
verification, the transformers compatibility patch). It does **not** import
`nexus-coder` or any other application code.

## Layout

```
src/local_vision_server.py   the service (stdlib HTTP, no web framework)
scripts/fetch_model.py       one-time download of the cached weights
scripts/start.ps1 / .bat     venv-aware launchers
tests/smoke_http.py          end-to-end smoke test against a running service
requirements.txt             pinned, known-good versions
```

## HTTP contract

### `GET /health`

```json
200 {"status": "ready",   "model": "microsoft/Florence-2-base"}
503 {"status": "loading", "model": "microsoft/Florence-2-base"}
503 {"status": "failed",  "error": "..."}
```

The port is bound before the model finishes loading, so a supervisor can poll
`/health` instead of parsing logs. Cold start on CPU is typically 15-25 s.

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

```json
{
  "id": "chatcmpl-local-...",
  "object": "chat.completion",
  "model": "florence",
  "choices": [{"index": 0, "message": {"role": "assistant", "content": "..."}, "finish_reason": "stop"}]
}
```

### `POST /analyze`

Compact form for callers that do not need the OpenAI envelope:

```json
{"image": "<base64 or data: URI>", "question": "Describe this image"}
```

```json
{"content": "..."}
```

Question routing: text-extraction hints (`ocr`, `text`, `extract`, `文字`,
`识别`, ...) select Florence-2's `<OCR>` task; everything else uses
`<DETAILED_CAPTION>`.

## Quick start (Windows)

```powershell
python -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r requirements.txt
.\.venv\Scripts\python.exe scripts\fetch_model.py     # once, needs network
.\scripts\start.ps1 -Port 9090
```

Then:

```powershell
Invoke-RestMethod http://127.0.0.1:9090/health
```

`start.ps1` takes `-BindHost`, `-Port` and `-Python` (defaults to the project
venv). The `.bat` launcher is equivalent for non-PowerShell callers.

## Using it from nexus-coder

Add a **localhost** vision provider to `~/.nexus/config.json`; that entry is the
only prerequisite for the capability:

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

For on-demand starts, point nexus-coder at this project's interpreter and
server entry:

```powershell
[Environment]::SetEnvironmentVariable('LLMA_VISION_PYTHON', 'D:\local-vision\.venv\Scripts\python.exe', 'User')
[Environment]::SetEnvironmentVariable('LLMA_VISION_SERVER', 'D:\local-vision\src\local_vision_server.py', 'User')
```

If `LLMA_VISION_SERVER` is unset, nexus only **attaches** to an already-running
service (health probe) and otherwise reports how to start it.

Lifecycle stays in the caller:

| visionMode | behaviour |
|---|---|
| `local-only` | warmed at start, never released |
| `local-first` | started on first request, released after the idle window |
| `cloud-first` | used only if the cloud call fails, then released |
| `cloud-only` | never touched |

The idle window is `min(LLMA_VISION_IDLE_MS, config.servicesIdleTimeoutMs)`
(30 min default, `0` = release immediately).

## Reuse from any other application

The service is a plain HTTP server bound to loopback: no auth, no telemetry.
Start it under a supervisor (NSSM/systemd/Task Scheduler) and call
`/v1/chat/completions` or `/analyze`. The process holds the model (~1.2 GB RSS)
until it is stopped, so short-lived use is better served by stopping it after
the last request.

## Notes and limitations

- CPU inference; no CUDA path is configured.
- The model must already be cached: the service is fully offline
  (`local_files_only=True`). Run `scripts/fetch_model.py` once with network.
- `127.0.0.1` only by default; there is no authentication or rate limiting.
- The vendored Florence-2 code requires `trust_remote_code=True` and
  `attn_implementation="eager"`.
